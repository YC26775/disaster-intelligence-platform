#!/usr/bin/env bash
# =====================================================================
# swap.sh -- promote a freshly built database to serving.
#
# rebuild.sh is destructive: it drops every curated table, including
# county_year_summary, which the API reads on every request. Run
# directly against the serving database that is an 85-minute window
# where the site is broken, and if the run fails partway it stays
# broken until someone notices.
#
# So the pipeline builds into a scratch database and this promotes it
# only after rebuild.sh has exited 0 with the verify gate passed. The
# serving database is untouched for the whole build; the switch itself
# is two renames.
#
# WHY RENAME AND NOT A TRANSACTION: ALTER DATABASE ... RENAME cannot run
# inside a transaction block, so there is a sub-second window between
# the two renames where the serving name does not resolve. A schema
# swap inside one database WOULD be transactional, but the loaders
# qualify tables as raw.* explicitly, so building into alternate
# schemas would mean rewriting 3,589 lines of tested SQL to gain
# milliseconds. Not worth it.
#
# The previous generation is kept as <db>_prev, not dropped, so a bad
# promotion can be reversed by running the two renames the other way.
# =====================================================================
set -euo pipefail

SERVE="${PGDATABASE:?PGDATABASE (the serving database) must be set}"
BUILD="${DIP_BUILD_DB:?DIP_BUILD_DB must be set}"
PREV="${SERVE}_prev"

# Connect to the maintenance database: you cannot rename a database you
# are connected to.
adm() { psql -d postgres -v ON_ERROR_STOP=1 -qtAc "$1" < /dev/null; }

echo ">>> pre-flight checks on ${BUILD}"
exists() { [ "$(adm "SELECT count(*) FROM pg_database WHERE datname='$1'")" = "1" ]; }
exists "$BUILD" || { echo "build database ${BUILD} does not exist -- nothing to promote." >&2; exit 1; }

# Last line of defence before touching production. The verify gate has
# already passed by the time we get here; this is the cheap structural
# re-check that the thing we are about to serve is not empty.
# Read both counts up front. A missing table here means the build never
# got far enough to create it, so say that plainly rather than letting a
# bare psql "relation does not exist" be the explanation.
read_count() {
  psql -d "$BUILD" -qtAc "SELECT count(*) FROM $1" < /dev/null 2>/dev/null || {
    echo "cannot read ${1} in ${BUILD} -- the build is incomplete. Refusing to promote." >&2
    exit 1
  }
}
n_county=$(read_count county)
n_rollup=$(read_count county_year_summary)
echo "    county=${n_county}  county_year_summary=${n_rollup}"
[ "$n_county" -eq 3247 ] || { echo "county is ${n_county}, expected 3247 -- refusing to promote." >&2; exit 1; }
[ "$n_rollup" -gt 0 ]    || { echo "county_year_summary is empty -- refusing to promote." >&2; exit 1; }

# Drop the generation before last, so at most two copies are kept.
if exists "$PREV"; then
  echo ">>> dropping previous generation ${PREV}"
  adm "SELECT pg_terminate_backend(pid) FROM pg_stat_activity
       WHERE datname='${PREV}' AND pid <> pg_backend_pid()" >/dev/null
  adm "DROP DATABASE ${PREV}"
fi

echo ">>> promoting ${BUILD} -> ${SERVE}"
if exists "$SERVE"; then
  # Close the API's pooled connections. psycopg reopens on the next
  # invocation; without this the rename fails outright.
  killed=$(adm "SELECT count(*) FROM (
                  SELECT pg_terminate_backend(pid) FROM pg_stat_activity
                  WHERE datname='${SERVE}' AND pid <> pg_backend_pid()) t")
  echo "    closed ${killed} connection(s) to ${SERVE}"
  adm "ALTER DATABASE ${SERVE} RENAME TO ${PREV}"
fi
adm "ALTER DATABASE ${BUILD} RENAME TO ${SERVE}"

echo ">>> promoted. ${SERVE} is the new build; ${PREV} is the previous one."
echo "    To roll back:"
echo "      ALTER DATABASE ${SERVE} RENAME TO ${BUILD};"
echo "      ALTER DATABASE ${PREV} RENAME TO ${SERVE};"
