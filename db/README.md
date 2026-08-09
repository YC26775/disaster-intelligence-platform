# Database — build & reproduce

The whole database is rebuildable from raw government source files and the SQL in this
directory. Nothing here is hand-edited state.

```bash
./db/rebuild.sh          # build or refresh (idempotent — safe to re-run)
./db/rebuild.sh --drop   # tear down curated tables, then rebuild from scratch
```

**Verified:** a `--drop` rebuild produces tables byte-identical (md5 of all rows) to the
hand-built database, across `state`, `county`, `countyfipscrosswalk`, `countydemographic`,
`femadisaster`, `femacountydesignation` and `femaareadesignation`.

## Layout

```
db/
  migrations/   schema only — CREATE TABLE, constraints, indexes
    001_dimensions.sql        state, county, countyfipscrosswalk, countydemographic
    002_facts_fema.sql        femadisaster, femacountydesignation, femaareadesignation, reject_rows
  seeds/        curated rows that have no source file (hand-researched, few, stable)
    001_county_historical.sql       12 retired split/regroup county codes
    002_countyfipscrosswalk.sql      5 rename/merge code changes
  load/         source file -> table transforms, prefixed by dataset
    census_00_staging.sql .. census_04_cleanup.sql
    fema_01_facts.sql
  verify/       acceptance tests — every `result` column must read PASS
    census.sql, fema.sql
  rebuild.sh    orchestrates all of the above in FK-safe order
```

Naming: `<dataset>_<NN>_<step>.sql`. NOAA lands as `noaa_01_*.sql` alongside `fema_01_facts.sql`.

## Schemas

| Schema | Contents | Rule |
| :-- | :-- | :-- |
| `raw` | `raw.fema_declarations`, later `raw.storm_events` | Immutable mirror of the source file. Never edited, never fixed in place. Stands in for the S3 raw lake. |
| `public` | dimensions, curated facts, rollups, views | All derived. Any table here can be dropped and rebuilt from `raw` + this directory. |

## Source files

Not in git — they are large (~55 MB) and freely re-downloadable. Place them under
`$DATA_DIR` (default `~/Documents/projects/database_localTesting`), or set `DATA_DIR`.

| File | Path under `$DATA_DIR` | Source |
| :-- | :-- | :-- |
| `national_state2020.txt` | `Census/relations/state/` | [Census ANSI state file](https://www.census.gov/library/reference/code-lists/ansi.html) |
| `state-geocodes-v2025.csv` | `Census/relations/state/` | [Census region/division reference files](https://www.census.gov/programs-surveys/popest/geographies/reference-files.html) |
| `2025_Gaz_counties_national.txt` | `Census/relations/county/` | [Census Gazetteer — counties](https://www.census.gov/geographies/reference-files/time-series/geo/gazetteer-files.html) |
| `CO-99-10.txt` | `Census/relations/countydemographic/` | [PEP 1990s county estimates](https://www2.census.gov/programs-surveys/popest/datasets/1990-2000/counties/asrh/) |
| `co-est00int-tot.csv` | `Census/relations/countydemographic/` | [PEP 2000s intercensal](https://www2.census.gov/programs-surveys/popest/datasets/2000-2010/intercensal/county/) |
| `co-est2020-alldata.csv` | `Census/relations/countydemographic/` | [PEP vintage 2020](https://www2.census.gov/programs-surveys/popest/datasets/2010-2020/counties/totals/) |
| `co-est2025-alldata.csv` | `Census/relations/countydemographic/` | [PEP vintage 2025](https://www2.census.gov/programs-surveys/popest/datasets/2020-2025/counties/totals/) |
| `DisasterDeclarationsSummaries.csv` | `FEMA/` | [OpenFEMA v2](https://www.fema.gov/openfema-data-page/disaster-declarations-summaries-v2) |
| `StormEvents_details-ftp_v1.0_dYYYY_*.csv` | `NOAA/` | [NOAA Storm Events bulk](https://www.ncei.noaa.gov/pub/data/swdi/stormevents/csvfiles/) |

The FEMA raw table is loaded separately (it predates `rebuild.sh`):

```bash
docker exec -i dip-pg psql -U postgres -d disaster \
  -c "\copy raw.fema_declarations FROM STDIN WITH (FORMAT csv, HEADER)" \
  < "$DATA_DIR/FEMA/DisasterDeclarationsSummaries.csv"
```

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
  geography lists only. Applied to historical events it deletes every Connecticut event
  before 2022.
- **The container has no host mount**, so `\copy` inside it cannot see host paths. Files
  are piped in over STDIN, which also keeps the loaders portable to RDS.
