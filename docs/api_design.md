# API Design — Disaster Intelligence Platform

> **Scope.** This document is the contract between the database and the API layer
> (ROADMAP Phase 3 / EPIC 4). It exists because **the database encodes several rules that a
> naive query will silently violate** — producing answers that look plausible, pass every
> type check, and are wrong. Read §1 before writing a single endpoint.
>
> Schema itself lives in `DisasterIntelligence_Stage2_dbDesign_revised.md`; the reasoning
> behind each data decision lives in `Data_integration_challenges.md`.

---

## 1. The five rules every query must respect

These are not style preferences. Each one is a **silently wrong answer** if forgotten — no
error, no exception, just a number that is quietly incorrect.

### Rule 1 — Read `storm_event_county`, never `storm_event.fips`

`storm_event.fips` is populated **only** for `CZ_TYPE='C'` events. NOAA codes ~41% of events
against **forecast zones**, not counties, and those carry `FIPS NULL`.

```sql
-- WRONG: silently drops ~596,000 zone-attributed events
SELECT fips, sum(propertydamageusd) FROM storm_event GROUP BY fips;

-- RIGHT: the bridge is the only county-grain access path
SELECT b.fips, sum(e.propertydamageusd * b.allocation)
FROM storm_event_county b JOIN storm_event e ON e.eventid = b.eventid
GROUP BY b.fips;
```

Whole disaster categories live almost entirely in zones — Winter, Drought, Heat, High Wind.
A county drought ranking built on `.fips` returns **nearly nothing** and looks like a data
gap rather than a bug.

### Rule 2 — Always weight by `allocation`

A zone spans N counties. The bridge fans the event out to all N with `allocation = 1/N`.

```sql
sum(e.propertydamageusd * b.allocation)   -- RIGHT
sum(e.propertydamageusd)                  -- WRONG: multiplies damage by N
```

Forgetting the weight inflates national damage by roughly the average zone fan-out.
`SUM(measure)` over the bridge is **never** correct.

### Rule 3 — Exclude marine events with `NOT ismarine`

51,373 events happen over open water — the Gulf of Mexico, the Great Lakes, Atlantic
coastal waters. They are real, complete records that **cannot have a county**.

⚠️ `sourcecztype = 'M'` is **not** a sufficient test. It catches only 7,513 of them. The
other 43,860 are filed as `CZ_TYPE='Z'` under marine pseudo-states (`GULF OF MEXICO`,
`LAKE ERIE`) and look exactly like ordinary land zones. Use the generated column:

```sql
WHERE NOT e.ismarine        -- correct, covers both shapes
WHERE e.sourcecztype <> 'M' -- WRONG, misses the larger group
```

Marine events **still count toward national totals**. They are out of *scope* for county
analysis, not defective.

### Rule 4 — Measures are fractional; round only at presentation

After `× allocation`, damage and casualties are no longer integers. A zone event with 3
deaths across 5 counties contributes **0.6 deaths** to each.

Fractional deaths read oddly but are the honest consequence of equal allocation, and they
are what makes the national total reconcile exactly. `county_year_summary` stores
**unconstrained `NUMERIC`** so conservation is exact to the cent. **Round in the API
response, never in a query or a column type.**

### Rule 5 — Per-capita is not always defined. `NULL`, never `0`

Dividing by a missing population and getting `0`, or worse `Infinity`, is the most likely
way this platform ships a wrong headline number. See §4 — there are **three structurally
different reasons** population can be absent, and they need different UI copy.

> **All five are already applied inside `county_year_summary`.** That is the point of the
> rollup: apply them once, in one place, rather than trusting every future endpoint to
> remember. **Endpoints should read the summary table, not the facts.**

---

## 2. What to read for what

| Question | Read | Never read |
| :-- | :-- | :-- |
| county rankings/trends **aggregated across years** | `county_year_summary` — then compute the ratio from the summed numerator ÷ population | the fact tables; the view's per-row ratios |
| a **single** (county, year, category) row's per-capita | `county_year_metrics` (view) | the fact tables |
| national / state totals | `storm_event` directly | `SUM` of county rows — see §3 |
| individual event detail, `/events` | `storm_event` + `storm_event_county` | — |
| FEMA declarations (eligibility) | `femacountydesignation` | — |
| FEMA dollars (money) | `femapacountyobligation` + `femapastateobligation` | — |

`county_year_metrics` is a view over `county_year_summary` that adds `damagepercapita`,
`eventsper100k`, `deathsper100k`, and `percapitaisexact`. It is pure arithmetic on one
row — no join, no measurable cost.

⚠️ **But its ratios are per `(fips, year, category)` row, so they must not be aggregated.**
`AVG(damagepercapita)` over ten years is the *average of ten ratios*, which is not the
ten-year damage per capita — it silently weights a quiet year the same as a catastrophic one.
Any endpoint that spans multiple years must sum the **numerator** from
`county_year_summary` and divide by population itself:

```sql
-- RIGHT: one ratio, computed once from the totals
sum(propertydamageusd) / max(population)
-- WRONG: the mean of many ratios
avg(damagepercapita)
```

Use the view for single-row reads; use the base table plus your own division for anything
aggregated. `/rankings` and `/trends` do the latter.

---

## 3. ⚠️ County totals are NOT national totals

The rollup covers the **attributed** subset. Summing every county gives a number that is
**smaller** than the true national total, because two groups are excluded by design:

| | events |
| :-- | --: |
| all loaded events | 1,801,528 |
| — marine (no county by nature) | 51,373 |
| — unattributed (zone retired/redrawn, quarantined not guessed) | 89,181 |
| **in the rollup** | **1,660,974** |

**Never present a sum of county rows as a national figure.** For national or state-level
totals, aggregate `storm_event` directly. If an endpoint offers both, the difference must be
explainable — and it is: it is exactly these two groups.

---

## 4. Per-capita: three different kinds of "undefined"

`population IS NULL` means the ratio is undefined, but **why** it is undefined differs, and
the UI copy should differ with it:

| cause | who | meaning | suggested UI |
| :-- | :-- | :-- | :-- |
| **(a) never surveyed** | the 13 island-area county-equivalents (AS, GU, MP, VI) | **permanently** undefined — Census runs the Island Areas Censuses decennially and produces no annual estimates | "Per-capita unavailable for U.S. island areas" |
| **(b) outside county lifespan** | Broomfield CO (created 2001), Hoonah-Angoon AK (2008), the 8 historical Connecticut counties (replaced by planning regions in 2022) | **structurally** undefined — the county did not exist, or no longer exists, in that year. Events still resolve there through the crosswalk | "County not defined in this year" |
| **(c) series not yet published** | every county, for years after the last Census vintage (currently 2026) | **temporarily** undefined — handled by carry-forward, so it never reaches NULL | show the value, flagged (below) |

### The carry-forward flag

The Census series ends in **2025**; NOAA runs to **2026**. Rather than drop a whole year of
events from every per-capita view — 2,977 counties' worth — the rollup **carries the last
published population forward** and labels it:

```sql
populationbasis = 'vintage'          -- a real published Census figure
populationbasis = 'carried-forward'  -- last available year reused (an ASSUMPTION)
populationbasis IS NULL              -- no population exists; ratio is NULL
```

The view exposes `percapitaisexact` (`populationbasis = 'vintage'`) so a caller can filter
in one predicate instead of re-deriving the rule.

⚠️ **A carried-forward figure must be visibly marked in the UI** — an asterisk, a tooltip,
a footnote. It is a modelled denominator, and it is the only one in the serving layer. The
boundary year is *derived*, not hardcoded: loading a 2026 Census vintage flips those rows
back to `'vintage'` with no code change.

---

## 5. ⚠️ FEMA money: five things that will mislead

### 5.1 Never sum FEMA dollars with NOAA damage

They measure different quantities:

| | NOAA `PropertyDamageUSD` | FEMA obligations |
| :-- | :-- | :-- |
| measures | total economic loss to **everyone** | the **federal share** of **eligible** costs |
| excludes | — | **insured losses** (FEMA is payer of last resort), most private loss |
| coverage | all events | only **declared** disasters |

The **gap between them** is the interesting quantity — *which counties absorb large physical
damage without corresponding federal assistance*. Adding them is meaningless.

### 5.2 More than half of PA dollars have no county

| scope | dollars | share |
| :-- | --: | --: |
| county-attributable | $133,429,025,260 | 47.1% |
| **state-scoped (no county)** | **$150,138,477,394** | **52.9%** |

A "federal dollars per county" ranking is built on **under half** the money. Say so on the
page, not in a footnote.

### 5.3 Obligations are "as of", never final

They accrue for years — Katrina's row was still refreshing in 2026. Every dollar figure
must be rendered with `femadisastercost.sourcerefresh`: *"obligated as of 2026-08-13"*.
Never label it "total cost".

### 5.4 Money can be negative

Deobligation is real — FEMA reverses funds after audit. Disaster 3428 (COVID-19) nets
**−$23,499,530.30**. Render negatives as **recoveries**; never clamp to zero, never hide the
row. Clamping breaks reconciliation against FEMA's own published totals.

### 5.5 Designation ≠ dollars

`femacountydesignation` says a county was declared **eligible**. `femapacountyobligation`
says money was **obligated**. A county can be designated and receive nothing. 3,162
disasters designate more than one county; only 1,626 have county-level project detail at
all. Two different endpoints, two different questions.

---

## 6. Endpoint notes

### `GET /rankings`
Reads `county_year_metrics` only. Requires an explicit `metric` — and per-capita metrics
must return `null`, not `0`, for the counties in §4. Ranking by per-capita **must** exclude
`NULL` rather than sort them as zero, or the island areas silently rank last.

### `GET /trends`
`county_year_summary` is already `(fips, year, category)` — a trend is a filtered scan of
one index. When scoping to *nation*, read `storm_event` (see §3), not a sum of counties.

### `GET /events`
The only endpoint that reads facts directly. Paginate on `eventid` (the PK) rather than
`OFFSET`; there are 1.8M rows and deep offsets get slow. When returning a county for an
event, remember it may have **several** — join the bridge and return the list with weights.

### `GET /counties/{fips}`
`fips` is `CHAR(5)`. **Validate zero-padding on input** — `"6001"` must be rejected or
padded, never passed through. Resolve historical codes through `countyfipscrosswalk` before
lookup, or a valid old code 404s.

### `GET /compare`
Both sides must use the same `populationbasis` policy, or a 2026-vs-2020 comparison silently
compares a carried-forward denominator against a real one.

---

## 7. Operational notes

- **The rollup is rebuilt, not incrementally updated.** `rollup_01_county_year.sql` uses
  `DELETE` + rebuild inside one transaction, so readers keep seeing the old rows until it
  commits. It deliberately does **not** `TRUNCATE`, which would take an `ACCESS EXCLUSIVE`
  lock and block the API.
- **The serving database does not need `raw` or `etl`.** Those schemas are ~2.4 GB of the
  4.1 GB total and exist for rebuilds and auditing. A production replica can carry `public`
  alone (~1.7 GB), which materially changes instance sizing.
- **Every endpoint's numbers should be reproducible by a `verify/` test.** If an endpoint
  can produce a figure no test asserts, that figure is unverified.

---

## 8. As-built (Phase 3, EPIC 4)

Implemented in `backend/` — FastAPI + psycopg3, 19 integration tests passing against the
local database. See `backend/README.md` to run it.

### 8.1 Decisions taken during implementation

| decision | rationale |
| :-- | :-- |
| **Directory is `backend/`, not `api/`** | ROADMAP's repo tree said `api/`, but `backend/` already existed in the repo. Creating a parallel `api/` would leave two homes for the same code. ROADMAP updated to match reality. |
| **Analytics endpoints read `county_year_summary`, not `county_year_metrics`** | The view's ratios are per `(fips, year, category)` row. Rankings aggregate *across* years, so they must recompute the ratio from summed numerator ÷ population — using the view's precomputed ratio would average ratios, which is wrong. The view remains correct for single-row reads. |
| **`metric` is a whitelist dict** | It selects an `ORDER BY` expression, so it changes SQL *structure* and can never be a bound parameter. A dict lookup makes an unknown value a 422 instead of an injection surface. |
| **Connections are `read_only = True`** | The API never writes. Declaring it means a stray write fails loudly rather than mutating the serving database. |
| **Disclosures are returned in the payload** | §3–§5 caveats travel with the numbers rather than living only in this document, which a frontend developer may never open. |
| **`exact_population_only` query flag added** | Lets a caller demand published denominators only, instead of re-deriving the `populationbasis` rule client-side. |

### 8.2 Endpoints added beyond the ROADMAP list

ROADMAP EPIC 4 specified `/events`, `/rankings`, `/trends`, `/compare`, `/counties/{fips}`,
`/health`. Three more proved necessary:

- **`GET /meta/coverage`** — computes §3's exclusions live, so the frontend renders the
  caveat from data instead of hardcoding a footnote that silently goes stale.
- **`GET /meta/categories`**, **`GET /meta/states`** — filter vocabularies. Without them the
  frontend hardcodes 15 category strings and drifts from `event_type`.

### 8.3 A default that was wrong

The first `config.py` defaulted `db_password` to `postgres`; `docker-compose.yml` uses
`devpass`. Every test failed with a 30-second pool timeout — 8.5 minutes for one run. Fixed,
and `connect_timeout`/`pool_timeout` are now 5s so "the database is down" fails fast and
legibly rather than looking like a hang.

---

## 9. Frontend contract (Phase 4)

Built in `frontend/`. The API's `disclosures` object is a **two-sided contract** — the API
ships the caveat, and the UI is obliged to render it. `DisclosurePanel` does that on every
analytic view; `src/api/types.ts` types the object explicitly rather than as a loose record,
so dropping a field is a compile error rather than a silent omission.

### 9.1 Endpoint added for the frontend

**`GET /meta/counties?state=XX`** — the state→county cascade the Event Explorer needs
(EPIC 5 AC). Excludes `ishistorical` counties by default: a filter dropdown offering
"Shannon County SD" next to its own successor "Oglala Lakota County" is confusing, and the
retired code is still reachable directly through `/counties/{fips}`, which resolves it via
the crosswalk.

### 9.2 How the UI honours §4 (per-capita) and §5 (FEMA)

| rule | UI behaviour |
| :-- | :-- |
| per-capita `null` ≠ 0 | renders the word **Unavailable**, italic and greyed |
| carried-forward denominator | **`est`** badge with a tooltip naming the 2025 vintage |
| per-capita ranking excludes counties | the excluded count is shown in the disclosure header |
| compare sides not comparable | amber warning; the per-capita row is not presented as a like-for-like |
| allocation < 1.0 | a **%** chip on the row; the event modal lists every county and notes the shares sum to 100% |
| NOAA ≠ FEMA | separate cards on the county page, the reason between them, **no combined total computed anywhere** |
| county sums ≠ national | the Trends scope selector is explicit and the API's scope note renders under the chart |

### 9.3 Full-stack integration test

`scripts/integration_test.py` exercises **every endpoint the frontend calls, through the
Vite proxy** — the real browser path, `:5173/api/* → :8000 → Postgres` — and asserts the
response shapes match `src/api/types.ts`. It catches contract drift between API and UI that
neither the backend's own tests nor `tsc` can see. 22 checks.

```bash
backend/.venv/bin/python scripts/integration_test.py   # needs all three services up
```

---

## 10. FEMA rankings (`/rankings/fema`)

A **separate path** from `/rankings`, not extra values in its metric whitelist. The two
sources do not cross-reference and cover different periods (NOAA 1996+, FEMA declarations
1959+, PA dollars 1998+), so interleaving them in one endpoint would let a caller compare
ranks that measure different things. The UI mirrors this with a source toggle.

### Three metrics, deliberately

`fema_declarations` · `fema_pa_obligated` · `fema_avg_pa_per_declaration`

Because a declaration is binary and count alone is misleading: Los Angeles County is #1 by
count (88) and #5 by dollars; New York County is #1,104 by count (23) and #1 by dollars
($15.88B). Measured, not assumed.

⚠️ **The average's denominator is `disasters_with_dollars`, not `declarations`.** PA project
detail starts in 1998 while declarations start in 1959, so dividing by the declaration count
would understate every county with a long history.

### Disclosures this endpoint ships

- `source_boundary` — FEMA and NOAA ranks are not comparable; no event↔disaster link exists.
- `count_vs_magnitude` — read the three metrics together, not one alone.
- `pa_coverage` — dollars exist for 1,626 of 4,602 declared disasters; a `$0` county may
  simply predate the detail. Separately, 52.9% of PA money is state-scoped with no county.

### Not built, deliberately

**No NOAA↔FEMA taxonomy bridge.** `/meta/incident-types` returns FEMA's own 27 types
unmapped. The taxonomies are lossy in both directions — FEMA `Biological` (COVID, 6,465
designations) has no NOAA equivalent, and NOAA Hail/Thunderstorm are almost never declared
alone — so a bridge would invite comparisons the data cannot support.

**No damage-vs-aid ratio.** Measured and deferred: 15.1% of NOAA damage ($59.0B of $390.7B)
occurs in county-years with no declaration at all, and with no event↔disaster link there is
no way to know which events a declaration covered even inside a declared year. The data
supports an *index*, not a "% of damage covered". See `data_sources_by_view.md`.
