# Disaster Intelligence Platform

Forty years of US disaster data — NOAA storm events, FEMA declarations and Census
population — reconciled onto one county key and served from AWS.

**[dkzfe4qh7ix68.cloudfront.net](https://dkzfe4qh7ix68.cloudfront.net)** ·
[![CI](https://github.com/YC26775/disaster-intelligence-platform/actions/workflows/ci.yml/badge.svg)](https://github.com/YC26775/disaster-intelligence-platform/actions/workflows/ci.yml)

Three federal agencies publish disaster data that nobody can join. NOAA records physical
storm events by county *or* by forecast zone. FEMA records administrative declarations by
county, with its own idea of what a county is. The Census renames and renumbers counties as
they merge and split. This project reconciles all three and lets you ask questions that
span them — which counties take the most damage, which get declared, and how often those
are the same counties.

| | |
| :-- | --: |
| NOAA storm events, 1996 onward | 1,842,546 |
| …recorded against a forecast zone, not a county | 40.6% |
| FEMA disaster declarations | 5,299 |
| FEMA public-assistance obligations, county-attributable | $135.6bn |
| Census county-year population rows | 96,610 |
| US counties on the canonical key | 3,247 |
| County-year summary rows served | 394,984 |
| Assertion results on every rebuild | 147 |

## What it does

Six views over the same reconciled data: a national map, a county detail page, a
side-by-side comparison of up to five counties, rankings, trends over time, and an event
explorer with filters and pagination. The API behind them is seven routers of read-only
SQL, documented at [`/api/docs`](https://dkzfe4qh7ix68.cloudfront.net/api/docs).

## How it is built

```
EventBridge Scheduler  ──▶  Step Functions ──▶  Ingest (Lambda, outside the VPC)
   monthly, 07:00 UTC            4 stages    ──▶  Provision (Fargate) — snapshot, restore
                                             ──▶  Rebuild   (Fargate) — db/rebuild.sh
                                             ──▶  Promote   (Fargate) — swap the pointer

                                    S3 raw zone  ──▶  RDS PostgreSQL 16
                                                            │
  Browser ──▶ CloudFront ──┬──▶ S3 (React bundle, private, OAC)
                           └──▶ API Gateway ──▶ Lambda ──▶ ┘
```

Sixteen AWS services, forty Terraform resource types, no NAT Gateway, no Kubernetes, no
Spark. [`docs/architecture.md`](docs/architecture.md) draws it properly and explains every
service, including the ones that were designed and then deliberately dropped.

## The parts worth reading

This is a portfolio project, so the interesting content is the reasoning, not the line
count. Four decisions it argues for:

**Zone events are bridged, not excluded.** NOAA records 40.6% of events against forecast
zones rather than counties. Dropping them loses marine, winter and heat events
systematically; fanning them out multiplies national damage by the county count. A bridge
table with `1/N` allocation weights makes both safe.
[`docs/data_integration_challenges.md`](docs/data_integration_challenges.md)

**The verify suite is a gate, not a log.** Six SQL files assert their way through the
finished database and emit 147 result rows; a single `FAIL` exits non-zero and nothing is
promoted. Seven of those rows report `DRIFT` rather than `FAIL` on purpose — they compare
against vintage counts that legitimately move when the source data refreshes, and
conflating that with a defect is how a gate decays into a warning nobody reads.
[`db/verify/`](db/verify)

**The database is rebuilt blue/green, not in place.** Rebuilding in place took the site
down for three hours. Now the pipeline snapshots the serving instance, restores it as a
second one, rebuilds and verifies there, and promotes only on success — about 13 minutes
of extra machine time for zero downtime and a free rollback point.
[`pipeline/promote-instance.sh`](pipeline/promote-instance.sh)

**The same script runs locally and in the cloud.** The Rebuild stage executes
[`db/rebuild.sh`](db/rebuild.sh) unmodified, which is why the assertions keep their meaning
after deployment. The cloud version is a deployment change, not a reimplementation.

Cost is measured rather than estimated. Every rate is divided out of a real bill against
the quantity AWS actually charged for, which is how the steady state is known to be
$18.27/month and 96% of that known to be one database instance and its public IPv4
address. [`docs/cost.md`](docs/cost.md)

## Repository layout

| path | what is in it |
| :-- | :-- |
| [`db/`](db) | 13 migrations, 5 seeds, 14 loaders, 6 verify suites, and `rebuild.sh` |
| [`backend/`](backend) | FastAPI read API — 7 routers, runs as a Lambda container |
| [`frontend/`](frontend) | React 19 + TypeScript + Leaflet, 6 pages |
| [`infrastructure/`](infrastructure) | Terraform, 14 files, every AWS resource |
| [`pipeline/`](pipeline) | The rebuild container and the promotion script |
| [`docs/`](docs) | Seven documents — start at [`docs/README.md`](docs/README.md) |
| [`.github/workflows/`](.github/workflows) | CI and deploy, federated with OIDC |

## Running it locally

The whole data pipeline runs on a laptop with no AWS account. Raw data is ~1.5 GB and is
not in the repo.

```bash
docker volume create dip_pgdata     # first run only
docker compose up -d                # Postgres 16, creates the `disaster` database
# fetch the source files into datasets/ — the expected tree, filenames and
# URLs are tabulated in db/README.md
./db/rebuild.sh                     # migrate, seed, load, roll up, verify
```

`rebuild.sh` is idempotent and ends by printing the verify report. Then:

```bash
cd backend  && pip install -r requirements.txt && uvicorn app.main:app --reload
cd frontend && npm install && npm run dev
```

Tests marked `nodb` need no database; the rest are integration tests against a loaded one.

```bash
cd backend && pytest -m nodb        # what CI runs
cd backend && pytest                # the full suite
```

## Data sources

All three are public, free and require no key.

- [NOAA Storm Events Database](https://www.ncei.noaa.gov/pub/data/swdi/stormevents/csvfiles/) — bulk CSVs, 1996 onward
- [FEMA OpenFEMA](https://www.fema.gov/about/openfema/data-sets) — disaster declarations and public-assistance obligations
- [US Census Population Estimates](https://www2.census.gov/programs-surveys/popest/datasets/) — county population by year
- [NWS public forecast zones](https://www.weather.gov/gis/PublicZones) — the zone-to-county bridge

Floored at 1996 deliberately: that is NOAA's own taxonomy-standardization boundary, and
mixing eras across it manufactures trends that are not in the data.
