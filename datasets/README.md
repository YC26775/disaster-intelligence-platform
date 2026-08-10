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
  FEMA/DisasterDeclarationsSummaries.csv
  NOAA/StormEvents_details-ftp_v1.0_dYYYY_cYYYYMMDD.csv    # one per year, 1996-present
```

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
