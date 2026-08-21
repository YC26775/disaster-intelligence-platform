# datasets/

**Nothing in this directory is in git** — it is ~1.5 GB of freely re-downloadable
government source files, and GitHub hard-rejects anything over 100 MB. Only this README
is tracked; `.gitignore` excludes the rest.

Expected layout (what `db/rebuild.sh` reads):

```
datasets/
  Census/relations/state/national_state2020.txt
  Census/relations/state/state-geocodes-v2025.csv
  Census/relations/county/2025_Gaz_counties_national.txt
  Census/relations/countydemographic/CO-99-10.txt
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
