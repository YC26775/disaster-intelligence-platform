# Database — build & reproduce

The whole database is rebuildable from raw government source files and the SQL in this
directory. Nothing here is hand-edited state.

## Quickstart (from nothing)

**Prerequisites:** Docker Desktop, `bash`, and ~1.5 GB of source files (see
[Source files](#source-files) — they are not in git). A full rebuild takes roughly
10 minutes, almost all of it COPYing the 31 NOAA year files; the transforms are ~50s.

```bash
# 1. start Postgres (creates the `disaster` database on first run)
docker volume create dip_pgdata          # only if it does not already exist
docker compose up -d

# 2. download the source files into $DATA_DIR  (see the table below)

# 3. build everything: schema, dimensions, seeds, facts, then verify
./db/rebuild.sh
```

That is the whole process. `rebuild.sh` runs every migration, loader and seed in FK-safe
order and finishes by asserting the result — you do **not** run anything in `migrations/`,
`seeds/` or `load/` by hand.

> **Already have a `dip-pg` container from `docker run`?** Compose will refuse to start with
> `container name "/dip-pg" is already in use`. Either keep using the container you have
> (`docker start dip-pg`) and ignore compose entirely, or hand it over to compose:
>
> ```bash
> docker stop dip-pg && docker rm dip-pg   # data is in the dip_pgdata VOLUME, not the container
> docker compose up -d
> ```
>
> Removing the container does not touch the volume, so no data is lost.

It stops with a clear message if the container is not running, the database does not exist,
or a source file is missing. Success looks like:

```
Done. 144 assertions PASS, 0 failures, 0 errors.
```

`rebuild.sh` greps the verify output itself and **exits non-zero** on any `FAIL` row or SQL
`ERROR:`, so a broken load cannot be mistaken for a good one by skim-reading the log.

If you do not see that line, it failed — scroll up, the error is printed. Leftover
`staging_*` tables always mean the run aborted partway.

**Re-running:**

```bash
./db/rebuild.sh          # refresh in place (idempotent, upserts)
./db/rebuild.sh --drop   # tear down curated tables, rebuild from scratch
```

Use `--drop` when a source's *shape* changes, not just its values: the normal path upserts
and therefore never deletes rows that vanished upstream. `--drop` removes the curated tables
only — the `raw` schema is never touched, so no re-download is needed.

**Known limitation — interrupted mirror.** The raw mirror steps are `TRUNCATE`-then-`COPY`
(FEMA) and `DELETE year`-then-`COPY` (NOAA), and each pair is two separate statements. If a
run dies in between — the machine sleeps, Docker stops — that one raw table (or one NOAA
year) is left empty. Nothing is lost: the source file is on disk and re-running `rebuild.sh`
restores it, and `verify/*.sql` test 1 fails loudly while it is inconsistent. Curated tables
are unaffected because the transforms upsert.

**Verified — full-database reproducibility.** A from-scratch build into an empty database
(`DB=dip_test ./db/rebuild.sh`, see [Testing a from-scratch build](#testing-a-from-scratch-build))
produces **all 16 curated tables byte-identical** (md5 over every row) to a `disaster` database
refreshed by the same script — `state`, `county`, `countyfipscrosswalk`, `countydemographic`,
`event_type`, `noaa_state_crosswalk`, `femadisaster`, `femacountydesignation`,
`femaareadesignation`, `femadisastercost`, `femapacountyobligation`, `femapastateobligation`,
`zone_county_crosswalk`, `storm_episode`, `storm_event` and `storm_event_county`.

> **The database is downstream of this directory, not the other way round.** A DB that has not
> been rebuilt since a seed or loader changed is *stale*, and comparing against it will show a
> difference that is not a reproducibility bug. This bit for real: after `seeds/005` added the
> island-area counties, a working database that had not been re-run still quarantined **186 Guam
> events** as `UNMAPPED_FIPS` that a clean build loads correctly. Every other table matched
> exactly. When in doubt, re-run `rebuild.sh` before trusting a diff.

## Layout

```
db/
  migrations/   schema only — CREATE TABLE, constraints, indexes
    000_schemas.sql           raw + etl schemas
    001_dimensions.sql        state, county, countyfipscrosswalk, countydemographic
    002_facts_fema.sql        femadisaster, femacountydesignation, femaareadesignation, etl.reject_rows
    003_facts_noaa.sql        event_type, storm_episode, storm_event, etl.county_name_keys()
    004_zone_bridge.sql       zone_county_crosswalk, storm_event_county, storm_event.sourcezone
    005_noaa_state_crosswalk.sql  NOAA territory state codes (PR 99 -> 72)
    006_zone_resolution.sql   etl.zone_name_key(), storm_event_county.zoneresolution
    007_event_scope.sql       storm_event.ismarine (GENERATED -- marine = out of scope)
    008_facts_fema_cost.sql   femadisastercost, femapacountyobligation, femapastateobligation
    009_summary.sql           county_year_summary, county_year_metrics (VIEW)
    010_sort_indexes.sql      covering indexes for the API's sort paths
    011_areakind_generated.sql  femaareadesignation.areakind -> GENERATED
    012_split_quarantine.sql  etl.unattributed; splits the quarantine by grain
  seeds/        curated rows that have no source file (hand-researched, few, stable)
    001_county_historical.sql       12 retired split/regroup county codes
    002_countyfipscrosswalk.sql      5 rename/merge code changes
    003_event_type.sql              NOAA label -> analytical category
    004_noaa_state_crosswalk.sql    4 NOAA territory state codes
    005_county_territories.sql     13 island-area county-equivalents
  load/         source file -> table transforms, prefixed by dataset
    census_00_staging.sql .. census_04_cleanup.sql
    census_03b_pr.sql         Puerto Rico municipios (separate Census products)
    fema_00_raw.sql           raw landing table (mirror of the CSV)
    fema_01_facts.sql         raw -> curated facts
    noaa_00_raw.sql           raw landing table (one file per year)
    noaa_01_facts.sql         raw -> curated facts, 4-tier county resolution
    noaa_02_zone_bridge.sql   NWS zone -> county attribution (the bridge)
  verify/       acceptance tests — every `result` column must read PASS
    census.sql, pr.sql, fema.sql, noaa.sql
  rebuild.sh    orchestrates all of the above in FK-safe order
```

Naming: `<dataset>_<NN>_<step>.sql`.

## Schemas

| Schema | Contents | Rule |
| :-- | :-- | :-- |
| `raw` | `raw.fema_declarations`, `raw.storm_events` | Immutable mirror of the source file. Never edited, never fixed in place. Stands in for the S3 raw lake. |
| `etl` | `etl.reject_rows`, `etl.unattributed`, later watermarks/batch history | Operational plumbing. Derived and rebuildable, but never analytical — no API query reads from it. |
| `public` | dimensions, curated facts, rollups, views | All derived. Any table here can be dropped and rebuilt from `raw` + this directory. |

The split makes the API's security boundary **structural**: its read-only role is granted on
`public` only, so it can never reach raw payloads or ETL internals — and that stays true as
new tables are added, without maintaining a denylist.

**Census uses no `raw` table.** Its four small files load into `staging_*` tables that are
created and dropped inside a single run; the dimension tables *are* the durable artifact.
FEMA and NOAA get persistent `raw` mirrors because they are large, reprocessed repeatedly,
and reissued upstream.

## Testing a from-scratch build

To prove the rebuild works without touching your working database, point it at a throwaway
one. **No new container needed** — a database already isolates everything.

```bash
# 1. create an empty database
docker exec dip-pg psql -U postgres -c "CREATE DATABASE dip_test;"

# 2. build into it — DB= is the only change; `disaster` is never opened
DB=dip_test ./db/rebuild.sh

# 3. inspect it (\q to exit — an open session blocks the drop in step 4)
docker exec -it dip-pg psql -U postgres -d dip_test

# 4. delete it
docker exec dip-pg psql -U postgres -c "DROP DATABASE dip_test;"
```

If step 4 fails with `database "dip_test" is being accessed by other users`, a psql session
is still attached. Force it:

```bash
docker exec dip-pg psql -U postgres \
  -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname='dip_test';" \
  -c "DROP DATABASE dip_test;"
```

Expected row counts on success. **The FEMA figures are a snapshot, not a constant** —
OpenFEMA publishes a live file and new declarations land continuously, so every
FEMA-derived count below grows with each refresh. The NOAA and Census figures are stable,
because those are closed historical datasets. Counts below were taken 2026-03; as of
2026-12 the FEMA source carried 70,702 rows.

| table | rows | | table | rows |
| :-- | --: | :-- | :-- | --: |
| `state` | 57 | | `raw.fema_declarations` † | 70,088 |
| `county` | 3,247 | | `femadisaster` † | 5,214 |
| `countyfipscrosswalk` | 5 | | `femacountydesignation` † | 67,570 |
| `countydemographic` | 96,610 | | `femaareadesignation` † | 1,598 |
| `staging_*` | 0 | | `etl.reject_rows` (FEMA) † | 83 |
| `noaa_state_crosswalk` | 4 | | of which PR (`72*`) | 2,340 |
| `raw.storm_events` (1996–2026) | 1,803,985 | | `storm_event` | 1,801,528 |
| `storm_episode` | 397,177 | | `etl.reject_rows` (NOAA) | 2,457 |
| | | | `etl.unattributed` (NOAA) | 89,231 |

† Moves with every FEMA refresh. See the note above.
| `event_type` | 66 | | `raw.nws_zone_county` | 4,875 |
| `zone_county_crosswalk` | 4,807 | | `storm_event_county` | 1,791,657 |

FEMA cost tables (optional — loaded only if both cost CSVs are present):

| table | rows | | table | rows |
| :-- | --: | :-- | :-- | --: |
| `raw.fema_disaster_summaries` | 4,003 | | `femadisastercost` | 3,975 |
| `raw.fema_pa_projects` | 847,001 | | `femapacountyobligation` | 26,401 |
| `etl.reject_rows` (FEMA_PA) | 663 | | `femapastateobligation` | 2,326 |

`zone_county_crosswalk` is 4,807 not 4,875: 27 rows are duplicate (state, zone, FIPS) triples
collapsed by the loader (one row per disjoint polygon, differing only in centroid), and 41
more carry FIPS in `64*`/`68*`/`70*` — Micronesia, the Marshall Islands and Palau, sovereign
nations that are out of scope by design and have no `county` row to reference.

`storm_event_county` holds **1,791,657 rows** for **1,660,974 distinct events** — more rows
than events because a zone event fans out to every county its zone overlaps.
`countydemographic` includes **2,340 Puerto Rico rows**, of which **234 are interpolated**
(`source = 'PR-99-1-INT'`, 1996-1998).

### Reading the two quarantine tables correctly

The quarantine is **two tables, because there are two grains.** One question tells them
apart: **is the row in the curated fact table?**

`etl.reject_rows` — it is **not**. The row did not load; nothing downstream can see it.

| reason | rows | |
| :-- | --: | :-- |
| `UNMAPPED_FIPS` | 2,418 | built code is not a county and no unambiguous name match |
| `NAME_CODE_MISMATCH` | 39 | code resolves to a real county, `cz_name` names a different one |

`etl.unattributed` — it **is**. The row loaded; one attribute is `NULL`. These events still
count in every aggregate that does not need that attribute.

| reason | `attribute` | rows | |
| :-- | :-- | --: | :-- |
| `ZONE_UNMAPPED` | `county` | 64,424 | zone retired, no successor in the NWS file |
| `ZONE_NAME_MISMATCH` | `county` | 24,757 | zone number redrawn or reused |
| `UNPARSEABLE_DAMAGE` | `damage` | 50 | event loaded, damage columns `NULL` |

**Filter `etl.unattributed` on `attribute`, not on reason codes.** "Events with no county" is
`WHERE attribute = 'county'` — 89,181 rows, not the table's 89,231. The other 50 are
`UNPARSEABLE_DAMAGE`, and **48 of them ARE county-attributed**; counting the table wholesale
double-counts those 48 and breaks the identity below.

**Why two tables.** 89,181 zone events in a table called `reject_rows` read as 89,181 events
missing from `storm_event`. They are not — all are loaded, carrying **$174.87 bn** of damage
across 45 event types and 1996–2026, and only `fips` is `NULL`. One name made the failure
rate look **36× worse** than it is (3,203 real load failures vs 92,434 rows), and the
distinction had to be re-stated in every query that touched the table — four verify tests and
the `/meta` endpoint each carried their own copy of the reason-code list, which is how the
`ZONE_*` codes once broke verify test 1. Split in migration `012`; see correction #34.

**Marine events are in NEITHER table.** They are out of **scope** — not a load failure, not
an attribution failure — see `storm_event.ismarine`. The books close on three terms:

```
attributed 1,660,974 + quarantined 89,181 + out-of-scope 51,373 = loaded 1,801,528
                                                                  unaccounted = 0
```

> **Design rule.** Quarantine holds only what would otherwise be **lost** — an unloaded
> row's payload, or a verdict that cannot be re-derived. Anything derivable from the fact
> itself belongs as a **column on the fact**. Marine was briefly quarantined as
> `MARINE_NO_COUNTY`; it added 78 MB of duplicated payload conveying nothing, grew ~3,000
> rows a year, and made "correct by nature" the largest entry in the table. Retired in
> migration `007`. **Scope → column. Failure → quarantine, at the grain that failed.**

## Source files

Not in git — ~1.5 GB, freely re-downloadable. They live in `datasets/` at the repo root
(`$DATA_DIR`, repo-relative by default so a fresh clone needs no configuration).
See [`../datasets/README.md`](../datasets/README.md) for the expected tree and notes for a
download script.

| File | Path under `$DATA_DIR` | Source |
| :-- | :-- | :-- |
| `national_state2020.txt` | `Census/relations/state/` | [Census ANSI state file](https://www.census.gov/library/reference/code-lists/ansi.html) |
| `state-geocodes-v2025.csv` ‡ | `Census/relations/state/` | [Census region/division reference files](https://www.census.gov/programs-surveys/popest/geographies/reference-files.html) |
| `2025_Gaz_counties_national.txt` | `Census/relations/county/` | [Census Gazetteer — counties](https://www.census.gov/geographies/reference-files/time-series/geo/gazetteer-files.html) |
| `CO-99-10.txt` § | `Census/relations/countydemographic/` | [PEP 1990s county estimates](https://www2.census.gov/programs-surveys/popest/datasets/1990-2000/counties/asrh/) |
| `co-est00int-tot.csv` | `Census/relations/countydemographic/` | [PEP 2000s intercensal](https://www2.census.gov/programs-surveys/popest/datasets/2000-2010/intercensal/county/) |
| `co-est2020-alldata.csv` | `Census/relations/countydemographic/` | [PEP vintage 2020](https://www2.census.gov/programs-surveys/popest/datasets/2010-2020/counties/totals/) |
| `co-est2025-alldata.csv` | `Census/relations/countydemographic/` | [PEP vintage 2025](https://www2.census.gov/programs-surveys/popest/datasets/2020-2025/counties/totals/) |
| `DisasterDeclarationsSummaries.csv` | `FEMA/` | [OpenFEMA v2](https://www.fema.gov/openfema-data-page/disaster-declarations-summaries-v2) |
| `FemaWebDisasterSummaries.csv` | `FEMA/` | [OpenFEMA v1](https://www.fema.gov/openfema-data-page/fema-web-disaster-summaries-v1) — disaster-level dollars |
| `PublicAssistanceFundedProjectsDetails.csv` | `FEMA/` | [OpenFEMA v2](https://www.fema.gov/openfema-data-page/public-assistance-funded-projects-details-v2) — county-level dollars, 277 MB |
| `StormEvents_details-ftp_v1.0_dYYYY_*.csv` | `NOAA/` | [NOAA Storm Events bulk](https://www.ncei.noaa.gov/pub/data/swdi/stormevents/csvfiles/) |
| `bp<DDmmmYY>.dbx` (zone→county) | `NOAA/` | [NWS Zone-County Correlation](https://www.weather.gov/gis/ZoneCounty) |

‡ **Not a direct download.** Census publishes this only as `state-geocodes-v2025.xlsx`
(under `popest/geographies/2025/`); the `.csv` in the tree is a local conversion of it.
The original spreadsheet is kept beside it in `Census/relations/state/raw/`.

§ **Upstream the file is lowercase** (`co-99-10.txt`). The tree and `rebuild.sh` both use
the uppercase name, which agree with each other, so nothing breaks on macOS — its
filesystem is case-insensitive by default. A download script that saves the upstream name
verbatim onto a case-sensitive filesystem will fail `need()`; rename on download, or
change both `need()` and the loader.

`rebuild.sh` mirrors the FEMA CSV into `raw.fema_declarations` itself (full `TRUNCATE` +
`COPY`). If the CSV is absent it falls back to whatever is already in `raw`, so a refresh
still works without the 22 MB file on disk.

## Gotchas encoded in these loaders

Each of these silently corrupts data if you get it wrong. They are why the transforms look
more defensive than the file formats suggest.

- **`SUMLEV` is `'50'` in `co-est00int` but `'050'` in the 2020/2025 files.** A string
  compare matches one and silently loads zero rows from the others. Filters cast to `INT`.
- **`STATE`/`COUNTY` are unpadded in some vintages** (`1`,`1`) and padded in others
  (`01`,`001`). Always `LPAD` before concatenating.
- **Merge collapse.** A pre-merge vintage holds both halves of a later merge, and both
  resolve to one canonical FIPS — a PK violation. Demographics must `GROUP BY` +
  `SUM`. Events must **not**: they are keyed by `EventID` and simply coexist.
- **The crosswalk is exceptions-only.** Every code not in it resolves to itself. Resolve
  with `COALESCE(x.canonicalfips, raw_fips)` before validating; never join a raw
  source FIPS straight to `county`.
- **`ishistorical = FALSE` is not a general filter.** It is correct for present-day
  geography lists only. Applied to events it deletes **all 6,542** Connecticut events, not
  just the pre-2022 ones — see the next bullet.
- **⚠️ Connecticut is split across two geographies that never meet.** NOAA/NWS still code CT
  events to the 8 **legacy counties** (`09001`–`09015`, `ishistorical = TRUE`); the 9
  **planning regions** (`09110`–`09190`) receive **zero** events. Population runs the other
  way — legacy counties are covered 1996–2019, planning regions 2020–2025. So a ranking
  filtered on `NOT ishistorical` shows no Connecticut at all, and a per-capita join returns
  `NULL` for CT from 2020 on (1,466 bridge rows). Closing this needs the Census
  town→planning-region relationship file, which is out of MVP scope. Report CT as a
  disclosed exception — never as a zero. Verify test 29.
- **Per-capita has exactly three blind spots, and they are asserted as a closed set.**
  2,098 of 1,766,965 county-attributed rows (0.119%) have no population for their year:
  island areas (481 — Census publishes no annual series), CT 2020+ (1,466, above), and two
  counties that did not yet exist when the event happened (151 — `08014` Broomfield created
  2001, `02105` Hoonah-Angoon created 2007, both fed by a *present-day* NWS zone file).
  Verify test 28 fails if that set grows, because the real risk is a new vintage or zone file
  silently widening it. Note that verify test 14 uses an INNER JOIN and cannot see any of
  this — an inner join to `countydemographic` hides the gap rather than reporting it.
- **The container has no host mount**, so `\copy` inside it cannot see host paths. Files
  are piped in over STDIN, which also keeps the loaders portable to RDS.
- **County-grain queries must read `storm_event_county`, never `storm_event.fips`.** A zone
  event covers N counties; the bridge carries the weight. `SUM(measure * allocation)` over
  the bridge, `SUM(measure)` over `storm_event` for national totals. Verify tests 15–17
  enforce that the two agree exactly.
- **The NWS zone file has duplicate (state, zone, FIPS) triples** — a zone with several
  disjoint polygons gets one row per polygon, differing only in centroid. The loader
  `GROUP BY`s them; without that, `ON CONFLICT DO UPDATE` errors on the repeated key.
- **Zone names run to 131 characters**, so `zonename` is `VARCHAR(200)`.
- **NOAA and NWS spell the same zone name differently** — `S & SE GRAND` vs
  `South and Southeast Grand`. `etl.zone_name_key()` expands the abbreviations before the
  corroboration check; without it, ~3,500 live zones read as disagreements and quarantine.
  It normalises **spelling only**. Loosening it to substring matching would rescue ~8,900
  more events and silently mis-attribute every zone **split** (`Boulder` ⊂ `Boulder and
  Jefferson`) — measured and rejected; see migration `006`.
- **`storm_event_county.zoneresolution` records how the zone key was resolved** — `NULL`
  (county-coded), `'direct'`, `'normalized'`, or `'renumbered'`. `'renumbered'` re-keys an
  event onto a zone that carries its name under a new number, so it rests on the name alone.
  An analysis wanting only direct evidence filters `zoneresolution <> 'renumbered'`.
- **County-grain analysis must filter `WHERE NOT storm_event.ismarine`.** 51,373 events are
  over open water and can never have a county. The predicate is non-obvious — `cz_type='M'`
  alone misses the *larger* group, 43,860 `cz_type='Z'` rows under marine pseudo-states like
  `GULF OF MEXICO` — so it is materialised once as a `GENERATED` column rather than left to
  each caller. Marine events still count toward national damage and casualty totals.
- **Marine is scope, not failure**, so it is a column and in neither quarantine table. Verify
  tests 21–24 hold the line, including that the retired `MARINE_NO_COUNTY` code never
  returns.
- **⚠️ FEMA `county = 'Statewide'` rows carry a REAL county code, and it is a trap.** The code
  is the *applicant's* address — for a state agency, the state capital (WV→Kanawha,
  LA→East Baton Rouge, FL→Leon, NY→Albany, TX→Travis). Attributing on it would put
  **$142 billion, ~half of all PA money, onto twenty capital counties** with nothing erroring.
  The name outranks the code; those dollars live in `femapastateobligation`. Verify FC-4.
- **⚠️ 52.9% of PA dollars are NOT county-attributable.** Any "federal dollars per county"
  view is built on under half the money and must say so.
- **⚠️ FEMA money can be NEGATIVE.** Deobligation is real — disaster 3428 (COVID-19) nets
  −$23.5M. Render negatives as recoveries; never clamp to zero, which would break the
  reconciliation against FEMA's own totals.
- **⚠️ FEMA incident dates: 2 are broken, 15 look broken and mostly are not.** Only
  `incidentenddate < incidentbegindate` is unambiguously wrong — disasters **2199** and
  **2202**, both 1998 fire-management declarations. The other 15 are declarations dated
  *before* the incident began, and **most of those are correct**: FEMA issues pre-landfall
  `EM` declarations 1–2 days ahead of a hurricane or typhoon (3403, 3598, 3602, 3408). Only
  the large leads are plausibly typos — **1107** (−266 days), **2311** (−120), **2194** (−30).
  Pinned by a verify assertion rather than corrected: the source is authoritative and we do
  not invent dates. This matters because NOAA and FEMA have **no row-level key** and are
  correlated only at county × time-window grain, so a backwards window silently matches the
  wrong storms. A time-window join should filter `incidentenddate >= incidentbegindate` and
  fall back to declaration date for the rest — but must **not** treat a negative
  declaration lead as invalid, or it will drop real pre-landfall declarations.
- **FEMA obligations are "as of", never final** — they accrue for years. Always surface
  `femadisastercost.sourcerefresh` alongside any figure.
- **NEVER sum NOAA damage and FEMA obligations.** Total economic loss vs the federal share of
  eligible costs; insured losses are in one and excluded from the other. The *gap* is the
  interesting quantity, not the sum.
- **Download all three FEMA CSVs together.** `DisasterDeclarationsSummaries` is the parent of
  both cost files; if it is older, newer disasters quarantine as `COST_ORPHAN_DISASTER`.
- **Puerto Rico ships in separate Census products** (`PR/` subfolder) and NOAA codes it as
  `STATE_FIPS = 99`, not 72 — see `noaa_state_crosswalk`. The county code is deliberately
  NOT remapped; only the state is, and only to feed the name lookup.
- **`countydemographic` holds 234 MODELLED rows** — PR 1996-1998, `source = 'PR-99-1-INT'`,
  interpolated because Census publishes no annual PR municipio series for the 1990s. Every
  other row is a published figure. Exclude with `source NOT LIKE '%-INT'`.
- **Both quarantine tables are rebuilt, not appended.** Each fact loader deletes its own
  source's rows first, so a row that starts loading successfully stops being reported as
  rejected. An append-only quarantine is a log of every past bug; a rebuilt one is a
  statement of current health, and only the second can shrink when a rule improves.
