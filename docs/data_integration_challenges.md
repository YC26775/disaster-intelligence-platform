# Data Integration Challenges

> **Scope.** The record of what was wrong with the source data, how it was found, and what
> was done about it. Every figure here is measured against the loaded database, not
> estimated.
>
> This is the *investigation log*. The schema those investigations produced is in
> [`database_design.md`](database_design.md); the rules a query must respect to avoid
> re-introducing these defects are in [`api_design.md`](api_design.md).
>
> **Sections 1–8** are the defects, in the order they were discovered. **Section 9** is the
> integration plan they informed. **Section 10** is the numbered corrections log (#1–#33)
> referenced from `database_design.md`.

## 1. The FIPS county key illusion
You cannot just pad the state and county codes with zeros, merge them, and use that as a primary key. FIPS codes are not permanent. Counties get renamed, merged, split, or recoded over time (e.g., Oglala Lakota County, SD changed its FIPS code in 2015). Because NOAA, FEMA, and the Census took snapshots of the US map at different times, they disagree on what a county is. An inner join on raw FIPS codes will silently delete entire counties from your database.

## 2. The NOAA ↔ FEMA missing link
There is no ID that connects a specific NOAA weather event to a FEMA disaster declaration. Furthermore, they measure different things: NOAA records a physical weather event (a storm hitting a town), while FEMA records a political/administrative act (a governor requesting federal money for a region). You cannot do a row-to-row join between storm_events and fema_declarations.

## 3. FEMA's grain is sub-county, not county — RESOLVED

FEMA's raw file does **not** have one row per disaster per county. It has one row per
**designated area**, and an area is frequently *inside* a county: townships, plantations,
and unorganised survey tracts like `T11 R15 WELS`.

```
Disaster 4522, Aroostook County ME  ->  111 separate designated-area rows
```

971 rows across 130 `(disaster, county)` pairs fan in this way. The consequence was that
`COUNT(*)` over designations was **not** a count of counties designated, and any per-county
rollup that forgot to `DISTINCT` would silently overstate — worst case by 111×.

**Resolution** (design-doc corrections #8 and #9, `migrations/002_facts_fema.sql`):
`femacountydesignation` is regrained to **one row per disaster × county**, with
`PRIMARY KEY (disasternumber, fips)` and the surrogate `DesignationID` dropped. The loader
collapses sub-county rows to their county and ORs the program flags.

This is why the natural key was made the PK rather than a surrogate: it turns the grain from
a sentence in a document into a constraint the database enforces. **`COUNT(*)` now *is*
counties-designated, by construction — the miscount is not merely avoided, it is
unrepresentable.**

**On the related worry that `FemaDisaster`'s PK "will break when a disaster crosses several
counties":** it does not, and it should not change. One row per disaster is the correct grain
for disaster-level attributes; the many-counties relationship lives in the child table. That
separation *is* the fix. Verified on live data:

| | |
| :-- | --: |
| disasters (`femadisaster`) | 5,214 |
| disasters spanning >1 county | 3,162 |
| max counties in one disaster | 254 (statewide TX) |
| duplicate `(disaster, county)` pairs | **0** |

⚠️ **One caveat replaces the old one.** 591 of 5,214 disasters have **only** statewide or
tribal area rows and no county rows, so they are invisible to any join through
`femacountydesignation`. That is correct — they have no county — but a "disasters per county"
view must disclose it rather than let a reader assume full coverage.
`verify/fema.sql` reports all of the above.

## 4. "One disaster" is not a grain NOAA supports — MEASURED, NOT BUILT

A natural feature request: *"show the total damage for Hurricane Katrina"* rather than
damage per county. `storm_episode` looks like the obvious key — aggregate its events and
you have a storm.

**It is not.** This section records why, because the failure is quantified and the negative
result is more useful than the feature would have been.

### 4.1 NOAA has no storm name. Anywhere.

Every column the Storm Events bulk file provides:

```
begin_*, end_*, episode_id, event_id, state, state_fips, year, month_name,
event_type, cz_type, cz_fips, cz_name, wfo, cz_timezone,
injuries_*, deaths_*, damage_property, damage_crops, source,
magnitude, magnitude_type, flood_cause, category, tor_*,
begin/end_range/azimuth/location, begin/end_lat/lon,
episode_narrative, event_narrative, data_source
```

No `storm_name`, no cyclone identifier, nothing structured. `wfo` is the **forecast
office**, which is what *splits* a storm rather than what joins it. The name appears only
inside free-text narrative, if at all.

### 4.2 An episode is one forecast office's view, not one storm

Hurricane Katrina is **at least five episodes**, because it crossed several WFO areas:

| episode | damage | deaths | narrative opens |
| --: | --: | --: | :-- |
| 1198567 | **$31.30B** | 0 | *Storm surge damage in southeast Louisiana…* |
| 1198565 | $16.93B | 816 | *Hurricane Katrina was one of the strongest…* |
| 1198568 | $11.26B | 0 | *Storm surge damage across coastal Mississippi…* |
| 1198566 | $7.35B | 166 | *Hurricane Katrina was one of the strongest…* |
| 1198432 | $5.88B | 15 | *Hurricane Katrina will likely go down as…* |
| | **$72.72B** | | |

Presenting episode 1198565 as "Katrina" would understate the storm **more than fourfold**.

### 4.3 ⚠️ Narrative keyword matching fails, and fails *wrongly*

The only remaining option is scanning `episode_narrative` for the storm name. Measured
against the five episodes above:

| | |
| :-- | --: |
| Katrina total | **$72.72B** |
| a `ILIKE '%katrina%'` scan finds | $30.16B |
| it **misses** | **$42.56B** |
| **miss rate** | **58.5%** |

It misses the **single largest episode** ($31.30B), whose narrative describes the New
Orleans levee failures without ever naming the hurricane.

**Worse than incomplete — actively wrong.** Episode 1198568 (Mississippi storm surge,
$11.26B) contains no "Katrina" but *does* say:

> *"…approached or exceeded the surge associated with **Hurricane Camille**…"*

A naive keyword scan therefore files Katrina's Mississippi surge under a **1969 hurricane**.
That is the same class of failure as the Oklahoma FIPS collision and the FEMA `Statewide`
capital-county trap: the query succeeds, the output looks plausible, and the attribution is
silently wrong.

And for a quarter of the data there is nothing to match on at all:

| | |
| :-- | --: |
| episodes with damage | 120,231 |
| of those, **no narrative at all** | **31,797 (26.4%)** |

A smaller gap compounds it: **2 damage-bearing events ($0.10B) carry no `episode_id` at
all**, so they belong to no episode and could not be grouped even if names existed.
Negligible in dollars, but it confirms `episode_id` is not guaranteed.

**Conclusion: narrative-based disaster grouping is not viable.** Not "needs tuning" —
structurally unreliable, in a direction that fabricates cross-storm attributions.

### 4.4 FEMA *does* have the name NOAA lacks — with the same fan-out

`femadisaster.declarationtitle` is structured and consistently populated:

```
1602  DR  Hurricane  HURRICANE KATRINA  2005-08-28
1603  DR  Hurricane  HURRICANE KATRINA  2005-08-29
3212  EM  Hurricane  HURRICANE KATRINA  2005-08-27
```

⚠️ But a named storm is still **many disaster numbers** — Katrina is **52** (4 `DR`, 48
`EM`), declared 2005-08-27 → 2005-09-30, touching counties in **47 states** as evacuee-host
emergencies. FEMA fans out by state and declaration type exactly as NOAA fans out by
forecast office.

The difference is that FEMA's fan-out can be collapsed on a **reliable key**
(`declarationtitle` + `incidenttype` + a date window) rather than on free text.

**So a named-disaster view is buildable — on the FEMA side only, and it shows federal
spending, not damage.** There is still no event↔disaster link (see §2), and after the
measurement above there is no honest way to manufacture one.

### 4.5 What was built instead

Nothing at episode grain. The drill-down that *is* supportable — *"this event was one of 50
in an episode totalling $24.96B"* — states only what NOAA actually records, and is noted as
backlog rather than shipped.

---

## 5. Two NOAA rows that look like a duplicate, and almost never are

A related scare worth recording, since the UI surfaced it before the explanation existed.

Monmouth County NJ shows **two Coastal Flood events on 2012-10-28, each $5.00B**. They are
not duplicates:

```
416946   zone NJZ014  EASTERN MONMOUTH   ends 29-OCT 22:00   $5.00B
416948   zone NJZ013  WESTERN MONMOUTH   ends 29-OCT 23:00   $5.00B
```

**A county can contain several NWS forecast zones, and NOAA records one row per zone.**
Monmouth is split east/west, so Hurricane Sandy (episode 68471) produced one assessment for
each half. The differing end times show a human entered two assessments, not a system
writing one row twice.

Nor is the figure a state total repeated — the 50 NJ records in that episode carry *varied*
per-zone estimates ($7.50B Eastern Ocean, $2.50B Western Ocean, $7.00M Salem) summing to
**$25.0B**, consistent with Sandy's widely-cited ~$30B New Jersey damage.

> **This is also why the zone bridge gives each event `allocation = 1.0` here.** Both zones
> map to exactly one county, so Monmouth correctly receives $10B — NOAA's intent. Splitting
> multi-zone counties 50/50 would have **halved** it.

### 5.1 How much genuine duplication exists: 0.04%

Grouping on (state, zone, type, begin time, damage) flags 38,650 groups — but that key is
too loose:

| | groups |
| :-- | --: |
| flagged by the loose key | 38,650 |
| differ by **location** | 29,948 |
| differ by **magnitude** | 12,363 |
| differ by **narrative** | 28,251 |
| **identical on every field checked** | **2,271** |

The flagged rows are dominated by **Thunderstorm Wind (16,514)** and **Hail (11,117)** —
point observations, where several reports in one county at the same recorded minute at
different coordinates are legitimately distinct.

The true residual:

```
2,271 groups · 2,419 redundant rows · $164.28M
                   = 0.04% of the $390.7B total
```

and most carry no damage at all (of 11,117 redundant Hail rows, 281 have a nonzero figure).

**Disposition: left in place.** Deduplicating would require guessing which of two
indistinguishable NOAA records is authoritative, to recover 0.04% of a figure that is itself
an estimate. The UI change was the right fix instead: `/events/{id}` now returns
`source_zone_name`, so "Eastern Monmouth" vs "Western Monmouth" is visible rather than
inferred.

## 6. NOAA zone-to-county crosswalk
A Zone FIPS code and a County FIPS code are completely different systems. If a Blizzard happens in "Zone 015" and you try to map that directly to your Census county data, you will accidentally assign that blizzard to whatever random county happens to have the FIPS code 015. It will corrupt your data.

### 6.1 Corrupt FIPS where `cz_type = 'C'`
**Lesson Learned**: cz_type in NOAA's raw data is not fully trustworthy  
**Preferred Design**
 - Tier 1 — deterministic resolution: build the 5-digit code, resolve through the crosswalk, validate against County. Anything that resolves, loads. (This handles the ~99% that are fine.)
 - Tier 2 — safe fallback for the misses: attempt an exact, normalized name match against County for the same state, and only accept it when it's unambiguous — exactly one county in that state matches the cleaned name. One match → load it, and tag the row so you know it came from a fallback, not a clean code. Zero matches, or two-plus matches, or a multi-name zone string → quarantine with a reason code.

```sql
-- Every county-coded NOAA FIPS that resolves to NOTHING:
-- not a current/historical county, and not a crosswalk source.
-- should return 0.
SELECT
    LPAD(se.state_fips::text,2,'0') || LPAD(se.cz_fips::text,3,'0') AS raw_fips,
    MIN(se.state) AS state, MIN(se.cz_name) AS cz_name, COUNT(*) AS n_events
FROM storm_events se
WHERE se.cz_type = 'C'
  AND LPAD(se.state_fips::text,2,'0') || LPAD(se.cz_fips::text,3,'0') NOT IN (SELECT fips FROM county)
  AND LPAD(se.state_fips::text,2,'0') || LPAD(se.cz_fips::text,3,'0') NOT IN (SELECT rawfips FROM countyfipscrosswalk)
GROUP BY 1
ORDER BY n_events DESC;
```

#### Puerto Rico (99xxx): a NOAA-specific coding quirk, not real FIPS
**Explain**:  
  > for PR (and other non-CONUS areas), NOAA's Storm Events data does not populate cz_fips with the real county/municipio FIPS. It uses an internal NWS zone/forecast-area numbering under a 99 (or other pseudo) state prefix, even on rows where cz_type = 'C'. So 99011 is NOAA's internal code for the Carolina area, not a Census FIPS you can join on. 

**Solve**:  
  > 1. Quaratine the corrupt data and safely check by human later or  
  > 2. NOAA-specific PR crosswalk by name (use cz_name and state to look up the correct FIPS) but need to make sure the cz_name is clean cause some of them are actually NOAA forecast zones.

#### Alaska (02xxx): confirmed zone data mislabelled as county
**Explain**:  
  > cz_type = 'C' in NOAA database but those fips does not exist in the canonical county fips database, those are NOAA-specific forecast zones nubmers intead of real fips.  

**Solve**:  
  > 1. Quaratine the corrupt data and safely check by human later(preferred) or  
  > 2. NOAA Zone-to-County Crosswalk

#### Oklahoma (40xxx) — and Georgia, Illinois, Virginia: the actual bug
**Explain**:  
  > They are real, current, ordinary counties that absolutely exist in County table. However, Real US county FIPS county-portions are almost always odd but they're all even.

**Scope correction (measured over all 31 years, not just 1996):** this is **not** Oklahoma-specific,
and quarantining is **not** the right disposition.

| state | silently mis-resolved | distinct counties affected |
| :-- | --: | --: |
| Georgia | 58 | 47 |
| Oklahoma | 28 | 14 |
| Illinois | 1 | 1 |
| Virginia | 1 | 1 |

Georgia is worse than Oklahoma. Separately, Alaska contributes 85 rows whose codes resolve to
*nothing* and which the same mechanism recovers.

**Solve** — implemented in `db/load/noaa_01_facts.sql` as Tier 3 + Tier 4:
  > 1. After crosswalk resolution, require `cz_name` to AGREE with `county.countyname`
  >    (via `etl.county_name_keys()`, which handles "DE KALB"/"DeKalb", "Doña Ana",
  >    and the "Richmond city" vs "Charles City County" ambiguity).
  > 2. On disagreement, look the name up **within the same state** and accept it only when
  >    exactly one county matches; tag the row `fipssource='name'` so name-derived geography
  >    is never mistaken for code-derived.
  > 3. Zero or 2+ matches still quarantine as `NAME_CODE_MISMATCH` — never force-matched.
  >
  > Result: 257 events recovered, 0 silent mis-resolutions remaining nationwide, 39 quarantined
  > (all genuine zone names like "YUKON FLATS NEARBY UPLANDS" that match no county).

### 6.2 The crosswalk, as implemented

**Status: built.** `zone_county_crosswalk` + `storm_event_county` bridge, loaded by
`db/load/noaa_02_zone_bridge.sql` from the NWS Zone-County Correlation file
(https://www.weather.gov/gis/ZoneCounty, `bp<DDmmmYY>.dbx`, pipe-delimited, CRLF).

#### Data sources
https://www.weather.gov/gis/ZoneCounty


#### Why a BRIDGE table, not a fan-out of storm_event

The original plan here said: *"If a blizzard hit Zone A, and Zone A covers Counties 1, 2 and
3, your database will create three rows."* Implemented literally that breaks two things:

1. `storm_event.EventID` is the PRIMARY KEY — three rows cannot share it.
2. **Damage would triple.** Copying a $3M blizzard to 3 counties makes the national total
   $9M; `SUM` over counties would stop equalling `SUM` over events.

So multiplicity lives in a relationship table instead:

```
storm_event_county (eventid, fips, allocation, allocationmethod)  PK (eventid, fips)
```

`storm_event` stays one row per event with its measures stored **once**; the bridge carries
the weights. County-grain queries read `SUM(damage * allocation)`; national totals read
`storm_event` directly and can never double-count. Acceptance tests 15–17 enforce this.

#### Allocation weighting: EQUAL (1/N) — a deliberate MVP simplification

Every zone event is split evenly across the N counties its zone overlaps.

**This is known to be wrong for damage and casualties**, which concentrate where people
live: a blizzard over a zone containing one city and four rural counties did not do 20% of
its damage in each. Equal weighting was chosen because it needs no extra data and is easy to
reason about, not because it is accurate.

Mitigating factor: **89% of zones (3,640 of 4,080) overlap exactly one county**, so for the
large majority `allocation = 1.0` and no modelling judgement is involved at all. The
weighting only bites on the remaining 11%.

**Future improvement** — swap the weight without touching any consumer, because
`allocation` is a stored column and `allocationmethod` records the provenance:

| method | basis | better for |
| :-- | :-- | :-- |
| `equal` (current) | 1/N | nothing in particular; a neutral default |
| `area` | county area ∩ zone area | physical extent — snowfall, drought |
| `population` | county population share of zone | damage and casualties |

#### The vintage problem, and how far it is actually solved

The NWS file is a **current snapshot**. NWS redraws zone boundaries and reuses zone numbers,
so mapping a 1996 event through a 2026 file assumes the zone meant the same thing then.

**Verified:** https://www.weather.gov/gis/ZoneCounty publishes only **two** files —
`bp18mr25.dbx` (2025-03-18) and `bp16ap26.dbx` (2026-04-16). There is **no archive**, and
both are recent, so even loading both would only date-correct 2025+ events. A true
per-event-date lookup would need effective-dating on `zone_county_crosswalk`
(PK gains `validfrom`, plus `validto`, and the bridge picks the vintage covering the event
date). That change is small but deliberately not made: with no historical files to load it
would be machinery with nothing to put in it. If a historical archive is ever located
(third-party NWS shapefile archives may carry one — unverified), this is the upgrade path,
and `crosswalkvintage` is already recorded so the difference could be measured.

Two things were measured rather than assumed:

**1. Coverage does NOT decay with age.** The intuition that old events would resolve worse
is wrong:

| year | resolvable | | year | resolvable |
| :-- | --: | :-- | :-- | --: |
| 1996 | 87.3% | | 2017 | **74.6%** (worst) |
| 2009 | 79.5% | | 2026 | 94.9% |

1996 resolves *better* than 2017, so the residual is not drift accumulating over time.

**2. Drift is partially DETECTABLE.** The file carries the zone `NAME`, and NOAA's `CZ_NAME`
travels with the event. If a zone number was redrawn or reassigned, the names diverge:

| | share of resolvable zone events |
| :-- | --: |
| names match exactly | 91.8% |
| names match on prefix (NOAA abbreviates) | 3.6% |
| **names DISAGREE → quarantined, not attributed** | **4.6%** |

So ~95% carry positive corroborating evidence that the current mapping still applies, and
the ~5% that do not are held back as `ZONE_NAME_MISMATCH` rather than silently
mis-attributed. Same principle as the county code↔name check: a successful join is
necessary but not sufficient.

**What remains genuinely unfixable:** a zone whose boundary shifted while *keeping its name*
passes the check and is attributed with the wrong county set. Nothing in the available data
can detect that. It is disclosed, not hidden: every bridge row carries
`allocationmethod='equal'` and every crosswalk row carries `crosswalkvintage`, so any
zone-derived figure can state which snapshot produced it — and a future historical zone file
can be loaded and the difference measured.

#### 6.2.1 Notation, not disagreement: the over-quarantine defect — FIXED

The corroboration gate above is correct in principle but was comparing **raw text**, and the
two agencies write the same zone name differently:

```
CO034  NOAA:  S & SE GRAND / W CENTRAL & SW BOULDER / GILPIN / ...
        NWS:  South and Southeast Grand/West Central and Southwest Boulder/Gilpin/...
```

Identical zone. Pure notation. The gate saw a disagreement and quarantined **2,849 events**
on that one zone alone. A separate defect had the same flavour: NWS sometimes **renumbers**
a zone while keeping its name, so the zone key vanished from the file and the events
quarantined as `ZONE_UNMAPPED` even though the zone still exists under a new number.

**Fix:** `etl.zone_name_key()` (migration `006_zone_resolution.sql`) expands the directional
abbreviations before comparing, and the gate became **three tiers**, each recorded in
`storm_event_county.zoneresolution`:

| tier | rule | evidence | events |
| :-- | :-- | :-- | --: |
| `direct` | zone number found, raw names agree (exact or 8-char prefix) | strongest — unchanged original rule | 577,844 |
| `normalized` | zone number found, names agree after abbreviation expansion | same strength, just not defeated by notation | 3,552 |
| `renumbered` | zone number **absent**, name maps to exactly **one** zone in that state | weaker — name is the only evidence, so labelled apart | 15,118 |

**Result: 18,670 events recovered.** Land-only county coverage went **93.83% → 94.90%**.

`zoneresolution` exists so this is opt-out: an analysis that wants only direct evidence can
filter `zoneresolution <> 'renumbered'` without losing the ability to see what it excluded.

#### Rules that were measured and DELIBERATELY REJECTED

This is the important half. Two looser rules would have recovered far more and were **not**
adopted:

| rejected rule | extra events | why not |
| :-- | --: | :-- |
| substring containment | **+8,871** | `Boulder` is contained in `Boulder and Jefferson`. Every zone **split** would pass while the county set genuinely changed — precisely the silent mis-attribution the gate exists to prevent. |
| prefix-8 on *expanded* names | +17 | Expansion makes many names begin `NORTHEAST…`/`SOUTH…`, so an 8-char prefix starts colliding. Strictly worse than the raw-text prefix rule already in use, for no real gain. |

The normaliser changes **how the same name is spelled**, never **how much difference counts
as a match**. That distinction is the whole safety argument.

#### The uniqueness guard on `renumbered`

Tier C requires the name to match **exactly one** zone (`= 1`, not `>= 1`). Two names in the
current NWS file are shared by two zones — ID `Caribou Range` (063 and 075) and PA `Bucks`
(105 and 106), both genuine NWS splits — and both are **excluded rather than guessed at**.

Critically, those collisions are a property of the **source**, not of normalisation: both
pairs are already byte-identical before `etl.zone_name_key()` touches them. Verified across
all ~4,000 zones in the file, normalisation collapses **zero** additional pairs. Verify tests
26 and 27 assert both facts, so a future edit to the normaliser that started merging distinct
zones would fail the build rather than quietly mis-attribute events.

#### 6.2.2 Complete accounting: scope vs. failure

The event itself always loads into `storm_event` with `FIPS NULL`; only the county
attribution fails. That makes these **attribution** failures, not load failures, so they are
recorded in `etl.unattributed` rather than `etl.reject_rows` — see 6.2.4 for why those are
two tables — and are excluded from verify test 1's load reconciliation.

| reason | `attribute` | meaning |
| :-- | :-- | :-- |
| `ZONE_UNMAPPED` | `county` | zone key absent from the current NWS file **and** the name did not uniquely identify a successor zone |
| `ZONE_NAME_MISMATCH` | `county` | zone present but NOAA's name disagrees **even after normalisation** — possible redraw/reuse |

**The defect this fixed.** Marine rows used to be written nowhere at all — correctly absent
from the bridge, and correctly absent from quarantine. The reasoning was sound ("no failure
to report") but the consequence was not: an auditor reconciling `storm_event` against
`storm_event_county` found **51,373 events unaccounted for and no record saying why**.
By inspection they were indistinguishable from rows that had silently gone missing.
*Absence of a row is not evidence of a decision.*

#### The first fix was wrong: `MARINE_NO_COUNTY` — RETIRED

The first attempt wrote a `MARINE_NO_COUNTY` row into `etl.reject_rows`. It closed the books,
and it was the wrong instrument. The rule it violated:

> `etl.reject_rows` exists to preserve what would otherwise be **lost** — the payload of a
> row that never loaded, or the verdict of a process that cannot be re-derived from the
> surviving data.

Marine-ness is neither. Those events loaded **completely**, and "is it marine" is a one-line
predicate over two columns already on the row. So the 51,373 quarantine rows carried **zero
information not already in the database**, and cost:

| | |
| :-- | --: |
| duplicated JSONB payload | **78 MB** |
| growth, for ever | **~3,000 rows / ~4.6 MB per year** |
| share of `reject_rows` after the change | **largest single reason code** |

That last row is the real damage. It made "correct by nature" the biggest entry in a table
whose name means *something went wrong*, so any honest reading of the failure rate
overstated it roughly **3×**, and every consumer had to learn an exception.

**The distinction to hold on to:**

> **Scope** is a property of the fact → **a column on the fact.**
> **Failure** is a verdict about a process → **a row in the quarantine.**

Conflating them makes the quarantine grow without bound with rows that were never in
question. This matters more as data accumulates, not less: marine events arrive at roughly
3,000/year and every one of them is fine.

#### The right fix: `storm_event.ismarine`

Migration `007_event_scope.sql` adds a **`GENERATED ALWAYS ... STORED`** column:

```sql
ismarine BOOLEAN GENERATED ALWAYS AS (
    sourcecztype = 'M' OR (sourcecztype = 'Z' AND sourcezone IS NULL)
) STORED
```

Generated, not loader-filled: the value is a function of the row, so the database computes it
rather than trusting every future writer to remember. It cannot drift and cannot be forgotten
by a new loader.

**Why a column rather than leaving the predicate to callers** — the second clause is genuinely
non-obvious, and getting it wrong silently puts the Gulf of Mexico in a county ranking:

- `CZ_TYPE='M'` — explicitly marine (7,513)
- `CZ_TYPE='Z'` under a marine pseudo-state — `GULF OF MEXICO`, `ATLANTIC NORTH`,
  `LAKE MICHIGAN`, … (43,860). These look like ordinary forecast zones and are **the larger
  group by nearly 6:1.**

`sourcezone` is built from the state lookup, so it is NULL precisely when the "state" is a
marine pseudo-code. **Verified: zero `CZ_TYPE='Z'` rows with a NULL `sourcezone` belong to a
real state** — verify test 24 guards it, because if a real state ever failed to build a zone
key its events would silently vanish from county analysis as "open water".

County-grain analysis filters `WHERE NOT ismarine`. Marine events keep counting toward
national damage and casualty totals, which is correct — they are real events, just not
county-attributable.

#### The two clauses need different standards of proof

`ismarine` is an OR of a **declaration** and an **inference**, and conflating them produced a
false alarm the first time the guard ran:

| clause | kind | how it is verified |
| :-- | :-- | :-- |
| `sourcecztype = 'M'` | NOAA **declares** the event marine | taken at face value by design |
| `sourcecztype='Z' AND sourcezone IS NULL` | **we infer** marine from a failed state lookup | verify test 24 — a bug *in our code* would surface here |

Test 24 guards the inference only. Applying a "does the state name resolve?" check to the
declaration is testing the wrong thing — and it flagged exactly one row:

```
event 5269674 · 2001 Waterspout · CZ_TYPE=M · state FLORIDA, cz_fips 113 -> 12113 Santa Rosa
```

**7,512 of 7,513 `'M'` rows use a marine pseudo-state; this one does not.** It is a NOAA
filing error, not ours, and it is inert — no damage, no injuries, no deaths — so no total
moves whether it is counted or not. It keeps `FIPS NULL` because migration `003` forbids a
non-`'C'` row from carrying a county, and that rule is worth more than one row. Verify test
**24b** prints it every run, without failing, so a future NOAA file that adds more gets
noticed instead of averaging into the noise.

#### The books still close — on three terms

```
attributed 1,660,974 + quarantined 89,181 + out-of-scope 51,373 = loaded 1,801,528
                                                                  unaccounted = 0
```

Each term reads from exactly one place: `storm_event_county` for the first,
`etl.unattributed WHERE attribute = 'county'` for the second, and
`storm_event WHERE ismarine` for the third. The third is **counted by predicate, not
stored** — the audit property is identical and nothing accumulates.

The second term filters on **`attribute`, not on a list of reason codes**. This matters:
`etl.unattributed` also holds 50 `UNPARSEABLE_DAMAGE` rows, and **48 of those events are
successfully attributed to counties** — their damage string failed to parse, not their
geography. Counting the table wholesale would double-count those 48 and the identity would
break. One column makes the right subset unambiguous and immune to a new reason code being
added later.

Verify test 21 asserts the identity; test 22 asserts no event is *both* attributed and
unattributed (which is what stops a stale row from making 21 balance by cancelling its own
double-count); test 23 asserts `MARINE_NO_COUNTY` never comes back to **either** table.
Tests 1b and 1c assert the defining property of each table directly — nothing in
`reject_rows` is present in `storm_event`, and everything in `unattributed` is.

#### 6.2.3 Two quarantine tables, because there are two grains

One table, `etl.reject_rows`, originally held everything any loader could not fully process.
That turned out to be two categorically different things, and the single name was accurate
for one of them and actively misleading for the other.

| | the source row is… | the curated row is… | table |
| :-- | :-- | :-- | :-- |
| **load failure** | not loaded | **absent** | `etl.reject_rows` |
| **attribution failure** | loaded | **present**, one attribute `NULL` | `etl.unattributed` |

The test is one question: **is the row in the curated fact table?**

```
etl.reject_rows    NOAA     UNMAPPED_FIPS           2,418    0 of 2,418 in storm_event
                   NOAA     NAME_CODE_MISMATCH         39    0 of    39 in storm_event
                   FEMA     UNMAPPED_FIPS              83    designation row dropped
                   FEMA_PA  PA_UNMAPPED_FIPS           23    in neither obligation table
                   FEMA_PA  PA_NAME_CODE_MISMATCH     612    in neither obligation table
                   FEMA_PA  COST_ORPHAN_DISASTER       28    not in femadisastercost
                                                   ──────
                                                    3,203

etl.unattributed   NOAA     ZONE_UNMAPPED          64,424    loaded, fips NULL
                   NOAA     ZONE_NAME_MISMATCH     24,757    loaded, fips NULL
                   NOAA     UNPARSEABLE_DAMAGE         50    loaded, damage NULL
                                                   ──────
                                                   89,231
```

**Why the old name was wrong, not just imprecise.** A reader who finds 89,181 NOAA rows in a
table called `reject_rows` concludes 89,181 events are missing from `storm_event`. They are
not. Every one is loaded, and collectively they carry **$174.87 billion** of property
damage, 45 distinct event types and a 1996–2026 date range. They count in every aggregate
that does not need geography — events per year, damage by decade, hail frequency trends.
Only `fips` is `NULL`. Describing them as rejected overstates the failure rate by **36×**
(3,203 real load failures read as 92,434) and invites exactly the wrong remedy.

**The bug it already caused.** Verify test 1 asserts `raw = loaded + rejected`. When the
`ZONE_*` codes were added to the shared table that test began **failing**, because it was
subtracting rows that had in fact loaded. The fix at the time was a hand-maintained
allowlist of load-failure reason codes inside the test. That worked, but it put the grain
distinction in the **test** rather than in the **schema**, so:

- every future query had to rediscover it, and four verify tests plus the `/meta` endpoint
  each ended up carrying their own copy of the reason-code list;
- the list was a silent-failure mode by construction — any reason code added later was
  omitted from it by default, which is precisely how the `ZONE_*` codes broke the test in
  the first place.

After the split, test 1's correct set is simply *all of* `etl.reject_rows`, which is what a
reader assumes it is. The allowlist is gone and cannot drift.

**The `attribute` column.** `etl.unattributed` carries one column `reject_rows` has no use
for: *which* attribute is unresolved (`'county'` or `'damage'`). Consumers filter on that
instead of enumerating reason codes — five independent copies of the same list collapsed to
one column, and a new zone-resolution failure mode is counted correctly the day it is added.
This is not cosmetic: `UNPARSEABLE_DAMAGE` lives in the same table but **48 of its 50 events
are successfully attributed to counties**, so a consumer counting "events with no county" by
reading the table wholesale would double-count them and break the 6.2.2 identity.

**Marine events are in neither table.** Open water is in no county, so that is not a failure
at either grain — it is **scope**, carried by `storm_event.ismarine` (correction #29a).
Verify test 23 now asserts `MARINE_NO_COUNTY` is absent from *both* tables.

> **The rule.** A reconciliation is only meaningful at a stated grain, and "nothing is lost"
> has to say lost *from what*. Rows missing from the source load and attributes missing from
> a loaded row are different claims about different things; one table serving both forces the
> reason code to carry the distinction, and every consumer to know it. Put the grain in the
> schema and the queries get simpler, not just clearer.
>
> The row-level form: **a failed attribute is not a failed record.** Null the attribute,
> record why, keep the record.

Both tables are rebuilt by every loader run (7.3), so both always describe the current
rules. Verify tests 1b and 1c assert each table's defining property directly rather than
trusting it: nothing in `reject_rows` is present in `storm_event`, and everything in
`unattributed` is.

#### 6.2.4 What is left, and why it is not fixable here

| bucket | events | recoverable? |
| :-- | --: | :-- |
| `ZONE_UNMAPPED` | 64,424 | **No.** Zone retired with no successor in the file. |
| `ZONE_NAME_MISMATCH` | 24,757 | **No** — not safely. Genuine redraws: `MT043` was "Potomac / Seeley Lake Region", the file now calls it "Blackfoot Region". Different place, same number. |

Sample of what correctly stays quarantined:

```
MT043  NOAA: POTOMAC / SEELEY LAKE REGION       NWS: Blackfoot Region
NV003  NOAA: S WASHOE/STOREY/E CARSON CITY/...  NWS: Greater Reno-Carson City-Minden Area
```

These are the vintage problem in its irreducible form. The residual is bounded by **NWS
publishing only a current snapshot with no archive** — not by anything in this loader. If a
historical zone file is ever located, `crosswalkvintage` and the effective-dating upgrade
path described above are how it gets used.

## 7. Puerto Rico: two separate defects with one root cause

PR was broken in both directions — no population data, and its storm events quarantined —
because **PR is published separately from the 50 states by both agencies**, and each loader
read only the mainland product.

### 7.1 CountyDemographic had ZERO Puerto Rico rows

`co-est*` county files cover the 50 states + DC only. All 78 municipios had no population in
any year, so per-capita was undefined for all of PR. Census publishes municipios as distinct
products:

| years | file | source tag | rows |
| :-- | :-- | :-- | --: |
| 1996–1998 | `pr-99-1.txt` (interpolated) | `PR-99-1-INT` | 234 |
| 1999 | `pr-99-1.txt` (published) | `PR-99-1` | 78 |
| 2000–2009 | `prm-est00int-agesex-5yr.csv` | `PEP-V2010` | 780 |
| 2010–2019 | `PRM-EST2020.csv` | `PEP-V2020` | 780 |
| 2020–2025 | `cc-est2025-agesex-72.csv` | `PEP-V2025` | 468 |

Vintage ownership matches the mainland exactly, so no county-year is written twice.
Verified against published totals: 2000 = 3,810,605 · 2010 = 3,721,525 · 1999 = 3,889,507.

#### The 1996–1998 gap and why those rows are tagged `-INT`

**Census publishes no annual PR municipio series for the 1990s.** Verified:
`popest/tables/1990-2000/municipios/totals/` contains exactly one file, and the intercensal
county files under `1990-2000/intercensal/st-co/` stop at FIPS 56 — there is no 72.
`pr-99-1.txt` carries only two population columns: the **April 1 1990 census** and the
**July 1 1999 estimate**.

So 1999 is published and needs no modelling. 1996–1998 do not exist and are **geometrically
interpolated** per municipio:

```
pop(t) = pop1990 × (pop1999 / pop1990) ^ ((t − 1990.25) / 9.25)
```

Geometric rather than linear because populations compound and it cannot go negative;
`1990.25` / `9.25` are the true date offsets (census is April 1, estimate is July 1).

**These 234 rows are the only modelled values in the entire database.** Everything else is a
published government figure. The `-INT` suffix is the contract — a consumer that must not
mix measured and modelled data filters with:

```sql
WHERE source NOT LIKE '%-INT'
```

`verify/census.sql` test 15 asserts `PR-99-1-INT` is the *only* interpolated source and that
it spans exactly 1996–1998. Accuracy: the interpolated 1996 PR total is ~0.4% below the
Census state-level 1996 estimate.

**Better options if accuracy matters later:** control the interpolation to a published
state-level annual PR total (interpolate municipio *shares*, apply the known total), which
removes the aggregate error and leaves only the distribution assumption.

#### A real discontinuity to disclose

1999 → 2000 drops 3,889,507 → 3,810,605 (**−2.0%**). This is the same postcensal-vs-
intercensal seam as the mainland's 1999→2000 (+2.9%), in the opposite direction: the 1999
postcensal estimate over-projected PR and the 2000 census corrected it down. Not a load bug;
disclose it on any trend crossing that boundary.

### 7.2 NOAA codes Puerto Rico as STATE_FIPS 99, not 72

5,194 county-coded PR events quarantined as `UNMAPPED_FIPS`. The cause was not the county
code at all — it was the **state**: every lookup keyed on the state FIPS missed, because the
dimension knows PR as 72.

Fixed with `noaa_state_crosswalk`, an exceptions-only table in the same spirit as
`countyfipscrosswalk`:

| NOAA | canonical | |
| :-- | :-- | :-- |
| 99 | 72 | Puerto Rico |
| 96 | 78 | U.S. Virgin Islands |
| 97 | 60 | American Samoa |
| 98 | 66 | Guam |

Marine pseudo-states (81–95: `GULF OF MEXICO`, `LAKE ERIE`, …) are deliberately **absent** —
they are water, not states, and inventing a mapping would push marine events into a state's
county rollups.

**Critical subtlety: the county code is NOT remapped.** `raw5` keeps NOAA's original `99011`,
which resolves to nothing — and that is correct. NOAA's `cz_fips` for PR is an internal
pseudo-zone number, so rebuilding it as `72011` would yield a real municipio that is simply
the *wrong* one — precisely the Oklahoma silent-mis-resolution failure. The canonical state
is used **only** for the evidence-based name lookup: 77 of 99 distinct PR `cz_name` values
match exactly one municipio. The other 22 are multi-name forecast zones
(`FAJARDO RIO GRANDE`) and correctly stay quarantined.

VI/AS/GU are mapped too but still quarantine, because `county` has no rows for them (the
Gazetteer excludes territories). That is now the *honest* reason — a county-dimension gap,
not a state mismatch — and it points at the real fix.

### 7.3 The quarantine tables must be rebuilt, not appended

Fixing 4.2 exposed a latent bug: the loaders only ever `INSERT ... ON CONFLICT DO NOTHING`
into `etl.reject_rows`. An event that used to fail and now succeeds kept its stale reject row
for ever, so the quarantine would have permanently over-reported by 5,194. Both fact loaders
now `DELETE FROM etl.reject_rows WHERE sourcesystem = ...` before rebuilding it — the reject
table is derived like everything else downstream of `raw`, and must reflect the current
loader rather than the union of every loader that ever ran.

The same applies to `etl.unattributed` (6.2.3), which the NOAA loader clears alongside it.
An append-only quarantine is a **log of every bug that ever existed**; a rebuilt one is a
**statement of current health**, and only the second can shrink when a rule improves. The
difference is not academic — it is what let 5,194 Puerto Rico rows leave the table the moment
the state crosswalk landed, instead of needing a manual purge nobody would have remembered.


---

## 8. Island areas and Freely Associated States

### 8.1 The decision: US territories IN, sovereign nations OUT

FEMA carries 349 designation rows for geography the `county` dimension did not have. They
are not one problem but two, and they get opposite answers:

| | status | Census geography | decision |
| :-- | :-- | :-- | :-- |
| **AS, GU, MP, VI** | U.S. territories | exists (decennial) | **LOAD** — 13 county-equivalents seeded |
| **MH, FM, PW** | sovereign nations under Compacts of Free Association | none, ever | **OUT OF SCOPE** — quarantined by design |

Marshall Islands, Micronesia and Palau are independent countries. They appear in FEMA
because the Compacts make them eligible for U.S. disaster assistance, but they are not U.S.
geography: no Census county, no FIPS in the Census hierarchy, no population series — and
none will ever exist. Quarantining them is the correct permanent answer, not a gap.

**Result: 266 of the 349 quarantined designations recovered** (AS 75, GU 22, MP 85, VI 84,
across 98 disasters back to 1970). Remaining quarantine is 83 rows: MH 50, FM 27, and 6 CNMI
aggregate rows (below).

#### Where the 13 codes came from

No single machine-readable Census file lists island-area county-equivalents alongside the
mainland, so they are hand-seeded like the historical counties and the FIPS crosswalk. They
are corroborated by **two independent federal sources that agree exactly**: OpenFEMA
`DisasterDeclarationsSummaries` and the NWS Zone-County Correlation file.

#### `69010` is deliberately NOT loaded

FEMA also uses `69010` "Northern Mariana Islands (County-equivalent)". It is a
**territory-wide aggregate**, not a county: it appears alongside all four real CNMI
municipalities (`69085`, `69100`, `69110`, `69120`) in **every one** of its 6 disasters.
Loading it as a county would double-count the territory, so it stays quarantined.

### 8.2 Population: decennial only, so per-capita is undefined

**Verified against the Census 2020 Island Areas data-products page:** the Island Areas
Censuses run **decennially only** (2000/2010/2020), and *"Other surveys, such as the American
Community Survey (ACS), are not conducted in the Island Areas."* There is no PEP annual
series and no `co-est`-style file.

So `countydemographic` has **zero rows for all 13** — a deliberate scope decision:

* **Works normally:** event counts, declaration counts, damage totals, program flags,
  time series, cross-territory comparison.
* **Undefined:** anything per-capita.

This is the right trade. Excluding the territories entirely would have lost 266 real FEMA
designations covering 98 disasters; including them costs only one derived metric, and that
metric can be *surfaced as unavailable* rather than silently returning a wrong or empty
answer. The UI should show "per-capita not available for this area" rather than blank.

**Future improvement:** load the three decennial counts (2000/2010/2020) as published
figures. That would give exact per-capita in those three years with no modelling at all. It
is deliberately not done yet — unlike PR, where two endpoints justified interpolation,
stretching three points across 30 years would be a far weaker claim.

### 8.3 Federal dollars — IMPLEMENTED

`DisasterDeclarationsSummaries` has **no dollar amounts**. That is not an omission — it is
the *declaration registry*: which disasters were declared, where, when, and which assistance
**programs** were switched on. It records the administrative act, not the spending.

Money lives in two further OpenFEMA files, both now loaded.

#### 8.3.1 Why this is not a duplicate of NOAA damage

| | NOAA `PropertyDamageUSD` | FEMA obligations |
| :-- | :-- | :-- |
| measures | total economic loss to **everyone** | the **federal share** of **eligible** costs |
| includes | insured + uninsured, private + public | public infrastructure, debris, emergency work (PA); capped household grants (IA) |
| excludes | — | **insured losses** (FEMA is payer of last resort) and most private loss |
| coverage | all 1.8M events | only **declared** disasters |
| timing | estimated at event time | **accrues for years** afterwards |

A $10B hurricane whose losses were mostly insured produces modest federal obligations. That
gap is not an error — it is the difference between **what was lost** and **what the federal
government paid for**. Quantifying it (*which counties absorb large physical damage without
corresponding federal assistance*) is a question neither source can answer alone.

⚠️ **Never sum the two, and never present one as validating the other.**

#### 8.3.2 Two files, two grains, neither a subset of the other

| file | rows | grain | disasters covered |
| :-- | --: | :-- | --: |
| `FemaWebDisasterSummaries` | 4,003 | one per disaster, all programs | 3,000 with a PA total |
| `PublicAssistanceFundedProjectsDetails` | 847,001 | one per **project**, carries county | 1,626 |

The summaries reach back before the project system was digitised; the project file is the
only source of **county grain**. Both are loaded.

**The county file needs no allocation model.** Unlike the NOAA zone bridge — where a zone
spans N counties and a weight must be invented — FEMA states the county on the project row.
These are *reported* dollars, not modelled ones, so there is no bridge and no allocation
column to disclose.

#### 8.3.3 ⚠️ The $142 billion trap

**112,689 project rows carry `county = 'Statewide'` *and* a real, resolvable county code.**
The code is not where the damage was — it is the **applicant's** address, and for a state
agency that is the **capital**:

| state | code | resolves to | capital |
| :-- | :-- | :-- | :-- |
| WV | 54039 | Kanawha County | Charleston |
| LA | 22033 | East Baton Rouge Parish | Baton Rouge |
| FL | 12073 | Leon County | Tallahassee |
| NY | 36001 | Albany County | Albany |
| TX | 48453 | Travis County | Austin |
| PR | 72127 | San Juan Municipio | San Juan |

Trusting the code would have attributed **$142,071,185,309 — about half of all PA money ever
obligated — to roughly twenty capital counties.** Kanawha County WV would have appeared to
receive billions in aid it never saw, and **nothing would have errored**: the codes resolve,
the counties are real, every join succeeds.

This is the Oklahoma silent-mis-resolution failure again, three orders of magnitude larger,
and it is caught by the same rule used throughout this codebase:

> **A code that resolves is necessary but not sufficient — the name has to corroborate it.**

Here the name says `Statewide`, so the scope is the state whatever the code claims. Those
dollars go to `femapastateobligation`, never to a county. Verify test **FC-4** recomputes the
bucket straight from raw, independently of the loader, and asserts an exact match.

#### 8.3.4 Name corroboration: 4,379 false alarms, 612 real conflicts

Of 4,991 apparent code↔name disagreements outside `Statewide`, **4,379 are pure formatting** —
FEMA inverts the county name:

```
FEMA "Baltimore, City of"                 Census "Baltimore city"
FEMA "San Francisco, City and County of"  Census "San Francisco County"
```

Splitting at the comma before comparing fixes all of them. The remaining **612 are genuine
FEMA errors** — `Frederick County` carrying Cambria County's code, `Fulton County` carrying
Denton County's — and are quarantined as `PA_NAME_CODE_MISMATCH` rather than attributed.

#### 8.3.5 State FIPS: the abbreviation beats the number

`stateNumberCode` is not trustworthy — 828 Northern Marianas rows carry **`1001`**, which is
not a FIPS at all, and 55 rows carry `0`. `stateAbbreviation` is populated and correct on
every one of them, so the loader resolves the state through `state.statecode` and falls back
to the numeric code. One lookup fixes both defects with no hand-maintained exception list.

`countyCode` also arrives **without leading zeros** (`'9'`, `'89'`, `'145'`; California is
`'6'`). `LPAD` happens in the transform, never in the landing table — padding at load time
would quietly edit the source. Same trap as the NOAA `state_fips` bug.

#### 8.3.6 ⚠️ Three disclosures that will mislead if omitted

**1. More than half of PA money is not county-attributable.**

| scope | dollars | share |
| :-- | --: | --: |
| county | $133,429,025,260 | 47.1% |
| **state (Statewide + no county code)** | **$150,138,477,394** | **52.9%** |

A "federal dollars per county" ranking is built on **under half** the money. It must say so.

**2. Obligations are "as of", never final.** They accrue for years — Katrina's row was still
being refreshed in 2026. `femadisastercost.sourcerefresh` is a **disclosure column**, not
metadata: every figure means *obligated as of that date*.

**3. Deobligation makes negatives real.** FEMA reverses money after audit or closeout.
Disaster 3428 (COVID-19) nets **−$23,499,530.30** at PA level; 3,725 project rows carry a
negative `totalObligated`, −$515M in all, the largest single reversal −$372,687,108.

A first version of `femadisastercost` asserted `>= 0` and failed instantly on disaster 3428.
The constraint was wrong, not the data. **A UI must render negatives as recoveries, not
suppress them as errors and not clamp them to zero** — clamping would break reconciliation
against FEMA's own published totals.

#### 8.3.7 The two files disagree — quantified, and it is not staleness

Both carry the same `lastRefresh`, so this is not a vintage gap. Over the 1,782 disasters in
both:

| | |
| :-- | --: |
| agree exactly | 1,050 |
| summary higher than projects | **721** |
| projects higher than summary | 11 |
| total shortfall | **$752,672,211** |

The project file simply does not break out every obligation. **County figures are a slight
undercount of the disaster-level total, by construction.** Use disaster-level totals for
"how much did this disaster cost", and county figures only for *relative* geographic
distribution.

#### 8.3.8 Accounting

Every project row and every dollar is placed or quarantined:

```
847,001 rows  = 714,551 county + 131,815 state + 635 quarantined      unaccounted = 0
$283,685,953,602 = $133,429,025,260 + $150,138,477,394 + $118,450,948  difference = $0
```

| reason code | rows | meaning |
| :-- | --: | :-- |
| `PA_NAME_CODE_MISMATCH` | 612 | FEMA names one county, codes another |
| `COST_ORPHAN_DISASTER` | 28 | summary row for a disaster absent from the declarations file — **file-vintage mismatch; download all three FEMA files together** |
| `PA_UNMAPPED_FIPS` | 23 | state+county built a code that is not a county |

---

## 9. The integration plan these findings produced
To solve this, you need to abandon the idea of a direct join and instead use a dimensional modeling approach. You will build a central "spine" for your geography and time, and attach NOAA and FEMA data to that spine independently.

### 9.1 Build a canonical county dimension (the crosswalk)
Instead of relying on raw FIPS codes, you must create a dim_county table. This acts as a "crosswalk" or dictionary. You will download the Census Bureau's County Relationship Files (which track FIPS changes over time). This table will map every historical, alternate, or deprecated FIPS code to one single, stable canonical_county_id.  

#### rename/merge → crosswalk; split/regroup → historical County row

#### State — data sources
The ANSI State File(State and State Equivalents):  
https://www.census.gov/library/reference/code-lists/ansi.html  
  
The Region/Division File:  
https://www.census.gov/programs-surveys/popest/geographies/reference-files.html

#### County — data sources
National Counties Gazetteer File:  
https://www.census.gov/geographies/reference-files/time-series/geo/gazetteer-files.2025.html#list-tab-264479560  
#### Manually add split/regroup legacy codes to County as historical (resolve to themselves) as below
```sql
 fips  |                 countyname                  | statecode | centroidlat | centroidlon | ishistorical 
-------+---------------------------------------------+-----------+-------------+-------------+--------------
 09001 | Fairfield County                            | CT        |             |             | t
 09003 | Hartford County                             | CT        |             |             | t
 09005 | Litchfield County                           | CT        |             |             | t
 09007 | Middlesex County                            | CT        |             |             | t
 09009 | New Haven County                            | CT        |             |             | t
 09011 | New London County                           | CT        |             |             | t
 09013 | Tolland County                              | CT        |             |             | t
 09015 | Windham County                              | CT        |             |             | t
 02261 | Valdez-Cordova Census Area                  | AK        |             |             | t
 02232 | Skagway-Hoonah-Angoon Census Area           | AK        |             |             | t
 02280 | Wrangell-Petersburg Census Area             | AK        |             |             | t
 02201 | Prince of Wales-Outer Ketchikan Census Area | AK        |             |             | t
(12 rows)

```
#### CountyFipsCrosswalk — data sources
They are only a few after 1996 so hard-coded data is acceptable.
```sql
 rawfips | canonicalfips | changetype | censuseffective | noaaeffective |                      note                       
---------+---------------+------------+-----------------+---------------+-------------------------------------------------
 51560   | 51005         | merge      | 2001-07-01      |               | Clifton Forge City merged into Alleghany County
 46113   | 46102         | rename     | 2015-05-01      | 2015-10-01    | Shannon County renamed to Oglala Lakota County
 12025   | 12086         | rename     | 1997-07-22      |               | Dade County renamed to Miami-Dade County
 51515   | 51019         | merge      | 2013-07-01      |               | Bedford City merged into Bedford County
 02270   | 02158         | rename     | 2015-07-01      |               | Wade Hampton Census Area renamed to Kusilvak
(5 rows)
```
#### CountyDemographic — data sources
https://www2.census.gov/programs-surveys/popest/datasets/

#### some census data like 2000-2010 contains old code and need to resolve through crosswalk before inserting
```sql
INSERT INTO CountyDemographic (FIPS, VintageYear, Source, Population)
SELECT
    COALESCE(x.canonicalfips, raw.fips) AS fips,   -- resolve; default to identity
    raw.year,
    'PEP-V2010' AS source,
    raw.pop::INT
FROM (
    SELECT
        LPAD(c.state::text, 2, '0') || LPAD(c.county::text, 3, '0') AS fips,
        v.year,
        v.pop
    FROM staging_co_est2010_alldata c
    CROSS JOIN LATERAL (VALUES
        (2000, c.popestimate2000), (2001, c.popestimate2001),
        (2002, c.popestimate2002), (2003, c.popestimate2003),
        (2004, c.popestimate2004), (2005, c.popestimate2005),
        (2006, c.popestimate2006), (2007, c.popestimate2007),
        (2008, c.popestimate2008), (2009, c.popestimate2009),
        (2010, c.popestimate2010)
    ) AS v(year, pop)
    WHERE c.sumlev = 50
) raw
LEFT JOIN countyfipscrosswalk x ON x.rawfips = raw.fips;
```
#### edge case:
2000-2010 data: in **countyfipscrosswalk**, 51515 merged to 51019 on 2013-07-01 but the raw data has data for both fips. Hence, after resolving throgh the crosswalk, 51019 will have two PK which was rejected by the relation.  

lesson learned: in **countyfipscrosswalk**, for those having **changetype** as merge can have duplicate PK after inserting.  

The fix: sum the collapsed rows. 
```sql
INSERT INTO CountyDemographic (FIPS, VintageYear, Source, Population)
SELECT
    COALESCE(x.canonicalfips, raw.fips) AS fips,
    raw.year,
    'PEP-V2010' AS source,
    SUM(raw.pop)::INT AS population           -- sum parts that resolve to the same county
FROM (
    SELECT
        LPAD(c.state::text, 2, '0') || LPAD(c.county::text, 3, '0') AS fips,
        v.year,
        v.pop
    FROM staging_co_est2010_alldata c
    CROSS JOIN LATERAL (VALUES
        (2000, c.popestimate2000), (2001, c.popestimate2001),
        (2002, c.popestimate2002), (2003, c.popestimate2003),
        (2004, c.popestimate2004), (2005, c.popestimate2005),
        (2006, c.popestimate2006), (2007, c.popestimate2007),
        (2008, c.popestimate2008), (2009, c.popestimate2009)
    ) AS v(year, pop)
    WHERE c.sumlev = 50
) raw
LEFT JOIN countyfipscrosswalk x ON x.rawfips = raw.fips
GROUP BY COALESCE(x.canonicalfips, raw.fips), raw.year;   -- collapse merges by summing
```
#### old data format
For the old data like 1990-1999, the data format is txt file.
Use the following parser:  
```sql
DROP TABLE IF EXISTS staging_co9910_raw;
CREATE TABLE staging_co9910_raw (line TEXT);
\copy staging_co9910_raw(line) FROM PROGRAM 'tr -d "\r" < /CO-99-10.txt' WITH (FORMAT csv, DELIMITER E'\x02', QUOTE E'\x01', ESCAPE E'\x01');
```
Then insert the raw data into **CountyDemographic**:
```sql
INSERT INTO CountyDemographic (FIPS, VintageYear, Source, Population)
SELECT
    COALESCE(x.canonicalfips, p.raw_fips) AS fips,
    p.year,
    'CO-99-10' AS source,
    SUM(p.total_pop)::int AS population           -- collapse merges by summing
FROM (
    SELECT
        arr[1]::int AS year,
        arr[2]      AS raw_fips,
        arr[3]::int+arr[4]::int+arr[5]::int+arr[6]::int
       +arr[7]::int+arr[8]::int+arr[9]::int+arr[10]::int AS total_pop
    FROM (
        SELECT regexp_split_to_array(btrim(line, E' \r\t'), '\s+') AS arr
        FROM staging_co9910_raw
        WHERE line ~ '^\s*199[6-9]\s'             -- 1996–1999 only
    ) s
) p
LEFT JOIN countyfipscrosswalk x ON x.rawfips = p.raw_fips
GROUP BY COALESCE(x.canonicalfips, p.raw_fips), p.year;
```

### 9.2 Clean and route the fact tables
Process your storm_events and fema_declarations tables independently.Read the raw cz_fips / fips_county_code from both.Look up the code in your dim_county crosswalk to assign the stable canonical_county_id.~~Crucial for NOAA: Filter out cz_type = 'Z' (Forecast Zones) and only keep cz_type = 'C' (Counties) so you are comparing apples to apples. If you leave Zones in, your county rankings will be severely skewed.~~

### 9.3 Harmonise the disaster taxonomy
FEMA and NOAA use different names for the same events. You need to create a dim_disaster_type table that maps FEMA's incident_type (e.g., "Hurricane") and NOAA's event_type (e.g., "Hurricane (Typhoon)") to a shared category like "Tropical Cyclone".

### 9.4 Join only at the aggregate level
Since row-to-row joins are impossible, you join the datasets at the grain of County + Time Window + Event Category. You will write a query that asks: "In canonical county X, during Month Y, for Disaster Type Z, how many NOAA events occurred, how much damage was recorded, and was there an active FEMA declaration?" This correlation replaces the direct join.


---

---

## 10. Corrections log

The numbered corrections referenced throughout `database_design.md`. Kept here rather than
in the schema document because each one is a **data finding** — the schema change is only
its consequence.

### 10.1 Round one — reasoned from the source documentation

Found by reading the published data dictionaries before any rows were loaded.

| # | Issue | Severity | Correction |
| :-- | :-- | :-- | :-- |
| 1 | FIPS built by zero-pad + validated against a single-vintage `County` table; historical/renamed codes (CT planning regions, Shannon→Oglala Lakota `46113`→`46102`, Miami-Dade `12025`→`12086`, VA independent cities) would be silently quarantined as "FIPS failures." | **Critical** | Added `CountyFipsCrosswalk`. ETL resolves every raw code to a canonical FIPS **before** validation, so historical events resolve instead of being dropped. `County` is the canonical union dimension, not a one-vintage snapshot. |
| 2 | `DAMAGE_PROPERTY`/`DAMAGE_CROPS` empty string `""` disposition unspecified; columns `NOT NULL`. Parsing `""`→`0` conflates "not recorded" with "zero damage" and corrupts `AVG`/per-capita. | **Critical** | `PropertyDamageUSD`/`CropDamageUSD` are **nullable**; ETL maps `""`→`NULL`, keeping `NULL` distinct from `0`. |
| 3 | **[SUPERSEDED by #20 / #28]** Zone events (`CZ_TYPE='Z'`) mapped to a single county FIPS, but a zone spans many counties and `EventID` is the sole PK (no fan-out possible) → one county absorbs 100% of a multi-county event's damage. | **Critical** | `StormEvent.FIPS` is **nullable**; populated only when `CZ_TYPE='C'`. Zone events retained with `NULL` FIPS + `SourceCZType`, excluded from county-level aggregates, with the coverage bias disclosed. |
| 4 | FEMA statewide designations (county code `000`) mapped to a "pseudo-county," polluting the `County` dimension and breaking the demographics join. | **Major** | `FemaCountyDesignation.FIPS` is **nullable** + an `IsStatewide` flag; natural key uses `DesignatedArea` (always populated). |
| 5 | NOAA scoped to 1996+, but ACS 5-year vintages only exist ~2009+, leaving per-capita undefined for 1996–2008. | **Major** | Documented per-capita coverage limit; `CountyDemographic` gains a `Source` discriminator so decennial census (2000/2010) can supplement ACS for earlier years. |
| 6 | `EpisodeID` as a `NOT NULL` FK fails to load any event missing an episode id. | **Minor** | `EpisodeID` is nullable. |
| 7 | FEMA range (1953+) vs NOAA range (1996+) mismatch for cross-source "declaration trigger" analysis. | **Minor** | Documented; cross-source features may filter FEMA to 1996+. |

**Unchanged because already correct:** the 3NF decomposition and its FD analysis; the absence of any direct NOAA↔FEMA join (they relate only through the shared `County` dimension and at aggregate grain); exclusion of derived aggregates from the normalized core; the "join on FIPS, never on names" principle; and the 1996 NOAA floor.

---

### 10.2 Round two — found by loading the data

The revision above was reasoned from the source documentation. The corrections below were found by testing the design against the **actual loaded rows** in the local Postgres instance. Every figure cited is measured, not estimated.

The corrections arrived in four waves, and the order matters — several were only visible once the previous wave was fixed:

| wave | # | found by | scale at the time |
| :-- | :-- | :-- | --: |
| 1 | #8–#18 | loading NOAA **1996 alone** + all of FEMA and Census | 48,534 events |
| 2 | #19–#21 | loading **all 31 NOAA years** | 1,803,985 rows |
| 3 | #22–#27 | auditing territories and Puerto Rico | 96,610 demographic rows |
| 4 | **#28–#33** | auditing **what was still unattributed**, then loading FEMA dollars | 1,801,528 events · 847,001 PA projects |

Final loaded scale: **1,801,528 storm events · 5,214 disasters · 96,610 county-year population rows · 847,001 PA project worksheets.**

| # | Issue | Severity | Correction |
| :-- | :-- | :-- | :-- |
| 8 | `UNIQUE(DisasterNumber, DesignatedArea)` **fails on real data** — 21 violating groups / 49 rows. `DesignatedArea` is not unique within a disaster because township names repeat across counties (disaster 4527 designates "Lincoln (Township of)" in six different SD counties). | **Critical** | `FemaCountyDesignation` regrained to **one row per disaster × county**, keyed `PRIMARY KEY (DisasterNumber, FIPS)`. The surrogate `DesignationID` is dropped — the natural key *is* the grain, and enforcing it in the database is what makes the grain non-violable. |
| 9 | `fipsCountyCode = '000'` was treated as "statewide". It is not: of 1,598 such rows, only **464** are genuinely `Statewide`; the other **1,134** are **tribal/reservation** designations across 358 distinct areas (Navajo Nation, Colville Indian Reservation, Oglala Sioux Tribe, …). Flagging them `IsStatewide = true` would badly inflate any statewide-assistance metric. | **Critical** | Statewide is `fipsCountyCode = '000' AND placeCode = '0'`. Non-county designations moved to a separate `FemaAreaDesignation` relation with an explicit `AreaKind` (`'statewide'` \| `'sub_state'`) instead of a boolean, so the second category is named rather than inferred from a NULL plus a false flag. The sub-state bucket is overwhelmingly tribal/reservation but is deliberately **not** labelled `'tribal'`: FEMA supplies no area-level tribal flag (`tribalRequest` is disaster-level — the same reservation appears under both values), and a few rows are not tribal at all ("Aleutian Islands (Census Subarea)", "Palau Island (State)"). |
| 10 | NOAA `CZ_TYPE = 'C'` rows can carry a **zone number that collides with a real county FIPS**, resolving "successfully" to the wrong county. In Oklahoma 1996: 1,921 correct, 26 quarantined, and **28 silently mis-resolved** (`40025` labelled `OKLAHOMA` resolves to Cimarron County). A resolution-success check cannot detect this class. | **Critical** | ETL adds a **code↔name agreement check** after crosswalk resolution: if `CZ_NAME` does not match `County.CountyName` for the resolved FIPS, quarantine with reason `NAME_CODE_MISMATCH`. Resolution success is necessary but not sufficient. |
| 11 | **[RESOLVED by #20 / #28 — the NWS file was located and loaded]** Zone exclusion was documented as a "coverage bias." Measured, it removes **entire disaster categories** from county grain: in 1996, Hurricane (Typhoon), Tropical Storm, Winter Storm, Blizzard, Ice Storm, Heavy Snow, Drought, Heat, Cold/Wind Chill, High Wind, Dense Fog, High Surf and Frost/Freeze are **100% zone-coded** — 20,934 of 48,534 events (43%) and 280 of 522 deaths (54%). A county hurricane ranking would return nothing. | **Major** | Exclusion retained as the default (a zone cannot be attributed to one county), but the bias is restated as a **feature-blocking limitation**, not a footnote. Resolving it requires the NWS Public Zone→County Correlation file; until then, affected categories must be surfaced as unavailable at county grain rather than silently empty. |
| 12 | `CountyDemographic.Source` was specified as `'ACS5' \| 'Decennial'`. The loaded data uses **Census PEP vintages**, and per-capita is available from **1996**, not 2009. | **Major** | `Source` documented as the four loaded PEP-era tags. Correction #5 above (per-capita undefined 1996–2008) is **superseded** — that gap is closed. |
| 13 | Puerto Rico has 78 rows in `County` and **zero rows in `CountyDemographic` for every year**, so per-capita is undefined for all of PR. Separately, NOAA codes PR as `STATE_FIPS = 99` (not 72), so its 111 events resolve to nothing. | **Major** | Documented as a known coverage gap. PR municipio estimates exist in the PEP files and should be loaded; NOAA PR rows are quarantined pending a name-based crosswalk. |
| 14 | `State` contains AS, GU, MP, UM, VI but `County` contains **no counties for any of them** (the Gazetteer source excludes them), while FEMA carries 349 rows for those areas plus MH, FM and PW — codes that are not in `State` at all. | **Major** | Territory scope made explicit rather than accidental. FEMA rows for non-`County` geography are quarantined by design; an FK from designation to `State` is deliberately **not** used for the raw state code. |
| 15 | `DAMAGE_PROPERTY`/`DAMAGE_CROPS` disposition covered `""` but not a literal `"0"`. There are 324 property and 845 crop rows with a bare `"0"` — a **recorded zero**, the opposite of unrecorded. One malformed value (`"0T"`) also exists. | **Minor** | Parsing rule stated in both directions: `"" → NULL`, `"0" → 0`. Unparseable values are quarantined, not coerced. |

| 16 | Correction #10 said "quarantine on name mismatch." Implemented that way it **throws away real events for a coding defect**: the affected rows carry clean, unambiguous county names. | **Major** | Mismatch triggers a **Tier-4 fallback**: look the name up within the same state and accept it **only** when exactly one county matches. Across all 31 years this recovers **257 events** — 169 that would have been quarantined outright and **88 that would have loaded silently onto the wrong county**. Because a name-derived county is weaker evidence than a code-derived one, `StormEvent` gains **`FipsSource`** (`'code'` \| `'name'` \| `'none'`) so the two are never conflated downstream. Ambiguous or zero matches still quarantine (39 rows, all genuine zone names matching no county). |
| 16b | The zone-number-collision bug was believed to be Oklahoma-specific. Running the name-agreement check over all 31 years shows it is **not**: **Georgia is worse than Oklahoma** — 58 silently mis-resolved events across **47 distinct counties**, versus Oklahoma's 28 across 14. Illinois and Virginia have one each. | **Major** | Nothing further to change — the Tier-3/Tier-4 mechanism already catches all four states. Recorded here because the earlier "Oklahoma bug" framing understated the blast radius, and because it is direct evidence that a single-state or single-year sample cannot bound this class of defect. |
| 17 | `BEGIN_DATE_TIME`/`END_DATE_TIME` were specified as "parsed to UTC datetimes". Two problems: the text column carries a **2-digit year** (`29-OCT-96`), ambiguous across 1996–2025; and `CZ_TIMEZONE` is a bare abbreviation (`CST`) in older files and offset-bearing (`CST-6`) in newer ones, with no DST indicator — so a UTC conversion would bake in an unverifiable assumption. | **Major** | Timestamps are built from the **integer** `BEGIN_YEARMONTH`/`DAY`/`TIME` columns (verified identical to the text column on all 48,534 rows of 1996) and stored as **local `TIMESTAMP`** with `CzTimezone` retained alongside. This is lossless — UTC remains derivable — and it makes "events in 1996" match NOAA's own published counts, which are keyed on local time. |
| 18 | The event taxonomy was assumed fixed at "~48 labels". 1996 alone uses 34, and NOAA has renamed labels over the years (`Landslide` → `Debris Flow`). A loader that requires every label to be pre-seeded would reject real events over a taxonomy gap. | **Minor** | `event_type` is seeded with the full standardised list plus known legacy spellings; unseeded labels are **auto-registered** with category `'Unclassified'` so events still load, and `verify/noaa.sql` **fails** while any `'Unclassified'` row exists. A taxonomy gap is loud, not lossy. |

| 19 | `CZ_TYPE` was assumed binary, `'C'` or `'Z'`. Across the full 1996–2026 range there is a **third value, `'M'` (marine zone)** — 7,513 rows, none of which exist in the 1996 file the design was validated against. Treating anything non-`'C'`/`'Z'` as unresolvable quarantined every one of them. | **Major** | `SourceCZType` accepts `'C' \| 'Z' \| 'M'`. Marine rows are retained with `FIPS = NULL` exactly like forecast zones — a marine zone spans water no county represents. The county-exclusion constraint is now "only `'C'` may carry a county" rather than an enumeration of the non-county types, so a fourth value cannot silently break it. Marine rows also carry NOAA pseudo-state codes (`81`–`95`: `GULF OF MEXICO`, `LAKE ERIE`, …) that are absent from `State`; no FK is asserted, so this is harmless. |

| 20 | Zone (`CZ_TYPE='Z'`) events were retained with `FIPS NULL` and excluded from county grain, removing 729,555 events (41%) and making Drought, Heat and Winter effectively unusable per-county. The documented remedy — "explode Z into one row per county" — is **wrong**: `EventID` is `StormEvent`'s PK so N rows cannot share it, and copying damage to N counties would make national totals N× too large. | **Major** | Added `ZoneCountyCrosswalk` (from the NWS Zone-County Correlation file) and a **bridge** `StormEventCounty(EventID, FIPS, Allocation)`. `StormEvent` keeps one row per event with measures stored once; multiplicity and weights live in the bridge. County queries read `SUM(measure × Allocation)`; national totals read `StormEvent` and cannot double-count. Allocation is **equal (1/N)** for MVP — a stated simplification, mitigated by 89% of zones overlapping exactly one county. `StormEvent` also gains `SourceZone` so the curated layer never has to reach into `raw`. |
| 21 | Applying a **current** zone file to 1996 events assumes zone numbers mean the same thing across 30 years. I first assessed this as unmeasurable. It is partly measurable. | **Major** | Two findings from data, not intuition: coverage does **not** decay with age (1996 resolves at 87.3%, 2017 at 74.6%), so the residual is not accumulating drift; and drift is **detectable via zone name** — 91.8% of resolvable zone events have `CZ_NAME` matching the file's `ZoneName` exactly, 3.6% on prefix, and the **4.6% that disagree are quarantined** as `ZONE_NAME_MISMATCH` instead of attributed. Residual unfixable case: a zone redrawn while keeping its name. Disclosed via `CrosswalkVintage` on every crosswalk row. |

| 22 | `CountyDemographic` had **zero Puerto Rico rows in every year** — per-capita undefined for all 78 municipios. Cause: Census publishes PR municipios in products separate from the `co-est*` county files, and the loaders read only the latter. Correction #13 recorded this as a gap; it is now closed. | **Major** | Added `census_03b_pr.sql` loading four PR-specific products under the *same* vintage ownership as the mainland (2,340 rows). Verified against published totals: 1999 = 3,889,507 · 2000 = 3,810,605 · 2010 = 3,721,525. |
| 23 | Census publishes **no annual PR municipio series for the 1990s** (verified: one file in `municipios/totals/`, and `intercensal/st-co/` stops at FIPS 56). `pr-99-1.txt` carries only the April 1990 census and the July 1999 estimate, so 1996–1998 do not exist in any published form. | **Major** | 1999 loads as published. 1996–1998 are **geometrically interpolated** between the two endpoints and carry `Source = 'PR-99-1-INT'` — the only modelled values in the database. The `-INT` suffix is a contract: consumers exclude them with `source NOT LIKE '%-INT'`, and `verify/census.sql` asserts no other source is ever interpolated. The 1999→2000 drop of −2.0% is a real postcensal/intercensal seam, disclosed like the mainland's +2.9%. |
| 24 | 5,194 NOAA Puerto Rico events quarantined as `UNMAPPED_FIPS`. The defect was in the **state** code, not the county: NOAA numbers territories its own way (PR = 99, VI = 96, AS = 97, GU = 98) while the dimension knows PR as 72, so every state-keyed lookup missed. | **Major** | Added `noaa_state_crosswalk`, exceptions-only like `CountyFipsCrosswalk`. **The county code is deliberately NOT remapped** — `raw5` keeps `99011`, which resolves to nothing, because NOAA's `cz_fips` for PR is an internal pseudo-zone number and rebuilding it as `72011` would produce a real but *wrong* municipio: exactly the Oklahoma failure. The canonical state feeds only the evidence-based name lookup. Marine pseudo-states (81–95) are excluded — they are water, not states. |
| 25 | `etl.reject_rows` was **append-only** (`INSERT ... ON CONFLICT DO NOTHING`). An event that used to fail and now succeeds kept its stale reject row for ever, so the quarantine would have permanently over-reported by 5,194 after the PR fix. | **Major** | Both fact loaders now `DELETE FROM etl.reject_rows WHERE sourcesystem = ...` before rebuilding. The reject table is derived like everything else downstream of `raw`: it must reflect the current loader, not the union of every loader that ever ran. |

| 26 | Correction #14 left territory scope undecided. Decided: **AS/GU/MP/VI are U.S. territories and are loaded** (13 county-equivalents seeded, corroborated by two independent federal sources), while **MH/FM/PW are sovereign nations under Compacts of Free Association and are out of scope permanently** — no Census county, FIPS or population exists for them and none ever will. | **Major** | 266 of 349 quarantined FEMA designations recovered across 98 disasters. Remaining 83 are out of scope by design: MH 50, FM 27, plus 6 rows of `69010`, a CNMI **territory-wide aggregate** that appears alongside all four real municipalities in every one of its disasters and would double-count the territory. |
| 27 | Island-area population: Census runs the Island Areas Censuses **decennially only** and conducts no ACS or PEP there (verified). No annual series exists. | **Major** | `CountyDemographic` deliberately holds **zero rows for all 13**. Event counts, declaration counts and damage totals work normally; **per-capita is undefined** and must be surfaced as unavailable rather than returned blank. Loading the three decennial counts as published figures is the documented future improvement — deliberately not interpolated, since three points across 30 years is a far weaker claim than PR's two-endpoint case. |

| 28 | The zone corroboration gate from #21 compared **raw text**, so it read a **notation** difference as a **disagreement**. NOAA writes `S & SE GRAND / W CENTRAL & SW BOULDER`; NWS writes `South and Southeast Grand/West Central and Southwest Boulder`. Same zone. 2,849 events quarantined on `CO034` alone. Separately, NWS sometimes **renumbers** a zone while keeping its name, so live zones quarantined as `ZONE_UNMAPPED`. | **Major** | Added `etl.zone_name_key()` (migration `006`), which expands directional abbreviations before comparing, and split the gate into three tiers recorded in `StormEventCounty.ZoneResolution`: `'direct'` (raw names agree, the #21 rule unchanged, 577,844), `'normalized'` (agree after expansion, 3,552), `'renumbered'` (number absent, name maps to exactly **one** zone in the state, 15,118). **18,670 events recovered; land-only county coverage 93.83% → 94.90%.** Two looser rules were measured and **rejected**: substring containment (+8,871) would mis-attribute every zone **split**, since `Boulder` ⊂ `Boulder and Jefferson` while the county set genuinely changed; prefix-8 on expanded names (+17) collides once expansion makes many names start `NORTHEAST…`. The normaliser changes how a name is *spelled*, never how much difference counts as a *match*. Verified: normalisation collapses **zero** distinct zone names that were not already identical in the source (verify 26), and tier C's `= 1` uniqueness guard excludes the two real shared names — ID `Caribou Range`, PA `Bucks` (verify 27). |
| 29 | Marine events were **neither attributed nor quarantined**. The reasoning was sound — open water is in no county, so there is no failure to report — but the consequence was that **51,373 events were unaccounted for with no record saying why**, indistinguishable by inspection from rows that had silently gone missing. *Absence of a row is not evidence of a decision.* | **Major** | The books now close on a **three-term** identity — attributed 1,660,974 + quarantined 89,181 + out-of-scope 51,373 = loaded 1,801,528, **unaccounted 0** (verify 21) — with the third term **counted by predicate, not stored**. `StormEvent.IsMarine` is a `GENERATED ALWAYS ... STORED` column: `SourceCZType='M' OR (SourceCZType='Z' AND SourceZone IS NULL)`. Generated rather than loader-filled because the value is a function of the row, so it cannot drift or be forgotten by a future writer. A column rather than a documented predicate because the second clause is non-obvious and covers the **larger** group — 43,860 `'Z'` rows under marine pseudo-states (`GULF OF MEXICO`, `LAKE ERIE`) vs 7,513 explicit `'M'` — so getting it wrong silently puts open water in a county ranking. Verify 24 guards that no real state is ever swallowed by it. |
| 29a | **Correction to #29's first implementation.** The gap was first closed with a `MARINE_NO_COUNTY` row in `etl.reject_rows`. Wrong instrument. `reject_rows` exists to preserve what would otherwise be **lost** — an unloaded row's payload, or a verdict not re-derivable from surviving data. Marine events loaded *completely*, and marine-ness is a one-line predicate over columns already on the row, so the 51,373 rows carried **zero** new information at a cost of **78 MB** of duplicated JSONB growing **~3,000 rows/year** for ever. It also made "correct by nature" the **largest** reason code, overstating the apparent failure rate ~3× and forcing every consumer to learn an exception. | **Major** | Retired in migration `007`. The rule now stated explicitly: **scope is a property of the fact → a column on the fact; failure is a verdict about a process → a row in the quarantine.** Verify test 23 asserts `MARINE_NO_COUNTY` never returns. Reclaimed 354 MB. |

| 30 | The platform had **no dollar figure for what the federal government actually paid** — only NOAA's estimate of what was lost. Those are different quantities (total economic loss vs the federal share of eligible costs, with insured losses excluded because FEMA is payer of last resort), so the gap between them is itself the signal: *which counties absorb large physical damage without corresponding federal assistance*. | **Major** | Loaded two further OpenFEMA files into three tables. `FemaDisasterCost` (PK `DisasterNumber`, 3,975 rows) is a 1:1 extension of `FemaDisaster` carrying IHP/HA/ONA/PA/HMGP totals — kept separate, not merged, so "FEMA never published financials" stays expressible as a **missing row** rather than a table of NULLs. `FemaPaCountyObligation` (PK `(DisasterNumber, FIPS)`, 26,401 rows, $133.4B) gives **county-grain federal dollars with NO allocation model** — unlike the NOAA zone bridge, FEMA states the county on the project row, so these are reported not modelled. `FemaPaStateObligation` holds what has no county. Books close exactly: 847,001 project rows = 714,551 county + 131,815 state + 635 quarantined, **unaccounted 0**; dollars reconcile to **$0.00**. |
| 31 | **A $142 BILLION silent mis-resolution, caught before it shipped.** 112,689 PA project rows carry `county = 'Statewide'` **and** a real, resolvable county code. The code is the **applicant's** address — for a state agency, the capital: WV→Kanawha, LA→East Baton Rouge, FL→Leon, NY→Albany, TX→Travis, PR→San Juan. Attributing on the code would have put **$142,071,185,309 — roughly half of all PA money ever obligated — onto about twenty capital counties**, and nothing would have errored: the codes resolve, the counties are real, every join succeeds. Kanawha County WV would have appeared to receive billions it never saw. | **Critical** | The same rule that caught Oklahoma, three orders of magnitude larger: **a code that resolves is necessary but not sufficient — the NAME must corroborate it.** `'Statewide'` is a scope declaration that **outranks** the county code, so those dollars route to `FemaPaStateObligation`. Verify **FC-4** recomputes the bucket straight from raw, independently of the loader, and asserts an exact match (117,228 rows / $142,071,185,309). Separately, 4,379 of 4,991 other code↔name disagreements proved to be pure formatting (`"Baltimore, City of"` vs `"Baltimore city"`) and are rescued by splitting at the comma; the remaining **612 are genuine FEMA errors** (`Frederick County` carrying Cambria County's code) and are quarantined. |
| 32 | `FemaDisasterCost` first asserted money `>= 0` and failed instantly on disaster 3428 (COVID-19), whose PA total is **−$23,499,530.30**. | **Major** | The constraint was wrong, not the data. **Deobligation is real**: FEMA reverses money after audit or closeout, and 3,725 project rows carry a negative `totalObligated` (−$515M in all, largest single reversal −$372,687,108). Money columns are now unconstrained in sign; only **counts** are checked non-negative. Verify **FC-7** asserts the negatives survived, because a loader that clamped them to zero would break the dollar reconciliation and overstate federal spending. |
| 33 | Three ways the cost data will mislead if presented without disclosure. | **Major** | (a) **52.9% of PA dollars are not county-attributable** ($150.1B state-scoped vs $133.4B county-scoped) — a per-county ranking is built on under half the money. (b) Obligations **accrue for years** — Katrina's row was still refreshing in 2026 — so `SourceRefresh` is a **disclosure column**, not metadata: every figure means *obligated as of*, never *final*. (c) The two files **disagree by $752,672,211** with the summary higher in 721 disasters and lower in 11, and this is **not staleness** (identical `lastRefresh`) — the project file simply does not break out every obligation, so county figures are a structural **undercount**. Use disaster totals for "what did it cost", county figures only for relative geographic distribution. |
| 34 | `etl.reject_rows` held failures at **two different grains**: rows that never loaded (3,203) and rows that loaded with one unresolved attribute (89,231). The name is accurate for the first and misleading for the second — 89,181 zone events in a table called "rejects" read as 89,181 events missing from `storm_event`, when every one is loaded and they collectively carry **$174.87 bn** of damage across 45 event types, counting in every aggregate that does not need geography. The failure rate appeared **36× worse** than it is. This had already caused a real bug: verify test 1 (`raw = loaded + rejected`) broke when the `ZONE_*` codes were added, and was patched with a hand-maintained allowlist of load-failure codes **inside the test** — putting the grain distinction in the test rather than the schema, where any later reason code was omitted from it by default. Four verify tests and the `/meta` endpoint each carried their own copy of that list. | **Major** | Split in migration `012` into `etl.reject_rows` (did not load; grain = source row) and `etl.unattributed` (did load, one attribute `NULL`; grain = curated row). Test 1's allowlist is gone — the correct set is now *all of* `reject_rows`. `etl.unattributed` adds an `attribute` column (`'county'` / `'damage'`), so the five duplicated reason-code lists collapse to one filter; this is load-bearing, since `UNPARSEABLE_DAMAGE` sits in the same table but **48 of its 50 events ARE county-attributed**, and reading the table wholesale would double-count them and break the 6.2.2 identity. New verify tests 1b and 1c assert each table's defining property directly (nothing in `reject_rows` is in `storm_event`; everything in `unattributed` is); test 23 now checks `MARINE_NO_COUNTY` against **both** tables. Backfill is idempotent and all 143 checks pass with every bucket count unchanged. **The rule: a reconciliation is only meaningful at a stated grain — a failed attribute is not a failed record.** |
| 35 | **An upsert expresses two of the three change types in a load.** A NOAA year reissue (the `cYYYYMMDD` stamp) brings inserts, updates and potentially **deletes**, and `ON CONFLICT (eventid) DO UPDATE` handles the first two while **silently ignoring the third**, because it only visits eventids present in the incoming file. So the layers would not agree if an event were withdrawn: `raw.storm_events` drops it (`DELETE WHERE year = $yr` before each `COPY`) and `storm_event_county` drops it (rebuilt wholesale from `allocationmethod='equal'`), but `storm_event` would keep it as an orphan with no raw backing — **invisible to the existing reconciliation**, since `raw = curated + reject_rows` compares *counts*, so one withdrawn row left behind is masked by one newly loaded row while the rows are wrong. | **Minor** | **Measured, deliberately not fixed.** The fix is an anti-join delete, ~2 lines. It was written, proven to work (withdrawing one zone event produced 1 orphan; the delete removed it and cascaded its 3 bridge rows via `ON DELETE CASCADE` from migration `004`), and then **removed** — because there is no evidence the failure occurs. The archive ships one file per year, so there is no second vintage of a year to diff, and the orphan count measures **0**. Verify **test 1d** now measures `curated_events_not_in_raw` every run; if it ever fails the fix gets written with evidence in hand. Two findings are what make this the right call rather than laziness. First, **the likelier reissue failure is already covered**: a reissue that changes `cz_name`/`cz_fips` enough to flip the verdict to `unmapped` leaves a stale curated row *while the event is still in raw*, so an anti-join would not catch it either — verify test **1b** does, measured directly as `rejected_yet_loaded = 1 | FAIL`. Second, a **year-scoped** delete cannot be written correctly, because `raw.year` is the year of the **file**, not of the event: 8 events dated January 1996 ship inside the **1997** file (eventids 5585735–5586840, `begin_yearmonth` 199601), so "years present in raw" and "years present in curated" are not the same set of rows. Any future fix must be unscoped, and unscoped is only safe when raw is complete. **The rule: a cheap detector beats a speculative fix — it costs six lines, it turns an assumption into a measurement, and it tells you when the fix is finally worth writing.** |

> **Superseded:** correction #13 (PR has no population; NOAA PR quarantined) is closed by #22–#24. Correction #4 above (statewide → `FIPS NULL` + `IsStatewide`) is replaced by #9; correction #5 (per-capita undefined before 2009) is replaced by #12; correction #10's disposition is refined by #16. **Correction #3** ("zone events excluded from county-level aggregates") is superseded by #20 and #28 — zone events are now *attributed* through `StormEventCounty`, not excluded. **Correction #29's first implementation** (`MARINE_NO_COUNTY` in `reject_rows`) is retired by #29a.
>
> **Validation scope note.** No single load exposed everything, and that is the point. #8–#18 came from 1996 alone; **#19 appeared only when all 31 years loaded** — a single year is not a representative sample of a 30-year federal dataset. **#28–#29 were not found by a failing test at all** but by reconciling attributed + quarantined against loaded and asking where the difference went; **#31 ($142B) was found by checking whether a code that resolved *should* have been trusted**, which no referential-integrity constraint can ask. The recurring lesson across #17, #24, #28 and #31 is one sentence: *a successful join is necessary but not sufficient.*
>
> **Two corrections are self-reversals**, recorded rather than quietly edited away: #29a retires the `MARINE_NO_COUNTY` design introduced hours earlier by #29, and #32 removes a non-negativity constraint that #30 had asserted. Both were caught by the data refusing them.
