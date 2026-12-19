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

# --- hand the outgoing instance to the next run -----------------------
# The instance just replaced is the rollback target, so it stays up --
# but nothing was ever coming back to delete it, and an unattended
# monthly run would add a ~$14/month instance each time with no prompt.
# So it is retagged "retired" and its identifier recorded, and the NEXT
# run's provision stage deletes it. That holds exactly two instances
# between runs: the one serving, and the one to roll back to.
#
# Everything below is bookkeeping, deliberately after both writes that
# matter and deliberately non-fatal. A failure here costs money, which
# someone notices; failing the stage after a successful promotion would
# cost a working promotion, which is worse.
OLD_ID="${OLD_HOST%%.*}"
RETIRED_PARAM="${DIP_RETIRED_ID_PARAM:-/${PROJECT}/db/retired-instance-id}"
if [ -n "$OLD_ID" ] && [ "$OLD_ID" != "$NEW_ID" ]; then
  if OLD_ARN=$(aws rds describe-db-instances --db-instance-identifier "$OLD_ID" \
                 --query 'DBInstances[0].DBInstanceArn' --output text 2>/dev/null); then
    if aws rds add-tags-to-resource --resource-name "$OLD_ARN" \
         --tags "Key=dip:role,Value=retired" >/dev/null 2>&1 \
       && aws ssm put-parameter --name "$RETIRED_PARAM" --value "$OLD_ID" \
            --type String --overwrite >/dev/null 2>&1; then
      echo ">>> tagged ${OLD_ID} dip:role=retired; the next run will delete it"
    else
      echo "!! could not mark ${OLD_ID} retired -- it will keep running and keep billing." >&2
      echo "!! Tag it dip:role=retired and set ${RETIRED_PARAM}, or delete it by hand." >&2
    fi
  fi
fi

echo
echo "Promoted. The API now reads from $NEW_HOST."
echo "To roll back:  promote-instance.sh $OLD_HOST --yes"
echo "${OLD_ID} is still running as the rollback target. The next run deletes it,"
echo "so roll back before then, or snapshot it if you want longer than that."
