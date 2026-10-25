# 1. The FIPS County Key Illusion
You cannot just pad the state and county codes with zeros, merge them, and use that as a primary key. FIPS codes are not permanent. Counties get renamed, merged, split, or recoded over time (e.g., Oglala Lakota County, SD changed its FIPS code in 2015). Because NOAA, FEMA, and the Census took snapshots of the US map at different times, they disagree on what a county is. An inner join on raw FIPS codes will silently delete entire counties from your database.

# 2. The NOAA ↔ FEMA "Missing Link"
There is no ID that connects a specific NOAA weather event to a FEMA disaster declaration. Furthermore, they measure different things: NOAA records a physical weather event (a storm hitting a town), while FEMA records a political/administrative act (a governor requesting federal money for a region). You cannot do a row-to-row join between storm_events and fema_declarations.

# 2.5 FEMA's grain is sub-county, not county — RESOLVED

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

# 2.6 "One disaster" is not a grain NOAA supports — MEASURED, NOT BUILT

A natural feature request: *"show the total damage for Hurricane Katrina"* rather than
damage per county. `storm_episode` looks like the obvious key — aggregate its events and
you have a storm.

**It is not.** This section records why, because the failure is quantified and the negative
result is more useful than the feature would have been.

## 2.6.1 NOAA has no storm name. Anywhere.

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

## 2.6.2 An episode is one forecast office's view, not one storm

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

## 2.6.3 ⚠️ Narrative keyword matching fails, and fails *wrongly*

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

## 2.6.4 FEMA *does* have the name NOAA lacks — with the same fan-out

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

## 2.6.5 What was built instead

Nothing at episode grain. The drill-down that *is* supportable — *"this event was one of 50
in an episode totalling $24.96B"* — states only what NOAA actually records, and is noted as
backlog rather than shipped.

---

# 2.7 Two NOAA rows that look like a duplicate, and almost never are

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

### How much genuine duplication exists: 0.04%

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

# 3. NOAA Zone-to-County Crosswalk
A Zone FIPS code and a County FIPS code are completely different systems. If a Blizzard happens in "Zone 015" and you try to map that directly to your Census county data, you will accidentally assign that blizzard to whatever random county happens to have the FIPS code 015. It will corrupt your data.

## 3.1 Issue: NOAA storm_events database corrupt fips where cz_type = 'C'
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

### 1. Puerto Rico (99xxx): a NOAA-specific coding quirk, not real FIPS
**Explain**:  
  > for PR (and other non-CONUS areas), NOAA's Storm Events data does not populate cz_fips with the real county/municipio FIPS. It uses an internal NWS zone/forecast-area numbering under a 99 (or other pseudo) state prefix, even on rows where cz_type = 'C'. So 99011 is NOAA's internal code for the Carolina area, not a Census FIPS you can join on. 

**Solve**:  
  > 1. Quaratine the corrupt data and safely check by human later or  
  > 2. NOAA-specific PR crosswalk by name (use cz_name and state to look up the correct FIPS) but need to make sure the cz_name is clean cause some of them are actually NOAA forecast zones.

### 1. Alaska (02xxx): confirmed zone data mislabeled as county
**Explain**:  
  > cz_type = 'C' in NOAA database but those fips does not exist in the canonical county fips database, those are NOAA-specific forecast zones nubmers intead of real fips.  

**Solve**:  
  > 1. Quaratine the corrupt data and safely check by human later(preferred) or  
  > 2. NOAA Zone-to-County Crosswalk

### 1. Oklahoma (40xxx) — and Georgia, Illinois, Virginia: the actual bug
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

# The Implementation Plan
To solve this, you need to abandon the idea of a direct join and instead use a dimensional modeling approach. You will build a central "spine" for your geography and time, and attach NOAA and FEMA data to that spine independently.

## 1. Build a Canonical County Dimension (The Crosswalk):
Instead of relying on raw FIPS codes, you must create a dim_county table. This acts as a "crosswalk" or dictionary. You will download the Census Bureau's County Relationship Files (which track FIPS changes over time). This table will map every historical, alternate, or deprecated FIPS code to one single, stable canonical_county_id.  

### rename/merge → crosswalk; split/regroup → historical County row

### State relation data sources:
The ANSI State File(State and State Equivalents):  
https://www.census.gov/library/reference/code-lists/ansi.html  
  
The Region/Division File:  
https://www.census.gov/programs-surveys/popest/geographies/reference-files.html

### County relation data sources:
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
### CountyFipsCrosswalk relation data sources:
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
### CountyDemographic relation data sources:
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

## 1.5 The NOAA Zone-to-County Crosswalk — IMPLEMENTED

**Status: built.** `zone_county_crosswalk` + `storm_event_county` bridge, loaded by
`db/load/noaa_02_zone_bridge.sql` from the NWS Zone-County Correlation file
(https://www.weather.gov/gis/ZoneCounty, `bp<DDmmmYY>.dbx`, pipe-delimited, CRLF).

### data sources:  
https://www.weather.gov/gis/ZoneCounty


### Why a BRIDGE table, not a fan-out of storm_event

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

### Allocation weighting: EQUAL (1/N) — a deliberate MVP simplification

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

### The vintage problem, and how far it is actually solved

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

### 1.5.1 Notation, not disagreement: the over-quarantine defect — FIXED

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

### 1.5.2 Complete accounting: scope vs. failure

The event itself always loads into `storm_event` with `FIPS NULL`; only the county
attribution fails. These are excluded from verify test 1's load reconciliation.

| reason | meaning |
| :-- | :-- |
| `ZONE_UNMAPPED` | zone key absent from the current NWS file **and** the name did not uniquely identify a successor zone |
| `ZONE_NAME_MISMATCH` | zone present but NOAA's name disagrees **even after normalisation** — possible redraw/reuse |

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

The third term is **counted by predicate, not stored**. The audit property is identical and
nothing accumulates. Verify test 21 asserts the identity; test 22 asserts no event is *both*
attributed and quarantined (which is what stops a stale reject from making 21 balance by
cancelling its own double-count); test 23 asserts `MARINE_NO_COUNTY` never comes back.

### 1.5.3 What is left, and why it is not fixable here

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

## 2. Clean and Route the Fact Tables:
Process your storm_events and fema_declarations tables independently.Read the raw cz_fips / fips_county_code from both.Look up the code in your dim_county crosswalk to assign the stable canonical_county_id.~~Crucial for NOAA: Filter out cz_type = 'Z' (Forecast Zones) and only keep cz_type = 'C' (Counties) so you are comparing apples to apples. If you leave Zones in, your county rankings will be severely skewed.~~

## 3. Harmonize the Disaster Taxonomy:
FEMA and NOAA use different names for the same events. You need to create a dim_disaster_type table that maps FEMA's incident_type (e.g., "Hurricane") and NOAA's event_type (e.g., "Hurricane (Typhoon)") to a shared category like "Tropical Cyclone".

## 4. Join Only at the Aggregate Level:
Since row-to-row joins are impossible, you join the datasets at the grain of County + Time Window + Event Category. You will write a query that asks: "In canonical county X, during Month Y, for Disaster Type Z, how many NOAA events occurred, how much damage was recorded, and was there an active FEMA declaration?" This correlation replaces the direct join.


---

# 4. Puerto Rico: two separate defects with one root cause

PR was broken in both directions — no population data, and its storm events quarantined —
because **PR is published separately from the 50 states by both agencies**, and each loader
read only the mainland product.

## 4.1 CountyDemographic had ZERO Puerto Rico rows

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

### The 1996–1998 gap and why those rows are tagged `-INT`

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

### A real discontinuity to disclose

1999 → 2000 drops 3,889,507 → 3,810,605 (**−2.0%**). This is the same postcensal-vs-
intercensal seam as the mainland's 1999→2000 (+2.9%), in the opposite direction: the 1999
postcensal estimate over-projected PR and the 2000 census corrected it down. Not a load bug;
disclose it on any trend crossing that boundary.

## 4.2 NOAA codes Puerto Rico as STATE_FIPS 99, not 72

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

## 4.3 reject_rows must be rebuilt, not appended

Fixing 4.2 exposed a latent bug: the loaders only ever `INSERT ... ON CONFLICT DO NOTHING`
into `etl.reject_rows`. An event that used to fail and now succeeds kept its stale reject row
for ever, so the quarantine would have permanently over-reported by 5,194. Both fact loaders
now `DELETE FROM etl.reject_rows WHERE sourcesystem = ...` before rebuilding it — the reject
table is derived like everything else downstream of `raw`, and must reflect the current
loader rather than the union of every loader that ever ran.


---

# 5. Island areas and Freely Associated States

## 5.1 The decision: US territories IN, sovereign nations OUT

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

### Where the 13 codes came from

No single machine-readable Census file lists island-area county-equivalents alongside the
mainland, so they are hand-seeded like the historical counties and the FIPS crosswalk. They
are corroborated by **two independent federal sources that agree exactly**: OpenFEMA
`DisasterDeclarationsSummaries` and the NWS Zone-County Correlation file.

### `69010` is deliberately NOT loaded

FEMA also uses `69010` "Northern Mariana Islands (County-equivalent)". It is a
**territory-wide aggregate**, not a county: it appears alongside all four real CNMI
municipalities (`69085`, `69100`, `69110`, `69120`) in **every one** of its 6 disasters.
Loading it as a county would double-count the territory, so it stays quarantined.

## 5.2 Population: decennial only, so per-capita is undefined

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

## 5.3 Federal dollars — IMPLEMENTED

`DisasterDeclarationsSummaries` has **no dollar amounts**. That is not an omission — it is
the *declaration registry*: which disasters were declared, where, when, and which assistance
**programs** were switched on. It records the administrative act, not the spending.

Money lives in two further OpenFEMA files, both now loaded.

### 5.3.1 Why this is not a duplicate of NOAA damage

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

### 5.3.2 Two files, two grains, neither a subset of the other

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

### 5.3.3 ⚠️ The $142 billion trap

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

### 5.3.4 Name corroboration: 4,379 false alarms, 612 real conflicts

Of 4,991 apparent code↔name disagreements outside `Statewide`, **4,379 are pure formatting** —
FEMA inverts the county name:

```
FEMA "Baltimore, City of"                 Census "Baltimore city"
FEMA "San Francisco, City and County of"  Census "San Francisco County"
```

Splitting at the comma before comparing fixes all of them. The remaining **612 are genuine
FEMA errors** — `Frederick County` carrying Cambria County's code, `Fulton County` carrying
Denton County's — and are quarantined as `PA_NAME_CODE_MISMATCH` rather than attributed.

### 5.3.5 State FIPS: the abbreviation beats the number

`stateNumberCode` is not trustworthy — 828 Northern Marianas rows carry **`1001`**, which is
not a FIPS at all, and 55 rows carry `0`. `stateAbbreviation` is populated and correct on
every one of them, so the loader resolves the state through `state.statecode` and falls back
to the numeric code. One lookup fixes both defects with no hand-maintained exception list.

`countyCode` also arrives **without leading zeros** (`'9'`, `'89'`, `'145'`; California is
`'6'`). `LPAD` happens in the transform, never in the landing table — padding at load time
would quietly edit the source. Same trap as the NOAA `state_fips` bug.

### 5.3.6 ⚠️ Three disclosures that will mislead if omitted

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

### 5.3.7 The two files disagree — quantified, and it is not staleness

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

### 5.3.8 Accounting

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

## 5.3.9 Reference: what `FemaWebDisasterSummaries` contains


`DisasterDeclarationsSummaries` has **no dollar amounts**. That is not an omission — the
dataset is the *declaration registry*: which disasters were declared, where, when, and which
assistance **programs** were switched on (IH/IA/PA/HM). It records the administrative act,
not the spending.

FEMA publishes money in separate OpenFEMA datasets. The most directly useful is
**`FemaWebDisasterSummaries`**, one row per `disasterNumber`:

| field | meaning |
| :-- | :-- |
| `totalAmountIhpApproved` | Individuals & Households Program approved |
| `totalAmountHaApproved` / `totalAmountOnaApproved` | Housing / Other Needs components |
| `totalObligatedAmountPa` | Public Assistance obligated |
| `totalObligatedAmountCatAb` / `CatC2g` | PA by category group |
| `totalObligatedAmountHmgp` | Hazard Mitigation Grant Program |
| `totalNumberIaApproved` | count of approved IA registrations |

Verified live for Katrina (disaster 1603): IHP **$5,247,169,458**, PA obligated
**$13,596,077,200**, HMGP **$1,683,539,046**, 737,609 IA approvals.

Finer grain exists too — `PublicAssistanceFundedProjectsDetails` (per project, with county),
`HousingAssistanceOwners`/`Renters` (per county per disaster),
`IndividualsAndHouseholdsProgramValidRegistrations`.

### If this is loaded later: two tiers, and NO allocation is needed for the useful one

**Tier 1 — disaster-level totals (easy, ~1 hour).** `FemaWebDisasterSummaries`, 4,003 rows,
one row per `disasterNumber`. Drops straight in as `femadisastercost(disasternumber PK, ...)`
— a pure 1:1 extension of `FemaDisaster`, no new grain, no modelling. Enables federal dollars
by disaster, by incident type, and over time.

**Tier 2 — county-level federal dollars (medium, and NOT an allocation problem).**
`PublicAssistanceFundedProjectsDetails` **v2** (847,001 rows) already publishes obligations at
county grain: `disasterNumber`, `stateNumberCode` + `countyCode` (→ 5-digit FIPS),
`federalShareObligated`, `totalObligated`, `projectAmount`, `mitigationAmount`. Verified live:
project under disaster 4611, St. Charles Parish LA (`22` + `089`), $3,609 federal share.

An earlier draft of this document said per-county dollars would need a weighted bridge like
the NOAA zone fan-out. **That is wrong for Public Assistance** — FEMA publishes it per county,
so it is a straight load subject to the usual FIPS discipline (LPAD, crosswalk resolution,
code↔name agreement). A bridge would only be needed to push `FemaWebDisasterSummaries`
*disaster* totals down to counties, which Tier 2 makes unnecessary for PA.

### Coverage caveats (measured, not assumed)

| | count |
| :-- | --: |
| disasters in `FemaDisaster` | 5,214 |
| ... declared PA / IA | 4,981 / 1,356 |
| rows in `FemaWebDisasterSummaries` | 4,003 |
| ... with a PA obligated amount | 3,000 (60% of PA disasters) |
| ... with an IHP approved amount | 615 (45% of IA disasters) |
| disasters in NOAA's window (1996+) | 3,913 |

Coverage is partial, mostly for older disasters that predate digitised financials, and
obligations keep accruing for years (Katrina's row was still being refreshed in 2023). Any
"total federal cost" figure must be labelled as *obligated to date*, not final.

### Why FEMA money is NOT a better version of NOAA damage

They measure different quantities, and the difference is the point:

| | NOAA `PropertyDamageUSD` | FEMA obligations |
| :-- | :-- | :-- |
| measures | total economic loss to **everyone** | **federal share** of **eligible** costs |
| includes | insured + uninsured, private + public | public infrastructure, debris, emergency measures (PA); capped household grants (IA) |
| excludes | — | insured losses (FEMA is payer of last resort), most private loss |
| coverage | all 1.8M events | only the 5,214 **declared** disasters |
| grain | per event, per county | per disaster (PA projects: per county) |
| timing | estimated at event time | accrues for years after |

A $10B hurricane whose losses are mostly insured private property can yield modest federal
obligations. That gap is **not error** — it is the distinction between what was lost and what
the federal government paid for, and quantifying it (which counties absorb large physical
damage without corresponding federal assistance) is one of the more defensible analytical
questions this platform could answer.
