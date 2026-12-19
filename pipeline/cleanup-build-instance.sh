#!/usr/bin/env bash
# Delete the build instance after a FAILED run.
#
# Only ever called from the state machine's catch path, and only for an
# instance that never served traffic -- the promotion is the last step,
# so anything that fails before it leaves a build nobody is reading.
# That makes this deletion safe in a way that retiring a former serving
# instance is not, which is why the pipeline does the first and leaves
# the second to a person.
#
# Refuses to delete anything not tagged dip:role=build. The identifier
# comes out of SSM, and a parameter is a weak thing to delete a database
# on; the tag is written by provision-build-instance.sh and by nothing
# else.
set -euo pipefail

PROJECT="${DIP_PROJECT:-dip}"
ID_PARAM="${DIP_BUILD_ID_PARAM:-/${PROJECT}/db/build-instance-id}"

BUILD_ID=$(aws ssm get-parameter --name "$ID_PARAM" --query 'Parameter.Value' --output text 2>/dev/null || echo "")
if [ -z "$BUILD_ID" ] || [ "$BUILD_ID" = "None" ]; then
  echo "No build instance recorded at ${ID_PARAM}; nothing to clean up."
  exit 0
fi
echo ">>> candidate: ${BUILD_ID}"

if ! ARN=$(aws rds describe-db-instances --db-instance-identifier "$BUILD_ID" \
             --query 'DBInstances[0].DBInstanceArn' --output text 2>/dev/null); then
  echo "    already gone."
  aws ssm put-parameter --name "$ID_PARAM" --value "none" --type String --overwrite >/dev/null
  exit 0
fi

ROLE=$(aws rds list-tags-for-resource --resource-name "$ARN" \
         --query "TagList[?Key=='dip:role'].Value | [0]" --output text 2>/dev/null || echo "")
if [ "$ROLE" != "build" ]; then
  echo "REFUSING: ${BUILD_ID} is not tagged dip:role=build (got '${ROLE}')." >&2
  echo "Delete it by hand if that is really what you want." >&2
  exit 1
fi

# Last guard: never delete whatever the API is pointed at, whatever the
# tags say. Cheap to check and the one mistake that would take the site
# down rather than merely cost money.
SERVING=$(aws ssm get-parameter --name "/${PROJECT}/db/serving-host" \
            --query 'Parameter.Value' --output text 2>/dev/null || echo "")
case "$SERVING" in
  "${BUILD_ID}."*)
    echo "REFUSING: ${BUILD_ID} is the SERVING instance (${SERVING})." >&2
    echo "A promotion must have succeeded; this is not a failed build." >&2
    exit 1 ;;
esac

echo ">>> deleting ${BUILD_ID}"
aws rds delete-db-instance --db-instance-identifier "$BUILD_ID" \
  --skip-final-snapshot --delete-automated-backups \
  --query 'DBInstance.DBInstanceStatus' --output text
aws ssm put-parameter --name "$ID_PARAM" --value "none" --type String --overwrite >/dev/null

# Clear the endpoint too. A stale one fails safe -- promote's gate
# cannot connect to a deleted instance and refuses -- but leaving a
# parameter naming something that no longer exists invites someone to
# trust it.
HOST_PARAM="${DIP_BUILD_HOST_PARAM:-/${PROJECT}/db/build-host}"
aws ssm put-parameter --name "$HOST_PARAM" --value "none" --type String --overwrite >/dev/null 2>&1 || true

# This run's rollback snapshot. On a FAILED run it is redundant: no
# promotion happened, so the instance it was copied from is still
# serving and there is nothing to roll back to. Deleting it here is what
# keeps a pipeline that fails every month from stacking up a snapshot
# each time with nobody looking.
#
# Derived from the identifier rather than passed in: provision builds
# both names from the same timestamp, so dip-pg-build-202701030700
# pairs with dip-rollback-202701030700.
SNAP="${DIP_ROLLBACK_SNAPSHOT:-${PROJECT}-rollback-${BUILD_ID##*-}}"
if aws rds describe-db-snapshots --db-snapshot-identifier "$SNAP" >/dev/null 2>&1; then
  aws rds delete-db-snapshot --db-snapshot-identifier "$SNAP" >/dev/null 2>&1 \
    && echo "    also deleted the orphaned seed snapshot ${SNAP}" \
    || echo "!! could not delete seed snapshot ${SNAP}; delete it by hand." >&2
fi

echo "Deleted. The serving instance was not touched."
