# datasets/

**Nothing in this directory is in git** — it is ~1.5 GB of freely re-downloadable
government source files, and GitHub hard-rejects anything over 100 MB. Only this README
is tracked; `.gitignore` excludes the rest.

Expected layout (what `db/rebuild.sh` reads):

```
datasets/
  Census/relations/state/national_state2020.txt
  Census/relations/state/state-geocodes-v2025.csv                   # converted, see below
  Census/relations/county/2025_Gaz_counties_national.txt
  Census/relations/countydemographic/CO-99-10.txt                   # lowercase upstream
  Census/relations/countydemographic/co-est00int-tot.csv
  Census/relations/countydemographic/co-est2020-alldata.csv
  Census/relations/countydemographic/co-est2025-alldata.csv
  Census/relations/countydemographic/PR/pr-99-1.txt                  # REQUIRED
  Census/relations/countydemographic/PR/prm-est00int-agesex-5yr.csv  # REQUIRED
  Census/relations/countydemographic/PR/PRM-EST2020.csv              # REQUIRED
  Census/relations/countydemographic/PR/cc-est2025-agesex-72.csv     # REQUIRED
  FEMA/DisasterDeclarationsSummaries.csv
  FEMA/FemaWebDisasterSummaries.csv                        # optional (cost)
  FEMA/PublicAssistanceFundedProjectsDetails.csv           # optional (cost), 277 MB
  NOAA/StormEvents_details-ftp_v1.0_dYYYY_cYYYYMMDD.csv    # one per year, 1996-present
  NOAA/bp<DDmmmYY>.dbx                                     # optional (zone->county bridge)
```

**Required vs optional.** The eleven files marked REQUIRED (the four Census relations, the
four mainland demographic files and the four PR files) are checked by `rebuild.sh`'s `need()`
guard — a missing one stops the run immediately with `MISSING SOURCE FILE`. The optional
files degrade quietly instead, and the difference matters:

| Missing | Consequence |
| :-- | :-- |
| `bp*.dbx` | **No zone→county bridge.** Zone events load but attribute to no county, so county-grain analytics silently lose ~600k events — entire categories (hurricanes, winter storms, heat) show zero. `rebuild.sh` prints `SKIPPING zone bridge`. |
| either FEMA cost CSV | No `femadisastercost` / `femapa*obligation` tables. Both are needed; with one present the loader is skipped entirely, because it rebuilds all three tables in one transaction. |
| `DisasterDeclarationsSummaries.csv` | Falls back to whatever is already in `raw.fema_declarations`. |

A "successful" run that printed `SKIPPING` is not a complete database. Check the log.

Download URLs are documented in [`../db/README.md`](../db/README.md#source-files).
`scripts/download_datasets.sh` is intended to recreate this whole tree from scratch.
`backend/ingest/handler.py` now does the equivalent for the S3 raw zone, and every URL in
it has been verified — including the four that are not guessable from the landing pages:
`pr-99-1.txt` lives under `popest/tables/`, not `popest/datasets/`;
`cc-est2025-agesex-72.csv` is among the *county* files, because Puerto Rico is simply
FIPS 72 and no `municipios/` directory exists for the 2020–2025 vintage; and the two
above.

## Two names that do not match upstream

- **`state-geocodes-v2025.csv` is not something you can download.** Census publishes this
  table only as `state-geocodes-v2025.xlsx`, at
  `https://www2.census.gov/programs-surveys/popest/geographies/2025/state-geocodes-v2025.xlsx`.
  The `.csv` the loader reads is a local conversion of it, and the original spreadsheet
  is kept beside it in `Census/relations/state/raw/`. Anything rebuilding this tree
  automatically has to fetch the `.xlsx` and convert.
- **`CO-99-10.txt` is `co-99-10.txt` upstream.** The tree and `rebuild.sh` agree on the
  uppercase spelling, so nothing breaks on macOS, whose filesystem is case-insensitive by
  default. Save the upstream name verbatim onto a case-sensitive filesystem, though, and
  `need()` fails on a file that is sitting right there. Rename on download.

## Notes for whoever writes the download script

- **NOAA `cYYYYMMDD` suffix is a re-issue stamp, not a date to hardcode.** NOAA republishes
  corrected files for past years, so the exact filename changes. Match on
  `StormEvents_details-ftp_v1.0_d<year>_c*.csv` and take the newest — `rebuild.sh` already
  does this, keeping only the latest stamp per year.
- **`.csv.gz` is fine.** NOAA serves gzipped; `rebuild.sh` accepts either.
- **The `details` file is the only one required.** `fatalities` and `locations` are not
  loaded by the current schema.
- **Census encodings differ.** The PEP demographic CSVs are Latin-1, the Gazetteer is UTF-8.
  Do not "normalise" them on download — the loaders handle both, and re-encoding would
  break the byte-level reproducibility check.
