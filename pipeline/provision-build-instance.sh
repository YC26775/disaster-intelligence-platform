#!/usr/bin/env bash
# Stand up a throwaway RDS instance for the monthly rebuild, and record
# its endpoint where the later stages can find it.
#
# Why a separate instance at all: the ETL and the API cannot share one
# db.t4g.micro. Measured 2026-12-18 -- raising work_mem cut temp spill
# from 6,499 MB to 80 MB and the site STILL ran a 5.2s median, because
# the contention moved from BufFileRead to DataFileRead. Isolating the
# data was never enough; the build needs its own hardware.
#
# Restored from a snapshot rather than created blank. The build drops
# every table anyway, so the snapshot's CONTENTS are irrelevant -- what
# matters is that a restore inherits the source's master credentials.
# A blank instance would need the password passed in to create it,
# which would put it in Step Functions execution state (logged, since
# include_execution_data is on). This way the password never leaves
# the container.
#
# The endpoint goes to SSM instead of being returned, because
# ecs:runTask.sync gives the caller no way to read a task's stdout.
set -euo pipefail

PROJECT="${DIP_PROJECT:-dip}"
# The source follows whatever is SERVING, which after the first
# promotion is no longer the instance Terraform created. Hardcoding
# aws_db_instance.main.identifier would snapshot last month's retired
# instance, and break outright the day someone deletes it.
#
# Only the master credentials are actually inherited -- the build drops
# every table -- but they are the whole point: the API's password must
# open the promoted instance.
if [ -z "${DIP_SOURCE_INSTANCE:-}" ]; then
  SERVING=$(aws ssm get-parameter --name "/${PROJECT}/db/serving-host" \
              --query 'Parameter.Value' --output text 2>/dev/null || echo "")
  [ -n "$SERVING" ] && [ "$SERVING" != "None" ] || {
    echo "No serving host at /${PROJECT}/db/serving-host, and no DIP_SOURCE_INSTANCE." >&2
    exit 1; }
  # dip-pg.car4kckg0cga.us-east-1.rds.amazonaws.com -> dip-pg
  DIP_SOURCE_INSTANCE="${SERVING%%.*}"
  echo ">>> source follows the serving pointer: ${DIP_SOURCE_INSTANCE}"
fi
SOURCE_ID="$DIP_SOURCE_INSTANCE"
OUT_PARAM="${DIP_BUILD_HOST_PARAM:-/${PROJECT}/db/build-host}"
CLASS="${DIP_BUILD_INSTANCE_CLASS:-db.t4g.micro}"
BUILD_ID="${DIP_BUILD_INSTANCE_ID:-${PROJECT}-pg-build-$(date -u +%Y%m%d%H%M)}"

echo ">>> provisioning ${BUILD_ID} (class ${CLASS}) from ${SOURCE_ID}"

# Mirror the source's placement and security so the build instance is
# reachable from exactly what the serving one is, and no more.
read -r SUBNET_GROUP PARAM_GROUP SG <<EOF
$(aws rds describe-db-instances --db-instance-identifier "$SOURCE_ID" \
   --query 'DBInstances[0].[DBSubnetGroup.DBSubnetGroupName,DBParameterGroups[0].DBParameterGroupName,VpcSecurityGroups[0].VpcSecurityGroupId]' \
   --output text)
EOF
[ -n "${SUBNET_GROUP:-}" ] && [ -n "${SG:-}" ] && [ "$SUBNET_GROUP" != "None" ] || {
  echo "Could not read placement from ${SOURCE_ID}; does it still exist?" >&2; exit 1; }
echo "    subnet-group=${SUBNET_GROUP} param-group=${PARAM_GROUP} sg=${SG}"

SNAP="${BUILD_ID}-seed"
echo ">>> snapshotting ${SOURCE_ID} as ${SNAP}"
# Also a point-in-time restore point taken immediately before the run,
# which is worth having on its own.
aws rds create-db-snapshot --db-instance-identifier "$SOURCE_ID" \
  --db-snapshot-identifier "$SNAP" >/dev/null
aws rds wait db-snapshot-available --db-snapshot-identifier "$SNAP"
echo "    snapshot available"

# No --backup-retention-period: restore-db-instance-from-db-snapshot
# does not take one (it is a create/modify option, and passing it fails
# the CLI before the call is even made). The restored instance inherits
# the source's retention; cleanup passes --delete-automated-backups, so
# nothing is left behind.
echo ">>> restoring ${BUILD_ID}"
aws rds restore-db-instance-from-db-snapshot \
  --db-instance-identifier "$BUILD_ID" \
  --db-snapshot-identifier "$SNAP" \
  --db-instance-class "$CLASS" \
  --db-subnet-group-name "$SUBNET_GROUP" \
  --db-parameter-group-name "$PARAM_GROUP" \
  --vpc-security-group-ids "$SG" \
  --publicly-accessible --no-multi-az --no-deletion-protection \
  --tags "Key=dip:role,Value=build" "Key=dip:created,Value=$(date -u +%Y-%m-%dT%H:%M:%SZ)" >/dev/null

echo ">>> waiting for it to come up (usually 8-15 minutes)"
aws rds wait db-instance-available --db-instance-identifier "$BUILD_ID"

ENDPOINT=$(aws rds describe-db-instances --db-instance-identifier "$BUILD_ID" \
  --query 'DBInstances[0].Endpoint.Address' --output text)
echo "    ${ENDPOINT}"

# The seed snapshot has done its job; the instance is independent of it.
aws rds delete-db-snapshot --db-snapshot-identifier "$SNAP" >/dev/null || \
  echo "    (could not delete seed snapshot ${SNAP}; harmless, delete it by hand)"

aws ssm put-parameter --name "$OUT_PARAM" --value "$ENDPOINT" --type String --overwrite >/dev/null

# The identifier as well as the endpoint: cleanup deletes by identifier,
# and an orphaned db.t4g.micro is ~$12/month that nobody is watching.
ID_PARAM="${DIP_BUILD_ID_PARAM:-/${PROJECT}/db/build-instance-id}"
aws ssm put-parameter --name "$ID_PARAM" --value "$BUILD_ID" --type String --overwrite >/dev/null

echo
echo "Build instance ready. Endpoint at ${OUT_PARAM}, identifier at ${ID_PARAM}."
