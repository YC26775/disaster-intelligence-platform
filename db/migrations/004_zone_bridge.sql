-- =====================================================================
-- 004_zone_bridge.sql -- NWS forecast zone -> county attribution
--
--   storm_event.sourcezone   the zone key, so the curated layer is
--                            self-sufficient and never reaches into raw
--   zone_county_crosswalk    one row per (zone, county) it overlaps
--   storm_event_county       the BRIDGE: event x county with a weight
--
-- WHY A BRIDGE AND NOT A FAN-OUT OF storm_event.
-- The obvious design ("explode a zone event into one row per county") is
-- wrong twice over: EventID is storm_event's PRIMARY KEY so N rows cannot
-- share it, and copying the damage to N counties would make the national
-- total N times too big -- SUM over counties would stop equalling SUM over
-- events. Putting the multiplicity in a relationship table instead keeps
-- storm_event one-row-per-event with its measures stored exactly once, and
-- makes the allocation an explicit, swappable number rather than an
-- accident of row duplication.
--
-- Safe to re-run.
-- =====================================================================

BEGIN;

-- ---------------------------------------------------------------------
-- The zone key on the fact table. Without it, county-grain analytics
-- would have to join back to raw.storm_events -- raw exists for rebuilds,
-- not for serving.
--
-- Format matches the NWS file's STATE_ZONE column exactly ('NM201'), so it
-- is the natural join key. NULL for county-coded events, and NULL for
-- marine rows whose "state" is a NOAA pseudo-code (GULF OF MEXICO, LAKE
-- ERIE, ...) that no zone-county file covers -- marine zones cannot be
-- attributed to counties by any means, so nothing is lost that could
-- have been used.
-- ---------------------------------------------------------------------
ALTER TABLE storm_event ADD COLUMN IF NOT EXISTS sourcezone CHAR(5);
CREATE INDEX IF NOT EXISTS storm_event_sourcezone_idx
    ON storm_event (sourcezone) WHERE sourcezone IS NOT NULL;

-- ---------------------------------------------------------------------
-- zone_county_crosswalk -- curated from the NWS Zone-County Correlation
-- file. One row per county a zone overlaps; 89% of zones touch exactly
-- one county, so most rows are 1:1.
--
-- crosswalkvintage is LOAD-BEARING, not metadata. The file is a CURRENT
-- snapshot: NWS redraws zones and reuses numbers, so applying it to a
-- 1996 event assumes that zone meant the same thing then. Recording the
-- vintage is what lets a future historical file be swapped in and the
-- difference measured, instead of the assumption vanishing into the data.
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS zone_county_crosswalk (
    statecode        CHAR(2)     NOT NULL REFERENCES state(statecode),
    zone             CHAR(3)     NOT NULL,
    fips             CHAR(5)     NOT NULL REFERENCES county(fips),
    -- 200, not 80: NWS zone names get long and descriptive. The longest
    -- observed is 131 chars ("South and Southeast Grand/West Central and
    -- Southwest Boulder/Gilpin/... Counties Above 9000 Feet").
    zonename         VARCHAR(200) NOT NULL,
    crosswalkvintage DATE        NOT NULL,
    PRIMARY KEY (statecode, zone, fips)
);

CREATE INDEX IF NOT EXISTS zone_county_crosswalk_key_idx
    ON zone_county_crosswalk (statecode, zone);

-- ---------------------------------------------------------------------
-- storm_event_county -- THE county-grain access path.
--
-- Every county-level query goes through this table, including plain
-- county-coded events (allocation 1.0). That is deliberate: if callers
-- could read storm_event.fips directly for some events and the bridge for
-- others, half of them would forget the allocation and double-count.
--
-- allocationmethod records HOW the weight was derived, so a per-capita
-- figure can always be traced to its attribution assumption:
--   'exact' -- CZ_TYPE='C', one county, weight 1.0, no modelling
--   'equal' -- zone split evenly across the N counties it overlaps
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS storm_event_county (
    eventid          BIGINT       NOT NULL REFERENCES storm_event(eventid) ON DELETE CASCADE,
    fips             CHAR(5)      NOT NULL REFERENCES county(fips),
    allocation       NUMERIC(12,10) NOT NULL,
    allocationmethod VARCHAR(8)   NOT NULL,
    PRIMARY KEY (eventid, fips),
    CONSTRAINT storm_event_county_alloc_chk
        CHECK (allocation > 0 AND allocation <= 1),
    CONSTRAINT storm_event_county_method_chk
        CHECK (allocationmethod IN ('exact','equal'))
);

CREATE INDEX IF NOT EXISTS storm_event_county_fips_idx
    ON storm_event_county (fips);

COMMIT;
