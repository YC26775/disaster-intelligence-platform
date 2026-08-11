# 1. The FIPS County Key Illusion
You cannot just pad the state and county codes with zeros, merge them, and use that as a primary key. FIPS codes are not permanent. Counties get renamed, merged, split, or recoded over time (e.g., Oglala Lakota County, SD changed its FIPS code in 2015). Because NOAA, FEMA, and the Census took snapshots of the US map at different times, they disagree on what a county is. An inner join on raw FIPS codes will silently delete entire counties from your database.

# 2. The NOAA ↔ FEMA "Missing Link"
There is no ID that connects a specific NOAA weather event to a FEMA disaster declaration. Furthermore, they measure different things: NOAA records a physical weather event (a storm hitting a town), while FEMA records a political/administrative act (a governor requesting federal money for a region). You cannot do a row-to-row join between storm_events and fema_declarations.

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

## 1.5 The NOAA Zone-to-County Crosswalk:
You do not filter out the 'Z' events permanently. Instead, you need a second crosswalk table.

The National Weather Service publishes a "Public Zone to County Correlation File" (often found as a text/CSV file on the NWS GIS page). Because a single weather zone often overlaps multiple counties, this file maps every zone_fips to its constituent county_fips.

### data sources:  
https://www.weather.gov/gis/ZoneCounty

Your new pipeline for NOAA looks like this:
### Split:
Separate NOAA events into two buckets: 'C' events and 'Z' events.
### Pass 'C' through:
Send the 'C' events straight to your Census dim_county crosswalk.
### Explode 'Z':
Join your 'Z' events to the NWS Zone-to-County Correlation file. If a blizzard hit Zone A, and Zone A covers Counties 1, 2, and 3, your database will create three rows (one for each county).
### Merge:
Now that your 'Z' events have actual County FIPS codes, you pass them into your Census dim_county crosswalk just like the others.

This way, every disaster—whether it's a localized tornado or a sprawling blizzard—gets accurately mapped to the modern county map.
## 2. Clean and Route the Fact Tables:
Process your storm_events and fema_declarations tables independently.Read the raw cz_fips / fips_county_code from both.Look up the code in your dim_county crosswalk to assign the stable canonical_county_id.~~Crucial for NOAA: Filter out cz_type = 'Z' (Forecast Zones) and only keep cz_type = 'C' (Counties) so you are comparing apples to apples. If you leave Zones in, your county rankings will be severely skewed.~~

## 3. Harmonize the Disaster Taxonomy:
FEMA and NOAA use different names for the same events. You need to create a dim_disaster_type table that maps FEMA's incident_type (e.g., "Hurricane") and NOAA's event_type (e.g., "Hurricane (Typhoon)") to a shared category like "Tropical Cyclone".

## 4. Join Only at the Aggregate Level:
Since row-to-row joins are impossible, you join the datasets at the grain of County + Time Window + Event Category. You will write a query that asks: "In canonical county X, during Month Y, for Disaster Type Z, how many NOAA events occurred, how much damage was recorded, and was there an active FEMA declaration?" This correlation replaces the direct join.
