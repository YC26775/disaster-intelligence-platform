#!/usr/bin/env bash
# =====================================================================
# Pull the raw zone out of S3 into the layout rebuild.sh expects, then
# run the ordinary rebuild against RDS.
#
# The S3 keys were deliberately chosen in step 6 to mirror
# datasets/README.md, so this is a copy plus three renames rather than a
# mapping table. The renames are the three places where the local tree
# and the upstream names genuinely differ.
# =====================================================================
set -euo pipefail

: "${DIP_LAKE_BUCKET:?DIP_LAKE_BUCKET is required}"
: "${PGHOST:?PGHOST is required}"
DATA_DIR="${DATA_DIR:-/tmp/datasets}"
RAW="s3://${DIP_LAKE_BUCKET}/${DIP_RAW_PREFIX:-raw}"

echo ">>> staging raw zone from $RAW"
mkdir -p "$DATA_DIR"/{NOAA,FEMA} "$DATA_DIR"/Census/relations/{state,county,countydemographic/PR}

aws s3 cp "$RAW/fema/"   "$DATA_DIR/FEMA/"   --recursive --no-progress
aws s3 cp "$RAW/census/relations/" "$DATA_DIR/Census/relations/" --recursive --no-progress
aws s3 cp "$RAW/nws/"    "$DATA_DIR/NOAA/"   --recursive --no-progress
# NOAA is partitioned year=YYYY/; rebuild.sh globs a flat directory.
aws s3 cp "$RAW/noaa/"   "$DATA_DIR/NOAA/"   --recursive --no-progress \
  --exclude "*" --include "*/StormEvents_details-*.csv.gz"
find "$DATA_DIR/NOAA" -mindepth 2 -name 'StormEvents_details-*' -exec mv -t "$DATA_DIR/NOAA" {} +
find "$DATA_DIR/NOAA" -mindepth 1 -type d -empty -delete

# --- the three name differences, handled explicitly ------------------

# Upstream ships co-99-10.txt; the tree and rebuild.sh's need() use the
# uppercase spelling. Harmless on macOS, fatal here: this filesystem is
# case-sensitive.
if [ -f "$DATA_DIR/Census/relations/countydemographic/co-99-10.txt" ]; then
  mv "$DATA_DIR/Census/relations/countydemographic/co-99-10.txt" \
     "$DATA_DIR/Census/relations/countydemographic/CO-99-10.txt"
fi

# The Gazetteer is published zipped; rebuild.sh wants the .txt inside.
GAZ="$DATA_DIR/Census/relations/county/2025_Gaz_counties_national.zip"
if [ -f "$GAZ" ]; then
  unzip -o -j "$GAZ" -d "$DATA_DIR/Census/relations/county/" >/dev/null
  rm -f "$GAZ"
fi

# state-geocodes is published only as .xlsx and the loader reads .csv,
# so this is the one source that is transformed rather than mirrored.
# The converter reproduces the hand-made CSV in datasets/ byte for byte.
GEO_DIR="$DATA_DIR/Census/relations/state"
if [ ! -f "$GEO_DIR/state-geocodes-v2025.csv" ]; then
  [ -f "$GEO_DIR/state-geocodes-v2025.xlsx" ] || {
    echo "Neither state-geocodes-v2025.csv nor .xlsx is present in the raw zone." >&2
    exit 1
  }
  python3 /opt/dip/xlsx_to_csv.py \
    "$GEO_DIR/state-geocodes-v2025.xlsx" "$GEO_DIR/state-geocodes-v2025.csv"
fi

echo ">>> staged:"
du -sh "$DATA_DIR"/* | sed 's/^/    /'

# --- build, then promote ---------------------------------------------
# No `exec`: the swap has to run after rebuild.sh, and exec would
# replace this process.
#
# DIP_BUILD_DB unset => build straight into PGDATABASE, the old
# behaviour, which is what a scratch run or a local rebuild wants.
# DIP_BUILD_DB set   => build there and promote only on success, so the
# serving database survives both the 85-minute build and any failure.
if [ -z "${DIP_BUILD_DB:-}" ]; then
  echo ">>> building directly into ${PGDATABASE} (no DIP_BUILD_DB set)"
  exec /opt/dip/db/rebuild.sh
fi

SERVE="$PGDATABASE"
echo ">>> building into ${DIP_BUILD_DB}, serving database ${SERVE} untouched"

# Recreate the build database from scratch. A half-finished one from a
# previous failed run must not be reused: rebuild.sh skips work whose
# tables already exist, so a stale build could be promoted with gaps.
psql -d postgres -v ON_ERROR_STOP=1 -qc \
  "SELECT pg_terminate_backend(pid) FROM pg_stat_activity
   WHERE datname='${DIP_BUILD_DB}' AND pid <> pg_backend_pid()" < /dev/null >/dev/null
psql -d postgres -v ON_ERROR_STOP=1 -qc "DROP DATABASE IF EXISTS ${DIP_BUILD_DB}" < /dev/null
psql -d postgres -v ON_ERROR_STOP=1 -qc "CREATE DATABASE ${DIP_BUILD_DB}" < /dev/null

# rebuild.sh reads PGDATABASE, so point it at the build database. Its
# exit code is the gate: non-zero means a failed load or a failed
# assertion, and either way nothing gets promoted.
PGDATABASE="$DIP_BUILD_DB" /opt/dip/db/rebuild.sh

echo
PGDATABASE="$SERVE" DIP_BUILD_DB="$DIP_BUILD_DB" /opt/dip/swap.sh
