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
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# Repo-relative by default, so a fresh clone works with no configuration.
# Override with DATA_DIR=... if the files live elsewhere.
DATA_DIR="${DATA_DIR:-$REPO_ROOT/datasets}"
CENSUS="$DATA_DIR/Census/relations"

# PGCLIENTENCODING is pinned so the result does not depend on the caller's
# locale. The Gazetteer is genuinely UTF-8 (it carries "Doña Ana County"),
# and without this psql would infer client_encoding from $LANG -- giving a
# different answer in an interactive Terminal than in a CI runner.
# WHERE THIS RUNS. Default `docker` keeps the original behaviour exactly:
# psql inside the local compose container. `direct` uses a psql on PATH and
# the standard PG* environment variables, so the same script can rebuild a
# managed instance -- RDS, or anything else that speaks Postgres -- with no
# other change. This is what lets the cloud pipeline run the SAME verified
# SQL as the laptop rather than a reimplementation of it.
DIP_TARGET="${DIP_TARGET:-docker}"

case "$DIP_TARGET" in
  docker)
    PG="docker exec -i -e PGCLIENTENCODING=UTF8 $CONTAINER psql -U $DBUSER -d $DB"
    ;;
  direct)
    command -v psql >/dev/null || { echo "DIP_TARGET=direct needs psql on PATH." >&2; exit 1; }
    [ -n "${PGHOST:-}" ] || { echo "DIP_TARGET=direct needs PGHOST set." >&2; exit 1; }
    export PGCLIENTENCODING=UTF8
    # RDS enforces rds.force_ssl, and psql would otherwise happily try
    # plaintext first; requiring it up front turns a confusing mid-run
    # failure into an immediate one.
    #
    # The pipeline task overrides both of these with verify-full and the
    # CA bundle baked into its image. "require" stays the DEFAULT rather
    # than the value, because this script also runs from a laptop
    # against a host that may have no bundle on disk, and a default that
    # cannot be satisfied would break the local path to harden the
    # remote one.
    export PGSSLMODE="${PGSSLMODE:-require}"
    [ -n "${PGSSLROOTCERT:-}" ] && export PGSSLROOTCERT
    export PGDATABASE="${PGDATABASE:-$DB}"
    export PGUSER="${PGUSER:-$DBUSER}"
    PG="psql"
    ;;
  *) echo "DIP_TARGET must be 'docker' or 'direct', got '$DIP_TARGET'." >&2; exit 1 ;;
esac

PSQL="$PG -v ON_ERROR_STOP=1 -q"
# Scalar query helper. `< /dev/null` for the same reason as psql_c below.
psql_q()  { $PG -tAc "$1" < /dev/null; }
psql_f()  { $PSQL -f - < "$1"; }
# `< /dev/null` is load-bearing: $PSQL runs `docker exec -i`, which reads
# stdin. Called inside a `while read` loop it would otherwise swallow the
# remaining input -- which silently loaded only the FIRST NOAA year.
psql_c()  { $PSQL -c "$1" < /dev/null; }
copy_in() { $PSQL -c "\copy $1"; }
step()    { echo; echo ">>> $*"; }

# The three PEP demographic CSVs are LATIN-1, not UTF-8: every one contains
# "Doña Ana County, NM" as the single byte 0xF1, which is invalid UTF-8.
# Under a UTF-8 locale BSD `cut` validates multibyte input and dies with
# "Illegal byte sequence"; under LC_ALL=C it slices bytes and just works.
# Safe because the name columns are exactly what we cut OUT -- the columns
# we keep (SUMLEV, STATE, COUNTY, POPESTIMATE*) are pure ASCII digits, so
# nothing non-UTF-8 ever reaches Postgres.
bytecut() { LC_ALL=C cut "$@"; }
bytetr()  { LC_ALL=C tr  "$@"; }

if [ "$DIP_TARGET" = docker ]; then
  if ! docker ps --format '{{.Names}}' | grep -qx "$CONTAINER"; then
    echo "Postgres container '$CONTAINER' is not running." >&2
    echo "Start it with:  docker compose up -d" >&2
    exit 1
  fi

  # First run after `compose up` can race the server's own startup.
  for _ in $(seq 1 30); do
    docker exec "$CONTAINER" pg_isready -U "$DBUSER" -q && break
    sleep 1
  done

  if ! docker exec "$CONTAINER" psql -U "$DBUSER" -lqtA -F'|' | cut -d'|' -f1 | grep -qx "$DB"; then
    echo "Database '$DB' does not exist." >&2
    echo "Create it with:  docker exec $CONTAINER psql -U $DBUSER -c 'CREATE DATABASE $DB;'" >&2
    exit 1
  fi
else
  # One round trip proves host, port, credentials, TLS and database all at
  # once -- far better than discovering a bad password after the first
  # migration has already run.
  if ! psql_q "SELECT 1" >/dev/null 2>&1; then
    echo "Cannot reach Postgres at ${PGHOST}:${PGPORT:-5432} as ${PGUSER} (db ${PGDATABASE})." >&2
    echo "Check PGHOST/PGUSER/PGPASSWORD/PGDATABASE and that this address is allowed by the security group." >&2
    exit 1
  fi
  echo ">>> target: ${PGUSER}@${PGHOST}:${PGPORT:-5432}/${PGDATABASE} ($(psql_q "SHOW server_version" | cut -d' ' -f1))"
fi

need() { [ -f "$1" ] || { echo "MISSING SOURCE FILE: $1" >&2; echo "See db/README.md for download URLs." >&2; exit 1; }; }
need "$CENSUS/state/national_state2020.txt"
need "$CENSUS/state/state-geocodes-v2025.csv"
need "$CENSUS/county/2025_Gaz_counties_national.txt"
need "$CENSUS/countydemographic/CO-99-10.txt"
need "$CENSUS/countydemographic/co-est00int-tot.csv"
need "$CENSUS/countydemographic/co-est2020-alldata.csv"
need "$CENSUS/countydemographic/co-est2025-alldata.csv"
need "$CENSUS/countydemographic/PR/pr-99-1.txt"
need "$CENSUS/countydemographic/PR/prm-est00int-agesex-5yr.csv"
need "$CENSUS/countydemographic/PR/PRM-EST2020.csv"
need "$CENSUS/countydemographic/PR/cc-est2025-agesex-72.csv"

if [ "${1:-}" = "--drop" ]; then
  step "Dropping curated tables (raw landing tables are left alone)"
  # NOAA tables MUST be listed. Without them, CASCADE would drop their FKs
  # to county instead of the tables themselves, leaving storm_event holding
  # stale rows with no referential integrity -- and migration 003's
  # CREATE TABLE IF NOT EXISTS would then skip recreating it.
  psql_c "DROP VIEW  IF EXISTS county_year_metrics CASCADE;"
  psql_c "DROP TABLE IF EXISTS county_year_summary,
                                storm_event_county, zone_county_crosswalk, noaa_state_crosswalk,
                                storm_event, storm_episode, event_type,
                                femapacountyobligation, femapastateobligation, femadisastercost,
                                femacountydesignation, femaareadesignation, femadisaster,
                                countydemographic, countyfipscrosswalk, county, state,
                                etl.reject_rows, etl.unattributed CASCADE;"
fi

# --- schema -----------------------------------------------------------
step "Migrations"
psql_f "$SCRIPT_DIR/migrations/000_schemas.sql"
psql_f "$SCRIPT_DIR/migrations/001_dimensions.sql"
psql_f "$SCRIPT_DIR/migrations/002_facts_fema.sql"
psql_f "$SCRIPT_DIR/migrations/003_facts_noaa.sql"
psql_f "$SCRIPT_DIR/migrations/004_zone_bridge.sql"
psql_f "$SCRIPT_DIR/migrations/005_noaa_state_crosswalk.sql"
psql_f "$SCRIPT_DIR/migrations/006_zone_resolution.sql"
psql_f "$SCRIPT_DIR/migrations/007_event_scope.sql"
psql_f "$SCRIPT_DIR/migrations/008_facts_fema_cost.sql"
psql_f "$SCRIPT_DIR/migrations/009_summary.sql"
psql_f "$SCRIPT_DIR/migrations/010_sort_indexes.sql"
psql_f "$SCRIPT_DIR/migrations/011_areakind_generated.sql"
psql_f "$SCRIPT_DIR/migrations/012_split_quarantine.sql"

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
bytetr -d '\r' < "$CENSUS/countydemographic/CO-99-10.txt" \
  | copy_in "staging_co9910_raw(line) FROM STDIN WITH (FORMAT csv, DELIMITER E'\x02', QUOTE E'\x01', ESCAPE E'\x01')"

# Pre-cut to the columns we need. Safe: verified zero double-quotes in all
# three files, so no field can contain an embedded comma.
#   co-est00int-tot     : SUMLEV(1) STATE(4) COUNTY(5) POPESTIMATE2000-2009(9-18)
bytecut -d, -f1,4,5,9-18  < "$CENSUS/countydemographic/co-est00int-tot.csv" \
  | copy_in "staging_pep_v2010 FROM STDIN WITH (FORMAT csv, HEADER)"
#   co-est2020-alldata  : SUMLEV(1) STATE(4) COUNTY(5) POPESTIMATE2010-2019(10-19)
bytecut -d, -f1,4,5,10-19 < "$CENSUS/countydemographic/co-est2020-alldata.csv" \
  | copy_in "staging_pep_v2020 FROM STDIN WITH (FORMAT csv, HEADER)"
#   co-est2025-alldata  : SUMLEV(1) STATE(4) COUNTY(5) POPESTIMATE2020-2025(9-14)
bytecut -d, -f1,4,5,9-14  < "$CENSUS/countydemographic/co-est2025-alldata.csv" \
  | copy_in "staging_pep_v2025 FROM STDIN WITH (FORMAT csv, HEADER)"

# --- Puerto Rico: separate Census products, hence separate files -------
PR="$CENSUS/countydemographic/PR"
bytetr -d '\r' < "$PR/pr-99-1.txt" \
  | copy_in "staging_pr_9099_raw(line) FROM STDIN WITH (FORMAT csv, DELIMITER E'\x02', QUOTE E'\x01', ESCAPE E'\x01')"
#   prm-est00int-agesex-5yr : keep only the all-ages both-sexes total row
#   (SEX=0, AGEGRP=0), 78 municipios out of 4,446 age/sex rows, and only
#   SUMLEV/MUNICIPIO/POPESTIMATE2000-2009 -- the NAME column is LATIN-1
#   ("Añasco" = 0xF1) and would be rejected by COPY into a UTF8 database.
LC_ALL=C awk -F, 'NR==1 || ($4=="0" && $5=="0")' "$PR/prm-est00int-agesex-5yr.csv" \
  | bytecut -d, -f1,2,7-16 \
  | copy_in "staging_pr_v2010 FROM STDIN WITH (FORMAT csv, HEADER)"
#   PRM-EST2020 : SUMLEV(1) COUNTY(3) POPESTIMATE2010-2019(8-17)
bytecut -d, -f1,3,8-17 < "$PR/PRM-EST2020.csv" \
  | copy_in "staging_pr_v2020 FROM STDIN WITH (FORMAT csv, HEADER)"
#   cc-est2025-agesex-72 : SUMLEV(1) MUNICIPIO(2) YEAR(4) POPESTIMATE(5)
bytecut -d, -f1,2,4,5 < "$PR/cc-est2025-agesex-72.csv" \
  | copy_in "staging_pr_v2025 FROM STDIN WITH (FORMAT csv, HEADER)"

# --- census: transform (order is forced by the FKs) -------------------
step "Building dimensions"
psql_f "$SCRIPT_DIR/load/census_01_state.sql"       # state first
psql_f "$SCRIPT_DIR/load/census_02_county.sql"      # then current counties
psql_f "$SCRIPT_DIR/seeds/001_county_historical.sql"    # then retired split codes
psql_f "$SCRIPT_DIR/seeds/005_county_territories.sql"   # then island-area counties
psql_f "$SCRIPT_DIR/seeds/002_countyfipscrosswalk.sql"  # then crosswalk (FK -> county)
psql_f "$SCRIPT_DIR/load/census_03_demographics.sql"    # then population
psql_f "$SCRIPT_DIR/load/census_03b_pr.sql"            # then Puerto Rico
psql_f "$SCRIPT_DIR/load/census_04_cleanup.sql"
# Staging is scratch and must never outlive the run. This fires even if a
# LATER step aborts, so a failed FEMA/NOAA load cannot leave 11 staging
# tables sitting in public -- which is exactly what a hand-run load did.
#
# ONE cleanup function, installed ONCE. `trap ... EXIT` REPLACES any previous
# EXIT trap rather than adding to it, so a second `trap` later in the file
# would silently disable this one -- which is exactly what the verify block's
# temp-log trap used to do. Everything that needs cleaning goes in here.
# `|| true` on every line and `return 0` at the end: this runs during exit,
# often already on a failure path, and a non-zero status from cleanup itself
# would mask the real exit code under `set -e`.
cleanup() {
  psql_c "DROP TABLE IF EXISTS staging_state_ansi, staging_state_geocodes,
                staging_gazetteer_county, staging_co9910_raw, staging_pep_v2010,
                staging_pep_v2020, staging_pep_v2025, staging_pr_9099_raw,
                staging_pr_v2010, staging_pr_v2020, staging_pr_v2025 CASCADE;" \
        >/dev/null 2>&1 || true
  rm -f "${VERIFY_LOG:-}" 2>/dev/null || true
  return 0
}
trap cleanup EXIT

# --- fema -------------------------------------------------------------
# If the source CSV is present, mirror it into raw (full replace) first;
# otherwise fall back to whatever is already in raw.fema_declarations so a
# refresh still works without the 22 MB file on disk.
FEMA_CSV="$DATA_DIR/FEMA/DisasterDeclarationsSummaries.csv"
# COPY is positional, so the CSV's header IS the contract -- a column
# added, removed or moved upstream silently shifts every later value into
# the wrong column, or fails thirty seconds in with Postgres's unhelpful
# "extra data after last expected column". Checking first turns that into
# a message that says what actually changed. FEMA did exactly this in
# December 2026, adding declarationRequestDate at position 22.
fema_header_check() {
  local expected="$SCRIPT_DIR/load/fema_declarations.header"
  [ -f "$expected" ] || { echo "MISSING: $expected" >&2; exit 1; }
  if ! head -1 "$1" | tr -d '\r' | diff -q - "$expected" >/dev/null 2>&1; then
    echo "FEMA CSV HEADER CHANGED -- refusing to load." >&2
    echo "  file:     $1" >&2
    echo "  expected: $expected" >&2
    echo "  (< upstream now, > what the loader expects)" >&2
    diff <(head -1 "$1" | tr -d '\r' | tr ',' '\n') \
         <(tr -d '\r' < "$expected" | tr ',' '\n') >&2 || true
    echo >&2
    echo "Column ORDER is the contract. Update db/load/fema_00_raw.sql to" >&2
    echo "match, then update $expected." >&2
    exit 1
  fi
}

if [ -f "$FEMA_CSV" ]; then
  step "Mirroring FEMA source into raw"
  fema_header_check "$FEMA_CSV"
  psql_f "$SCRIPT_DIR/load/fema_00_raw.sql"
  copy_in "raw.fema_declarations FROM STDIN WITH (FORMAT csv, HEADER)" < "$FEMA_CSV"
fi

if psql_q "SELECT to_regclass('raw.fema_declarations') IS NOT NULL" | grep -q t; then
  step "Loading FEMA facts"
  psql_f "$SCRIPT_DIR/load/fema_01_facts.sql"
else
  step "SKIPPING FEMA -- no source CSV and no raw.fema_declarations table"
fi

# --- fema cost --------------------------------------------------------
# Federal dollars, from two MORE OpenFEMA files at two different grains.
# Both are optional: the platform is fully functional without them, they
# add money to what is otherwise a counts-and-damage database.
#
# Loaded only if BOTH landed, because fema_03_cost.sql rebuilds all three
# curated tables in one transaction -- running it with one file missing
# would silently empty that file's table rather than leave it alone.
#
# DOWNLOAD ALL THREE FEMA FILES TOGETHER. DisasterDeclarationsSummaries
# is the parent of both; if it is older than these, newer disasters land
# in the summaries with no femadisaster row to attach to and quarantine as
# COST_ORPHAN_DISASTER (28 rows at the time of writing).
FEMA_SUMMARY_CSV="$DATA_DIR/FEMA/FemaWebDisasterSummaries.csv"
FEMA_PA_CSV="$DATA_DIR/FEMA/PublicAssistanceFundedProjectsDetails.csv"
if [ -f "$FEMA_SUMMARY_CSV" ] && [ -f "$FEMA_PA_CSV" ]; then
  step "Mirroring FEMA cost sources into raw"
  psql_f "$SCRIPT_DIR/load/fema_02_raw_cost.sql"
  copy_in "raw.fema_disaster_summaries FROM STDIN WITH (FORMAT csv, HEADER)" < "$FEMA_SUMMARY_CSV"
  copy_in "raw.fema_pa_projects FROM STDIN WITH (FORMAT csv, HEADER)"        < "$FEMA_PA_CSV"
  step "Loading FEMA cost facts"
  psql_f "$SCRIPT_DIR/load/fema_03_cost.sql"
else
  step "SKIPPING FEMA cost -- need BOTH FemaWebDisasterSummaries.csv and PublicAssistanceFundedProjectsDetails.csv"
fi

# --- noaa -------------------------------------------------------------
# NOAA ships ONE FILE PER YEAR and reissues corrected files for past
# years, so each year is DELETEd before being COPYed back in -- a blind
# append would double-count on every backfill.
psql_f "$SCRIPT_DIR/load/noaa_00_raw.sql"

# One file per year, either .csv or .csv.gz. NOAA also REISSUES a year with
# a later cYYYYMMDD stamp; when several files exist for the same year we
# keep only the newest, which sorts last because the stamp is the tail of
# the name. awk (not a bash 4 associative array) so this runs on the bash
# 3.2 that ships with macOS.
# `find`, not `ls`: a non-matching .csv.gz glob makes ls exit non-zero,
# which under `set -e` + `pipefail` kills this script SILENTLY at the
# assignment. find returns 0 when nothing matches.
noaa_files=$(
  find "$DATA_DIR/NOAA" -maxdepth 1 -type f \
       \( -name 'StormEvents_details-ftp_v1.0_d*.csv' \
       -o -name 'StormEvents_details-ftp_v1.0_d*.csv.gz' \) 2>/dev/null \
  | sort \
  | awk 'match($0, /_d[0-9][0-9][0-9][0-9]_/) { newest[substr($0, RSTART+2, 4)] = $0 }
         END { for (y in newest) print newest[y] }' \
  | sort
)

if [ -n "$noaa_files" ]; then
  n_years=$(printf '%s\n' "$noaa_files" | wc -l | tr -d ' ')
  step "Mirroring $n_years NOAA year file(s) into raw"
  printf '%s\n' "$noaa_files" | while IFS= read -r f; do
    [ -n "$f" ] || continue
    yr=$(basename "$f" | sed -E 's/.*_d([0-9]{4})_.*/\1/')
    # Replace the year rather than appending: a reissued file must not
    # double-count, and event_id carries a unique index that would fail.
    psql_c "DELETE FROM raw.storm_events WHERE year = $yr;"
    case "$f" in
      *.gz) gunzip -c "$f" ;;
      *)    cat "$f" ;;
    esac | copy_in "raw.storm_events FROM STDIN WITH (FORMAT csv, HEADER)"
    printf '    %s  %s\n' "$yr" "$(basename "$f")"
  done
fi

if psql_q "SELECT count(*) > 0 FROM raw.storm_events" | grep -q t; then
  step "Loading NOAA facts"
  psql_f "$SCRIPT_DIR/seeds/003_event_type.sql"
  psql_f "$SCRIPT_DIR/seeds/004_noaa_state_crosswalk.sql"
  psql_f "$SCRIPT_DIR/load/noaa_01_facts.sql"

  # NWS zone->county attribution. Optional: without the file, zone events
  # simply stay county-less, exactly as before.
  ZONE_FILE=$(find "$DATA_DIR/NOAA" -maxdepth 1 -type f -name 'bp*.dbx' 2>/dev/null | sort | tail -1)
  if [ -n "$ZONE_FILE" ]; then
    step "Mirroring NWS zone-county file: $(basename "$ZONE_FILE")"
    # TRUNCATE here, not in noaa_00_raw.sql: that file runs unconditionally
    # and the zone file is optional, so truncating there would empty the
    # table on any run without a bp*.dbx and never refill it.
    psql_c "TRUNCATE raw.nws_zone_county;"
    # CRLF, like CO-99-10: Postgres locks onto the line ending from row 1,
    # so an LF-only \. terminator would look like an embedded newline.
    bytetr -d '\r' < "$ZONE_FILE" \
      | copy_in "raw.nws_zone_county FROM STDIN WITH (FORMAT csv, DELIMITER '|')"
    # Vintage from the filename stamp (bp16ap26 -> 2026-04-16), so a newer
    # download re-dates the crosswalk instead of silently inheriting.
    zstamp=$(basename "$ZONE_FILE" | sed -E 's/^bp([0-9]{2})([a-z]{3})([0-9]{2})\.dbx$/\3-\2-\1/')
    zvint=$(python3 -c "
import sys,datetime
try:
    d=datetime.datetime.strptime(sys.argv[1],'%y-%b-%d'); print(d.strftime('%Y-%m-%d'))
except Exception: print('2026-04-16')" "$zstamp" 2>/dev/null || echo '2026-04-16')
    echo "    crosswalk vintage: $zvint"
    step "Building zone->county bridge"
    { echo "SET dip.zone_vintage = '$zvint';"; cat "$SCRIPT_DIR/load/noaa_02_zone_bridge.sql"; } \
      | $PSQL -f -
  else
    step "SKIPPING zone bridge -- no bp*.dbx file in $DATA_DIR/NOAA"
  fi
else
  step "SKIPPING NOAA -- no year files and raw.storm_events is empty"
fi

# --- verify -----------------------------------------------------------
# The verify output is ~200 lines. Asking a human to spot one FAIL row or
# one psql ERROR in that is a recipe for shipping a broken load, so the
# script reads it instead and exits non-zero. `\bFAIL\b` catches assertion
# rows; `ERROR:` catches a verify query that could not even run (a broken
# assertion is untested, not passed).
step "Verifying"
# No `trap` here -- cleanup() above already removes VERIFY_LOG. Adding a
# second EXIT trap would silently discard the staging cleanup.
VERIFY_LOG="$(mktemp -t dip-verify.XXXXXX)"

# --- serving layer ----------------------------------------------------
# LAST, because it reads the output of every fact loader above. This is
# the project's cache tier in table form -- see docs/api_design.md.
step "Rebuilding summary tables (serving layer)"
psql_f "$SCRIPT_DIR/load/rollup_01_county_year.sql"

verify_one() { $PG -f - < "$1"; }
{
  verify_one "$SCRIPT_DIR/verify/census.sql"
  verify_one "$SCRIPT_DIR/verify/pr.sql"
  if psql_q "SELECT count(*) > 0 FROM femadisaster" | grep -q t; then
    verify_one "$SCRIPT_DIR/verify/fema.sql"
  fi
  # cost tables are optional -- verify only if they were actually loaded
  if psql_q "SELECT to_regclass('femadisastercost') IS NOT NULL
               AND EXISTS (SELECT 1 FROM femadisastercost)" | grep -q t; then
    verify_one "$SCRIPT_DIR/verify/fema_cost.sql"
  fi
  if psql_q "SELECT count(*) > 0 FROM storm_event" | grep -q t; then
    verify_one "$SCRIPT_DIR/verify/noaa.sql"
  fi
  if psql_q "SELECT to_regclass('county_year_summary') IS NOT NULL
               AND EXISTS (SELECT 1 FROM county_year_summary)" | grep -q t; then
    verify_one "$SCRIPT_DIR/verify/rollup.sql"
  fi
} 2>&1 | tee "$VERIFY_LOG"

n_fail=$( grep -cE '\bFAIL\b'  "$VERIFY_LOG" || true)
n_err=$(  grep -cE 'ERROR:'    "$VERIFY_LOG" || true)
n_pass=$( grep -cE '\bPASS\b'  "$VERIFY_LOG" || true)
# DRIFT is a count that no longer matches the vintage it was pinned to.
# It is NOT a defect: FEMA declares new disasters and NOAA re-issues event
# files, so these move on their own. They are reported loudly and
# deliberately do not gate -- otherwise every monthly refresh would fail
# while every relational assertion passed. See db/verify/fema.sql.
n_drift=$(grep -cE '\bDRIFT\b' "$VERIFY_LOG" || true)

echo
if [ "$n_drift" -gt 0 ]; then
  echo "DRIFT -- ${n_drift} pinned count(s) no longer match the 2026-03 snapshot:"
  grep -E '\bDRIFT\b' "$VERIFY_LOG" | sed 's/^/    /'
  echo "  Expected on a refresh. Update the literals once you have looked."
  echo
fi

if [ "$n_fail" -gt 0 ] || [ "$n_err" -gt 0 ]; then
  echo "VERIFICATION FAILED -- ${n_fail} FAIL row(s), ${n_err} SQL error(s), ${n_pass} passing."
  echo "Search the output above for 'FAIL' and 'ERROR:'. The load is NOT trustworthy."
  exit 1
fi
echo "Done. ${n_pass} assertions PASS, 0 failures, 0 errors, ${n_drift} drift."
