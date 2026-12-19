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

echo ">>> 2/2 updating the API's environment (this drains warm containers)"
ENV_JSON=$(aws lambda get-function-configuration --function-name "$FN" \
  --query 'Environment.Variables' --output json \
  | python3 -I -c "import json,sys,os; v=json.load(sys.stdin); v['DIP_DB_HOST']=os.environ['NEW_HOST']; print(json.dumps({'Variables':v}))")
NEW_HOST="$NEW_HOST" aws lambda update-function-configuration --function-name "$FN" \
  --environment "$ENV_JSON" >/dev/null
aws lambda wait function-updated --function-name "$FN"

echo
echo "Promoted. The API now reads from $NEW_HOST."
echo "To roll back:  promote-instance.sh $OLD_HOST --yes"
echo "The old instance is still running; delete it only once you are satisfied."
