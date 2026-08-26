# Backend — Disaster Intelligence Platform API

Read-only FastAPI service over the Postgres database built by `../db/rebuild.sh`.

> **Read [`../docs/api_design.md`](../docs/api_design.md) first.** It documents five rules
> a naive query violates *silently* — no error, just a wrong number. This service exists to
> make those rules unavoidable.

## Run it locally

The database must be up first (`docker compose up -d` from the repo root).

```bash
cd backend
python3 -m venv .venv
.venv/bin/pip install -r requirements.txt
.venv/bin/uvicorn app.main:app --reload --port 8000
```

Then open **<http://localhost:8000/docs>** — FastAPI generates interactive OpenAPI docs from
the type hints, so every endpoint is clickable and testable in the browser.

Defaults already match `docker-compose.yml`, so no configuration is needed locally. To point
elsewhere, copy `.env.example` to `.env`.

## Test it

```bash
cd backend
.venv/bin/python -m pytest tests/ -q
```

19 integration tests, ~4 seconds. They run against the **real** local database, not fixtures:
the entire risk in this service is whether it reads the database *correctly*, and a mock
would happily return whatever a wrong query asked for.

Several tests assert specific documented traps — that a Drought ranking is non-empty (proving
it reads the bridge, not `storm_event.fips`), that per-capita rankings exclude null
population instead of sorting it as zero, that `/counties/{fips}` pads `6001` to `06001`, and
that a retired FIPS resolves through the crosswalk.

## Layout

```
app/
  config.py      settings from env (DIP_* prefix); defaults = local docker
  db.py          connection pool; every connection is READ ONLY
  common.py      validation + the disclosure strings shipped with responses
  main.py        app assembly, CORS, lifespan
  routers/
    health.py    /health           liveness + DB reachability
    meta.py      /meta/*           coverage, categories, states
    rankings.py  /rankings         county leaderboards
    trends.py    /trends           yearly series (nation | state | county)
    events.py    /events           search + keyset pagination, /events/{id}
    counties.py  /counties/{fips}  profile: storms and FEMA, never summed
    compare.py   /compare          two counties or two categories
tests/           integration tests against the live local DB
```

## Endpoints

| endpoint | reads | notes |
| :-- | :-- | :-- |
| `GET /health` | `county_year_summary` | touches the DB — a healthcheck that doesn't is a lie |
| `GET /meta/coverage` | facts + quarantine | what the county layer does **not** cover, computed live |
| `GET /meta/categories`, `/meta/states` | dimensions | for populating filter UIs |
| `GET /rankings` | `county_year_summary` | 8 metrics; per-capita variants exclude null population |
| `GET /trends` | rollup **or** facts | `scope=nation` reads facts directly — see api_design §3 |
| `GET /events` | facts + bridge | keyset pagination on `event_id`, not OFFSET |
| `GET /events/{id}` | facts + bridge | returns **all** counties with allocation weights |
| `GET /counties/{fips}` | rollup + FEMA | storms and FEMA money reported separately |
| `GET /compare` | rollup | flags when per-capita sides aren't comparable |

## Design decisions

- **Analytics read the rollup, not the facts.** `county_year_summary` already applies the
  bridge join, allocation weighting and marine exclusion, so an endpoint reading it cannot
  violate those rules by forgetting them. Only `/events` and `scope=nation` touch facts, and
  both say so in their module docstring.
- **Connections are `read_only`.** A stray write fails loudly rather than mutating the
  serving database.
- **`metric` is a whitelist dict, never interpolated.** It selects an ORDER BY expression, so
  it influences SQL *structure* and can never be a bound parameter. Unknown key → 422.
- **Disclosures ship with the data.** Every response that can mislead carries a `disclosures`
  object. Trusting a frontend developer to have read the docs is how a caveat gets lost.
- **Per-capita rankings exclude null population** rather than sorting it as zero — otherwise
  Guam and the U.S. Virgin Islands rank as the safest places in America. The count of
  excluded counties is returned so the omission is visible.
