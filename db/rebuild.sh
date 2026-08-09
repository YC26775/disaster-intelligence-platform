#!/usr/bin/env bash
# =====================================================================
# rebuild.sh -- build the whole database from raw source files.
#
#   ./db/rebuild.sh            build/refresh (idempotent, safe to re-run)
#   ./db/rebuild.sh --drop     tear down curated tables first, then build
#
# Requires: the raw source files under $DATA_DIR (see db/README.md).
#
# Why files are piped via STDIN rather than read from a path: the Postgres
# container has no host mount, so `\copy` running inside it cannot see the
# host filesystem. Piping keeps the loaders portable -- they work the same
# against a container, a local install, or RDS.
# =====================================================================
set -euo pipefail

CONTAINER="${CONTAINER:-dip-pg}"
DB="${DB:-disaster}"
DBUSER="${DBUSER:-postgres}"
DATA_DIR="${DATA_DIR:-$HOME/Documents/projects/database_localTesting}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CENSUS="$DATA_DIR/Census/relations"

psql_f()  { docker exec -i "$CONTAINER" psql -U "$DBUSER" -d "$DB" -v ON_ERROR_STOP=1 -q -f - < "$1"; }
psql_c()  { docker exec -i "$CONTAINER" psql -U "$DBUSER" -d "$DB" -v ON_ERROR_STOP=1 -q -c "$1"; }
copy_in() { docker exec -i "$CONTAINER" psql -U "$DBUSER" -d "$DB" -v ON_ERROR_STOP=1 -q -c "\copy $1"; }
step()    { echo; echo ">>> $*"; }

need() { [ -f "$1" ] || { echo "MISSING SOURCE FILE: $1" >&2; echo "See db/README.md for download URLs." >&2; exit 1; }; }
need "$CENSUS/state/national_state2020.txt"
need "$CENSUS/state/state-geocodes-v2025.csv"
need "$CENSUS/county/2025_Gaz_counties_national.txt"
need "$CENSUS/countydemographic/CO-99-10.txt"
need "$CENSUS/countydemographic/co-est00int-tot.csv"
need "$CENSUS/countydemographic/co-est2020-alldata.csv"
need "$CENSUS/countydemographic/co-est2025-alldata.csv"

if [ "${1:-}" = "--drop" ]; then
  step "Dropping curated tables (raw landing tables are left alone)"
  psql_c "DROP TABLE IF EXISTS femacountydesignation, femaareadesignation, femadisaster,
                                countydemographic, countyfipscrosswalk, county, state,
                                etl.reject_rows CASCADE;"
fi

# --- schema -----------------------------------------------------------
step "Migrations"
psql_f "$SCRIPT_DIR/migrations/000_schemas.sql"
psql_f "$SCRIPT_DIR/migrations/001_dimensions.sql"
psql_f "$SCRIPT_DIR/migrations/002_facts_fema.sql"

# --- census: stage ----------------------------------------------------
step "Staging Census sources"
psql_f "$SCRIPT_DIR/load/census_00_staging.sql"

copy_in "staging_state_ansi FROM STDIN WITH (FORMAT csv, DELIMITER '|', HEADER)" \
    < "$CENSUS/state/national_state2020.txt"

copy_in "staging_state_geocodes FROM STDIN WITH (FORMAT csv, HEADER)" \
    < "$CENSUS/state/state-geocodes-v2025.csv"

copy_in "staging_gazetteer_county FROM STDIN WITH (FORMAT csv, DELIMITER '|', HEADER)" \
    < "$CENSUS/county/2025_Gaz_counties_national.txt"

# One line per row. Control-char delimiter/quote so nothing in the text is
# ever interpreted; strip CR so the regex parser sees clean whitespace.
tr -d '\r' < "$CENSUS/countydemographic/CO-99-10.txt" \
  | copy_in "staging_co9910_raw(line) FROM STDIN WITH (FORMAT csv, DELIMITER E'\x02', QUOTE E'\x01', ESCAPE E'\x01')"

# Pre-cut to the columns we need. Safe: verified zero double-quotes in all
# three files, so no field can contain an embedded comma.
#   co-est00int-tot     : SUMLEV(1) STATE(4) COUNTY(5) POPESTIMATE2000-2009(9-18)
cut -d, -f1,4,5,9-18  < "$CENSUS/countydemographic/co-est00int-tot.csv" \
  | copy_in "staging_pep_v2010 FROM STDIN WITH (FORMAT csv, HEADER)"
#   co-est2020-alldata  : SUMLEV(1) STATE(4) COUNTY(5) POPESTIMATE2010-2019(10-19)
cut -d, -f1,4,5,10-19 < "$CENSUS/countydemographic/co-est2020-alldata.csv" \
  | copy_in "staging_pep_v2020 FROM STDIN WITH (FORMAT csv, HEADER)"
#   co-est2025-alldata  : SUMLEV(1) STATE(4) COUNTY(5) POPESTIMATE2020-2025(9-14)
cut -d, -f1,4,5,9-14  < "$CENSUS/countydemographic/co-est2025-alldata.csv" \
  | copy_in "staging_pep_v2025 FROM STDIN WITH (FORMAT csv, HEADER)"

# --- census: transform (order is forced by the FKs) -------------------
step "Building dimensions"
psql_f "$SCRIPT_DIR/load/census_01_state.sql"       # state first
psql_f "$SCRIPT_DIR/load/census_02_county.sql"      # then current counties
psql_f "$SCRIPT_DIR/seeds/001_county_historical.sql"    # then retired split codes
psql_f "$SCRIPT_DIR/seeds/002_countyfipscrosswalk.sql"  # then crosswalk (FK -> county)
psql_f "$SCRIPT_DIR/load/census_03_demographics.sql"    # then population
psql_f "$SCRIPT_DIR/load/census_04_cleanup.sql"

# --- fema -------------------------------------------------------------
# Expects raw table `fema_declarations` to already exist. Load it with:
#   docker exec -i dip-pg psql -U postgres -d disaster \
#     -c "\copy raw.fema_declarations FROM STDIN WITH (FORMAT csv, HEADER)" \
#     < "$DATA_DIR/FEMA/DisasterDeclarationsSummaries.csv"
if docker exec "$CONTAINER" psql -U "$DBUSER" -d "$DB" -tAc \
     "SELECT to_regclass('raw.fema_declarations') IS NOT NULL" | grep -q t; then
  step "Loading FEMA facts"
  psql_f "$SCRIPT_DIR/load/fema_01_facts.sql"
else
  step "SKIPPING FEMA -- raw table fema_declarations not found"
fi

# --- verify -----------------------------------------------------------
step "Verifying"
docker exec -i "$CONTAINER" psql -U "$DBUSER" -d "$DB" -f - < "$SCRIPT_DIR/verify/census.sql"
if docker exec "$CONTAINER" psql -U "$DBUSER" -d "$DB" -tAc \
     "SELECT to_regclass('public.femadisaster') IS NOT NULL" | grep -q t; then
  docker exec -i "$CONTAINER" psql -U "$DBUSER" -d "$DB" -f - < "$SCRIPT_DIR/verify/fema.sql"
fi

echo; echo "Done. Every 'result' column above must read PASS."
