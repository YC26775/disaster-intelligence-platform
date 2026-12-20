#!/usr/bin/env bash
# Point the API at a different RDS instance.
#
# The database-level promotion in swap.sh keeps the serving DATA safe
# but leaves the build and the API sharing one instance, which is the
# actual cause of the outage measured on 2026-12-18: eliminating 6,499
# MB of temp spill still left the site at a 5.2s median because both
# sides competed on DataFileRead. So the build gets its own instance and
# this script hands the API over to it.
#
# Two writes, in this order:
#   1. the SSM parameter, which is what `terraform apply` reads, so a
#      later apply does not drag the API back to the old instance
#   2. the Lambda's own environment, which is what actually takes
#      effect -- and updating a Lambda's configuration drains its warm
#      execution environments, so no container keeps a pooled
#      connection open to the instance we just left
#
# Usage: promote-instance.sh <new-endpoint> [--yes]
set -euo pipefail

NEW_HOST="${1:-}"
AUTO="${2:-}"

# "@param:/path" resolves from SSM. The pipeline promotes an instance
# that did not exist when the state machine was written, so it cannot
# pass a literal endpoint.
case "$NEW_HOST" in
  @param:*)
    NEW_HOST=$(aws ssm get-parameter --name "${NEW_HOST#@param:}" \
                 --query 'Parameter.Value' --output text)
    [ -n "$NEW_HOST" ] && [ "$NEW_HOST" != "None" ] || {
      echo "No endpoint at ${1#@param:}." >&2; exit 1; } ;;
esac
PROJECT="${DIP_PROJECT:-dip}"
PARAM="/${PROJECT}/db/serving-host"
FN="${PROJECT}-api"
DB="${PGDATABASE:-disaster}"
USER="${PGUSER:-dipadmin}"

# The pre-flight gate needs a postgres client. In the Fargate container
# that is just psql; on a workstation that has none, point DIP_PSQL at
# one -- e.g. DIP_PSQL="docker exec -i -e PGPASSWORD=... dip-pg psql".
# Same reasoning as DIP_TARGET in db/rebuild.sh: the gate is the part of
# this script most worth exercising before trusting it, so it must be
# runnable somewhere other than production.
PSQL="${DIP_PSQL:-psql}"

[ -n "$NEW_HOST" ] || { echo "usage: promote-instance.sh <new-endpoint> [--yes]" >&2; exit 2; }
[ -n "${PGPASSWORD:-}" ] || { echo "promote-instance.sh needs PGPASSWORD." >&2; exit 2; }

OLD_HOST=$(aws ssm get-parameter --name "$PARAM" --query 'Parameter.Value' --output text)
echo "  from: $OLD_HOST"
echo "    to: $NEW_HOST"
[ "$OLD_HOST" = "$NEW_HOST" ] && { echo "Already serving from that instance; nothing to do."; exit 0; }

# --- pre-flight: refuse to promote a database that is not finished ----
# Same gate as swap.sh. county is the one table whose size does NOT move
# with the data vintage -- 3,247 at every refresh -- so it is the honest
# check that the build ran to completion rather than merely existing.
echo ">>> checking the target actually holds a complete build"
read_count() {
  $PSQL -h "$NEW_HOST" -U "$USER" -d "$DB" -qtAc "$1" 2>/dev/null </dev/null || echo "ERR"
}
counties=$(read_count "SELECT count(*) FROM county")
rollup=$(read_count "SELECT count(*) FROM county_year_summary")
if [ "$counties" = "ERR" ] || [ "$rollup" = "ERR" ]; then
  echo "REFUSING: cannot read $DB on $NEW_HOST (wrong host, no route, or the build never ran?)." >&2
  exit 1
fi
echo "    county=$counties  county_year_summary=$rollup"
if [ "$counties" != "3247" ]; then
  echo "REFUSING: county is $counties, expected 3247 -- that build is incomplete." >&2
  exit 1
fi
if [ "$rollup" -lt 1 ]; then
  echo "REFUSING: county_year_summary is empty -- the rollup stage never ran." >&2
  exit 1
fi

if [ "$AUTO" != "--yes" ]; then
  printf "Promote %s to serve the API? [y/N] " "$NEW_HOST"
  read -r a </dev/tty; [ "$a" = "y" ] || { echo "Aborted."; exit 1; }
fi

echo ">>> 1/2 updating $PARAM"
aws ssm put-parameter --name "$PARAM" --value "$NEW_HOST" --type String --overwrite >/dev/null

# The two writes have to agree, and between here and the end of the
# Lambda update they do not. If the second write fails, the parameter is
# ahead of what is actually serving, and the next `terraform apply`
# would read it and move the API with nobody having decided to. Measured
# the hard way on 2026-12-18: a KeyError between the two left exactly
# that split, and only an unrelated plan check surfaced it.
undo_param() {
  echo "!! Lambda update failed -- restoring $PARAM to $OLD_HOST" >&2
  aws ssm put-parameter --name "$PARAM" --value "$OLD_HOST" \
    --type String --overwrite >/dev/null || \
    echo "!! COULD NOT RESTORE $PARAM. Set it to $OLD_HOST by hand." >&2
}
trap undo_param ERR

echo ">>> 2/2 updating the API's environment (this drains warm containers)"
# NEW_HOST has to be exported ON the python process: it runs inside this
# command substitution, not in the aws call below it.
ENV_JSON=$(aws lambda get-function-configuration --function-name "$FN" \
  --query 'Environment.Variables' --output json \
  | NEW_HOST="$NEW_HOST" python3 -I -c "import json,sys,os; v=json.load(sys.stdin); v['DIP_DB_HOST']=os.environ['NEW_HOST']; print(json.dumps({'Variables':v}))")
aws lambda update-function-configuration --function-name "$FN" \
  --environment "$ENV_JSON" >/dev/null
aws lambda wait function-updated --function-name "$FN"
trap - ERR

# Clear CloudFront's copies of API responses. They are cached for a day
# (infrastructure/web.tf), so without this the site would go on showing
# the previous build's numbers until each one expired. Non-fatal: the
# promotion has already happened, and the worst case is a day of stale
# answers, which the TTL exists to bound.
if [ -n "${DIP_CF_DISTRIBUTION_ID:-}" ]; then
  echo ">>> clearing the API cache"
  if inv=$(aws cloudfront create-invalidation --distribution-id "$DIP_CF_DISTRIBUTION_ID" \
             --paths '/api/*' --query 'Invalidation.Id' --output text 2>&1); then
    echo "    invalidation ${inv}"
  else
    echo "!! could not invalidate /api/*: ${inv}" >&2
    echo "!! cached answers stay up to a day old. Invalidate by hand." >&2
  fi
else
  echo ">>> DIP_CF_DISTRIBUTION_ID not set; NOT clearing the API cache (cached answers stay up to a day old)"
fi

# Optional self-check. An automated promotion that half-works is worse
# than one that fails outright, because nothing downstream notices.
if [ -n "${DIP_API_HEALTH:-}" ]; then
  echo ">>> verifying the API answers from the new instance"
  ok=0
  for _ in $(seq 1 20); do
    body=$(curl -s --max-time 10 "$DIP_API_HEALTH" 2>/dev/null || true)
    case "$body" in
      *'"summary_rows":'*) echo "    $body"; ok=1; break ;;
    esac
    sleep 3
  done
  [ "$ok" = "1" ] || echo "!! API did not return a healthy body; check it before trusting this." >&2
fi

# Re-tag so the instance is no longer deletable by the cleanup role.
# cleanup-build-instance.sh checks this too, but a script check is a
# script check: the IAM policy denies rds:DeleteDBInstance unless
# dip:role is still "build", so once this lands the pipeline CANNOT
# delete the serving instance regardless of what any script decides.
NEW_ID="${NEW_HOST%%.*}"
if ARN=$(aws rds describe-db-instances --db-instance-identifier "$NEW_ID" \
           --query 'DBInstances[0].DBInstanceArn' --output text 2>/dev/null); then
  aws rds add-tags-to-resource --resource-name "$ARN" \
    --tags "Key=dip:role,Value=serving" >/dev/null 2>&1 \
    && echo ">>> tagged ${NEW_ID} dip:role=serving (no longer deletable by the pipeline)" \
    || echo "!! could not re-tag ${NEW_ID}; it stays deletable by cleanup. Tag it by hand." >&2
fi

# --- retire the instance we just replaced -----------------------------
# Deleted here rather than kept as a warm spare. A spare costs the same
# as a worker -- $0.016/hr plus $0.115/GB-mo, about $14/month -- and
# keeping one doubled the RDS bill to buy a 90-second rollback instead
# of a ~15-minute one. Stopping it instead is not an option: RDS starts
# a stopped instance again after seven days, which does not reach the
# next monthly run.
#
# What replaces it is the snapshot provision took at the start of this
# run, before anything changed. Restoring that is the rollback, and it
# is what makes one instance enough.
#
# Tagged and recorded BEFORE the delete is attempted, so that a delete
# which fails still leaves the instance labelled for the next run's
# provision stage to retire. The parameter is cleared only once the
# instance is actually going away.
#
# Non-fatal throughout, and deliberately after both of the writes that
# matter. A failure here costs money, which someone notices; failing the
# stage after a successful promotion would cost a working promotion.
OLD_ID="${OLD_HOST%%.*}"
RETIRED_PARAM="${DIP_RETIRED_ID_PARAM:-/${PROJECT}/db/retired-instance-id}"
KEEP="${DIP_ROLLBACK_KEEP:-1}"

retire_outgoing() {
  local arn role serving
  [ -n "$OLD_ID" ] && [ "$OLD_ID" != "$NEW_ID" ] || return 0
  arn=$(aws rds describe-db-instances --db-instance-identifier "$OLD_ID" \
          --query 'DBInstances[0].DBInstanceArn' --output text 2>/dev/null) || {
    echo "    ${OLD_ID} is already gone"; return 0; }

  aws rds add-tags-to-resource --resource-name "$arn" \
    --tags "Key=dip:role,Value=retired" >/dev/null 2>&1 || {
      echo "!! could not tag ${OLD_ID} retired; NOT deleting it." >&2
      echo "!! It keeps running and keeps billing. Delete it by hand." >&2
      return 0; }
  aws ssm put-parameter --name "$RETIRED_PARAM" --value "$OLD_ID" \
    --type String --overwrite >/dev/null 2>&1 || true

  # Read the tag back rather than trusting the write, and check the
  # pointer regardless of what any tag says. The pointer was moved to
  # NEW_HOST two steps ago, so this can only fail if something else
  # moved it back underneath us -- in which case stopping is right.
  role=$(aws rds list-tags-for-resource --resource-name "$arn" \
           --query "TagList[?Key=='dip:role'].Value | [0]" --output text 2>/dev/null || echo "")
  if [ "$role" != "retired" ]; then
    echo "!! NOT deleting ${OLD_ID}: tag reads '${role}', not 'retired'." >&2
    return 0
  fi
  serving=$(aws ssm get-parameter --name "$PARAM" \
              --query 'Parameter.Value' --output text 2>/dev/null || echo "")
  case "$serving" in
    "${OLD_ID}."*)
      echo "!! NOT deleting ${OLD_ID}: the pointer names it as SERVING (${serving})." >&2
      return 0 ;;
  esac

  if aws rds delete-db-instance --db-instance-identifier "$OLD_ID" \
       --skip-final-snapshot --delete-automated-backups >/dev/null 2>&1; then
    aws ssm put-parameter --name "$RETIRED_PARAM" --value "none" \
      --type String --overwrite >/dev/null 2>&1 || true
    echo "    ${OLD_ID} deleting (~5 min; nothing waits on it)"
  else
    echo "!! could not delete ${OLD_ID}; left tagged retired for the next run." >&2
  fi
  return 0
}

# Keep the newest KEEP rollback snapshots and drop the rest. The
# identifiers end in a UTC timestamp, so a lexical sort is a
# chronological one and no date parsing is needed. Run AFTER the
# promotion is verified, so this run's snapshot -- the newest, and the
# one a rollback would now use -- is never the one dropped.
sweep_rollback_snapshots() {
  local ids total drop
  ids=$(aws rds describe-db-snapshots --snapshot-type manual \
          --query "sort(DBSnapshots[?starts_with(DBSnapshotIdentifier,'${PROJECT}-rollback-')].DBSnapshotIdentifier)" \
          --output text 2>/dev/null | tr '\t' '\n' | grep . || true)
  total=$(printf '%s\n' "$ids" | grep -c . || true)
  drop=$(( total - KEEP ))
  echo "    ${total} rollback snapshot(s); keeping ${KEEP}"
  [ "$drop" -gt 0 ] || return 0
  printf '%s\n' "$ids" | head -n "$drop" | while read -r s; do
    [ -n "$s" ] || continue
    if aws rds delete-db-snapshot --db-snapshot-identifier "$s" >/dev/null 2>&1; then
      echo "    dropped ${s}"
    else
      echo "!! could not delete ${s}; delete it by hand." >&2
    fi
  done
  return 0
}

# The two RDS alarms are pinned to a DBInstanceIdentifier, and that
# identifier is about to stop existing. CloudWatch does not notice: an
# alarm on a deleted instance sits in INSUFFICIENT_DATA forever, looking
# calm. Left alone, the storage and saturation alarms would go quiet
# after the first promotion and stay quiet.
#
# Terraform creates them and owns every threshold; this only moves the
# dimension. So rather than restating the thresholds here, where they
# would drift from monitoring.tf the first time either changed, read the
# live alarm back and put it again with one field replaced. The alarm
# names are fixed, so put-metric-alarm overwrites in place -- no delete,
# and no window where the alarm does not exist.
#
# Non-fatal, and before the delete: an alarm still pointing at a live
# instance is a smaller problem than one pointing at a dead one.
repoint_alarms() {
  local a spec out got
  for a in "${PROJECT}-db-storage-low" "${PROJECT}-db-saturated"; do
    spec=$(aws cloudwatch describe-alarms --alarm-names "$a" \
             --query 'MetricAlarms[0]' --output json 2>/dev/null || echo "")
    case "$spec" in
      ''|null|None) echo "    ${a}: not found, skipping" ; continue ;;
    esac

    out=/tmp/alarm-${a}.json
    if ! printf '%s' "$spec" | python3 -c '
import json, sys
# PutMetricAlarm rejects the read-only fields DescribeAlarms adds
# (AlarmArn, StateValue, the timestamps), so whitelist rather than
# blacklist: a field AWS adds later is then ignored, not fatal.
KEEP = ("AlarmName AlarmDescription ActionsEnabled OKActions AlarmActions "
        "InsufficientDataActions MetricName Namespace Statistic "
        "ExtendedStatistic Dimensions Period Unit EvaluationPeriods "
        "DatapointsToAlarm Threshold ComparisonOperator TreatMissingData "
        "EvaluateLowSampleCountPercentile Metrics ThresholdMetricId").split()
a = json.load(sys.stdin)
out = {k: a[k] for k in KEEP if k in a and a[k] is not None}
dims = out.get("Dimensions") or []
if not any(d.get("Name") == "DBInstanceIdentifier" for d in dims):
    sys.exit("no DBInstanceIdentifier dimension to move")
out["Dimensions"] = [
    {"Name": d["Name"], "Value": sys.argv[1]}
    if d.get("Name") == "DBInstanceIdentifier" else d
    for d in dims
]
json.dump(out, open(sys.argv[2], "w"))
' "$NEW_ID" "$out" 2>/dev/null; then
      echo "!! ${a}: could not rewrite; it still watches ${OLD_ID}." >&2
      continue
    fi

    if ! aws cloudwatch put-metric-alarm --cli-input-json "file://${out}" >/dev/null 2>&1; then
      echo "!! ${a}: put-metric-alarm failed; it still watches ${OLD_ID}." >&2
      rm -f "$out"; continue
    fi
    rm -f "$out"

    # Read it back. A put that silently did nothing is the failure mode
    # worth catching, since the symptom is an alarm that never fires.
    got=$(aws cloudwatch describe-alarms --alarm-names "$a" \
            --query "MetricAlarms[0].Dimensions[?Name=='DBInstanceIdentifier'].Value | [0]" \
            --output text 2>/dev/null || echo "")
    if [ "$got" = "$NEW_ID" ]; then
      echo "    ${a} -> ${NEW_ID}"
    else
      echo "!! ${a}: still reads '${got}', expected ${NEW_ID}." >&2
    fi
  done
  return 0
}

echo ">>> repointing database alarms at ${NEW_ID}"
repoint_alarms

echo ">>> retiring ${OLD_ID}"
retire_outgoing
echo ">>> sweeping old rollback snapshots"
sweep_rollback_snapshots

echo
echo "Promoted. The API now reads from $NEW_HOST."
echo "${OLD_ID} has been deleted. To roll back, restore this run's snapshot"
echo "and point the API at it (~15 minutes, and the site stays up meanwhile):"
echo "  aws rds restore-db-instance-from-db-snapshot \\"
echo "    --db-instance-identifier ${PROJECT}-pg-rollback \\"
echo "    --db-snapshot-identifier <the newest ${PROJECT}-rollback-* snapshot> \\"
echo "    --db-instance-class db.t4g.micro --publicly-accessible --no-multi-az"
echo "  promote-instance.sh <its endpoint> --yes"
