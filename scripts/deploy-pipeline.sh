#!/usr/bin/env bash
# Build and push the batch-pipeline image, then print the deploy line.
# Same tagging discipline as deploy-api.sh, and for the same reason: a
# unique tag per build, because re-pushing one tag does not redeploy.
set -euo pipefail

REGION=us-east-1
PROFILE=${AWS_PROFILE:-dip}
# Derived, not hardcoded: this repo is shared, and the same scripts
# must work against whichever account AWS_PROFILE points at.
ACCOUNT=$(aws sts get-caller-identity --profile "$PROFILE" --query Account --output text)
REPO="$ACCOUNT.dkr.ecr.$REGION.amazonaws.com/dip-pipeline"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

docker info >/dev/null 2>&1 || { echo "Docker daemon is not running." >&2; exit 1; }

SHA=$(git -C "$ROOT" rev-parse --short HEAD)
if [ -n "$(git -C "$ROOT" status --porcelain)" ]; then
  TAG="${SHA}-dirty-$(date +%Y%m%d%H%M%S)"
else
  TAG="$SHA"
fi

aws ecr get-login-password --region "$REGION" --profile "$PROFILE" \
  | docker login --username AWS --password-stdin "$ACCOUNT.dkr.ecr.$REGION.amazonaws.com"

# --provenance/--sbom false: Lambda rejects OCI image indexes outright,
# and while ECS tolerates them, keeping both images in the same format
# avoids a difference that only shows up at deploy time.
docker build --platform linux/arm64 --provenance=false --sbom=false \
  -f "$ROOT/pipeline/Dockerfile" -t "$REPO:$TAG" "$ROOT"
docker push "$REPO:$TAG"

echo
echo "built and pushed: $REPO:$TAG"
echo
echo "The ECS task definition pins the tag, so promoting it is a deliberate"
echo "apply -- the pipeline is the only component that can destroy data and it"
echo "runs unattended. Set it in infrastructure/deployed.auto.tfvars:"
echo "  pipeline_image_tag = \"$TAG\""
echo "then:"
echo "  terraform -chdir=infrastructure apply"
