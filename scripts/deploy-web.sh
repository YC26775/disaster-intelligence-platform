#!/usr/bin/env bash
# =====================================================================
# Build the frontend and publish it to S3 + CloudFront.
#
#   ./scripts/deploy-web.sh
#
# CACHE HEADERS ARE THE WHOLE POINT OF THIS SCRIPT. Vite content-hashes
# asset filenames (index-QSbM03bz.js), so an asset's contents can never
# change under a given name -- it is safe to cache those forever. But
# index.html is NOT hashed; it is the file that names which hashed assets
# to load. Cache it alongside the assets and a deploy becomes invisible:
# visitors keep the old index.html, which keeps naming the old chunks.
#
# So: assets immutable for a year, index.html never cached.
#
# Assets are uploaded BEFORE index.html so there is no moment when the
# live index.html names a chunk that is not in the bucket yet. `--delete`
# is deliberately NOT used: a visitor who loaded the old index.html a
# second ago still needs the old chunks to finish navigating.
# =====================================================================
set -euo pipefail

PROFILE=${AWS_PROFILE:-dip}
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT/infrastructure"
BUCKET=$(terraform output -raw web_bucket)
DIST=$(terraform output -raw distribution_id)
SITE=$(terraform output -raw site_url)

echo ">>> building"
cd "$ROOT/frontend"
npm run build

echo ">>> uploading hashed assets (immutable, 1 year)"
aws s3 sync dist/assets "s3://$BUCKET/assets" --profile "$PROFILE" \
  --cache-control "public, max-age=31536000, immutable" \
  --exclude ".DS_Store" --no-progress

echo ">>> uploading index.html (never cached)"
aws s3 cp dist/index.html "s3://$BUCKET/index.html" --profile "$PROFILE" \
  --cache-control "no-cache, must-revalidate" \
  --content-type "text/html; charset=utf-8" --no-progress

# Only index.html needs invalidating. Everything else is content-hashed,
# so a new deploy's assets have new names and were never cached under
# them. The SPA router function rewrites every route to /index.html, so
# this single path covers all of them.
echo ">>> invalidating /index.html"
aws cloudfront create-invalidation --distribution-id "$DIST" \
  --paths /index.html --profile "$PROFILE" \
  --query 'Invalidation.{Id:Id,Status:Status}' --output text

echo
echo "deployed: $SITE"
