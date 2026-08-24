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
| county rankings, trends, per-capita | `county_year_metrics` (view) | the fact tables |
| national / state totals | `storm_event` directly | `SUM` of county rows — see §3 |
| individual event detail, `/events` | `storm_event` + `storm_event_county` | — |
| FEMA declarations (eligibility) | `femacountydesignation` | — |
| FEMA dollars (money) | `femapacountyobligation` + `femapastateobligation` | — |

`county_year_metrics` is a view over `county_year_summary` that adds `damagepercapita`,
`eventsper100k`, `deathsper100k`, and `percapitaisexact`. It is pure arithmetic on one
row — no join, no measurable cost — so endpoints can read it as freely as the base table.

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
