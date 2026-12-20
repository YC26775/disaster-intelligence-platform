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
  # dip-pg.<resource-id>.us-east-1.rds.amazonaws.com -> dip-pg
  DIP_SOURCE_INSTANCE="${SERVING%%.*}"
  echo ">>> source follows the serving pointer: ${DIP_SOURCE_INSTANCE}"
fi
SOURCE_ID="$DIP_SOURCE_INSTANCE"
OUT_PARAM="${DIP_BUILD_HOST_PARAM:-/${PROJECT}/db/build-host}"
RETIRED_PARAM="${DIP_RETIRED_ID_PARAM:-/${PROJECT}/db/retired-instance-id}"
CLASS="${DIP_BUILD_INSTANCE_CLASS:-db.t4g.micro}"
STAMP="$(date -u +%Y%m%d%H%M)"
BUILD_ID="${DIP_BUILD_INSTANCE_ID:-${PROJECT}-pg-build-${STAMP}}"
# Named for what it CONTAINS, not for the instance it seeds. Its contents
# are the serving database as it stood before this run, which is the
# thing someone restoring it actually wants -- "${BUILD_ID}-seed" was
# accurate about its job and misleading about its data.
ROLLBACK_SNAP="${DIP_ROLLBACK_SNAPSHOT:-${PROJECT}-rollback-${STAMP}}"

# --- retire last run's instance ---------------------------------------
# promote-instance.sh leaves the instance it replaced running, because
# that instance is the rollback target. Deleting it is this run's job:
# by now a month has passed and a promotion has been serving traffic the
# whole time, so the rollback window has closed on its own.
#
# Done FIRST, before the snapshot, so a run never pays for three
# instances at once -- and done without waiting, because a delete takes
# ~5 minutes and blocks nothing that follows.
#
# Non-fatal throughout. The rebuild is the point of this run; retiring
# is housekeeping. A refusal below means the parameter disagrees with
# the tags or with the pointer, and the safe response to that is to
# leave the instance alone and say so loudly, not to abandon the run.
#
# No final snapshot: the instance being deleted has been superseded by a
# promotion that passed the pre-flight gate and then served real
# traffic, and the database is a projection the repo can rebuild from
# source anyway. Snapshot it by hand before a run if you want a copy.
retire_previous() {
  local id arn role serving
  id=$(aws ssm get-parameter --name "$RETIRED_PARAM" \
         --query 'Parameter.Value' --output text 2>/dev/null || echo "")
  if [ -z "$id" ] || [ "$id" = "None" ] || [ "$id" = "none" ]; then
    echo "    nothing recorded at ${RETIRED_PARAM}; nothing to retire"
    return 0
  fi

  if ! arn=$(aws rds describe-db-instances --db-instance-identifier "$id" \
               --query 'DBInstances[0].DBInstanceArn' --output text 2>/dev/null); then
    echo "    ${id} is already gone"
    aws ssm put-parameter --name "$RETIRED_PARAM" --value "none" \
      --type String --overwrite >/dev/null 2>&1 || true
    return 0
  fi

  # Guard 1: the tag, written by promote-instance.sh and by nothing
  # else. A parameter is a weak thing to delete a database on.
  role=$(aws rds list-tags-for-resource --resource-name "$arn" \
           --query "TagList[?Key=='dip:role'].Value | [0]" --output text 2>/dev/null || echo "")
  if [ "$role" != "retired" ]; then
    echo "!! NOT retiring ${id}: tagged dip:role='${role}', expected 'retired'." >&2
    echo "!! Left running. Delete it by hand if that is what you want." >&2
    return 0
  fi

  # Guard 2: never the instance the API is pointed at, whatever the tags
  # say. Guard 3: never this run's own source, which is about to be
  # snapshotted. Both resolve to the serving pointer today, and both are
  # written out because they are the two mistakes that would take the
  # site down rather than merely cost money.
  serving=$(aws ssm get-parameter --name "/${PROJECT}/db/serving-host" \
              --query 'Parameter.Value' --output text 2>/dev/null || echo "")
  case "$serving" in
    "${id}."*)
      echo "!! NOT retiring ${id}: it is the SERVING instance (${serving})." >&2
      return 0 ;;
  esac
  if [ "$id" = "$SOURCE_ID" ]; then
    echo "!! NOT retiring ${id}: it is this run's snapshot source." >&2
    return 0
  fi

  echo "    deleting ${id} (not waiting; takes ~5 min)"
  if aws rds delete-db-instance --db-instance-identifier "$id" \
       --skip-final-snapshot --delete-automated-backups >/dev/null 2>&1; then
    aws ssm put-parameter --name "$RETIRED_PARAM" --value "none" \
      --type String --overwrite >/dev/null 2>&1 || true
    echo "    ${id} deleting"
  else
    echo "!! could not delete ${id}; it keeps running and keeps billing." >&2
  fi
  return 0
}
echo ">>> retiring the instance the last run replaced"
retire_previous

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

# --- claim the identifier before creating anything --------------------
# Written here, not after the restore succeeds, because cleanup deletes
# by identifier and can only clean up what it can name. A failure
# between the restore call and the wait finishing would otherwise leave
# a real instance running with the parameter still naming LAST run's --
# an orphan at ~$14/month that nothing is coming back for, while
# cleanup refuses on a stale name and sends an alert about the wrong
# instance.
#
# build-host goes to "none" in the same breath: the endpoint is not
# known yet, and a stale one is something a later stage might believe.
ID_PARAM="${DIP_BUILD_ID_PARAM:-/${PROJECT}/db/build-instance-id}"
aws ssm put-parameter --name "$ID_PARAM" --value "$BUILD_ID" --type String --overwrite >/dev/null
aws ssm put-parameter --name "$OUT_PARAM" --value "none" --type String --overwrite >/dev/null
echo "    claimed ${BUILD_ID} at ${ID_PARAM}"

SNAP="$ROLLBACK_SNAP"
echo ">>> snapshotting ${SOURCE_ID} as ${SNAP}"
# This snapshot does two jobs. It seeds the build instance, and it is
# the ROLLBACK POINT for this run: a copy of the serving database taken
# immediately before anything changed. Promote deletes the old instance
# once the new one is verified, so this is what a rollback restores
# from, and it is why one instance is enough.
aws rds create-db-snapshot --db-instance-identifier "$SOURCE_ID" \
  --db-snapshot-identifier "$SNAP" \
  --tags "Key=dip:role,Value=rollback" \
         "Key=dip:source,Value=${SOURCE_ID}" \
         "Key=dip:taken,Value=$(date -u +%Y-%m-%dT%H:%M:%SZ)" >/dev/null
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

# The snapshot is deliberately NOT deleted here. The restore no longer
# needs it, but the rollback does -- see above. Promote sweeps the
# previous run's copy once this run's promotion is verified, so the
# count stays flat instead of growing by one a month.

# The endpoint, now that there is one. The identifier was claimed before
# the restore; see above.
aws ssm put-parameter --name "$OUT_PARAM" --value "$ENDPOINT" --type String --overwrite >/dev/null

echo
echo "Build instance ready. Endpoint at ${OUT_PARAM}, identifier at ${ID_PARAM}."
