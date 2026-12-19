#!/usr/bin/env bash
# =====================================================================
# Build the Lambda image, push it to ECR, and print the tag to deploy.
#
#   ./scripts/deploy-api.sh
#   terraform -chdir=infrastructure apply -var api_image_tag=<printed tag>
#
# WHY THE TAG MATTERS MORE THAN IT LOOKS
# Lambda resolves an image tag to a DIGEST when the function is updated,
# and stores the digest. Re-pushing the same tag therefore does NOT
# redeploy -- Terraform sees an unchanged `image_uri`, plans no change,
# and the function keeps running the old code while the registry holds
# the new one. Every build gets a unique tag so that cannot happen.
#
# A dirty working tree gets a timestamp appended, because the git SHA
# alone does not identify what was built when uncommitted changes are in
# the image.
# =====================================================================
set -euo pipefail

REGION=us-east-1
PROFILE=${AWS_PROFILE:-dip}
# Derived, not hardcoded: this repo is shared, and the same scripts
# must work against whichever account AWS_PROFILE points at.
ACCOUNT=$(aws sts get-caller-identity --profile "$PROFILE" --query Account --output text)
REPO="$ACCOUNT.dkr.ecr.$REGION.amazonaws.com/dip-api"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

if ! docker info >/dev/null 2>&1; then
  echo "Docker daemon is not running. Start Docker Desktop and retry." >&2
  exit 1
fi

SHA=$(git -C "$ROOT" rev-parse --short HEAD)
if [ -n "$(git -C "$ROOT" status --porcelain)" ]; then
  TAG="${SHA}-dirty-$(date +%Y%m%d%H%M%S)"
  echo "NOTE: working tree is dirty -- tagging $TAG"
else
  TAG="$SHA"
fi

echo ">>> logging in to ECR"
aws ecr get-login-password --region "$REGION" --profile "$PROFILE" \
  | docker login --username AWS --password-stdin "$ACCOUNT.dkr.ecr.$REGION.amazonaws.com"

# --platform is explicit rather than inherited: the Dockerfile's base
# image is arm64 and the Lambda is configured arm64, and a silent
# mismatch here fails at INVOKE time with an opaque runtime error rather
# than at build time.
# --provenance=false --sbom=false are REQUIRED, not tidiness.
# BuildKit attaches provenance/SBOM attestations by default, and an image
# with attestations is pushed as an OCI image INDEX. Lambda accepts only
# a Docker v2 schema 2 manifest and rejects the index at CreateFunction
# with "The image manifest, config or layer media type ... is not
# supported" -- long after the build and push both reported success.
echo ">>> building $TAG"
docker build --platform linux/arm64 \
  --provenance=false --sbom=false \
  -t "$REPO:$TAG" "$ROOT/backend"

echo ">>> pushing"
docker push "$REPO:$TAG"

echo
echo "built and pushed: $REPO:$TAG"
echo
echo "This script is the MANUAL path. On main, .github/workflows/deploy.yml"
echo "builds and calls lambda:UpdateFunctionCode directly, and api.tf ignores"
echo "image_uri so that does not fight Terraform. To deploy this build by hand:"
echo "  aws lambda update-function-code --function-name dip-api \\"
echo "    --image-uri $REPO:$TAG --profile $PROFILE"
echo
echo "Then record it, so a from-scratch apply brings up this image:"
echo "  infrastructure/deployed.auto.tfvars -> api_image_tag = \"$TAG\""
