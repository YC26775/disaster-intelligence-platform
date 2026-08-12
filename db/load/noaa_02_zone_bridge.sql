-- =====================================================================
-- noaa_02_zone_bridge.sql -- county attribution for zone events
--
-- Populates zone_county_crosswalk from the NWS file, then builds
-- storm_event_county: the single county-grain access path.
--
-- ---------------------------------------------------------------------
-- THE VINTAGE PROBLEM, AND HOW FAR IT IS ACTUALLY SOLVED
-- ---------------------------------------------------------------------
-- The NWS file is a CURRENT snapshot. NWS redraws zone boundaries and
-- reuses zone numbers, so mapping a 1996 event through a 2026 file assumes
-- zone NM201 covered the same counties then.
--
-- VERIFIED (weather.gov/gis/ZoneCounty, checked): that page publishes only
-- TWO files -- bp18mr25.dbx (2025-03-18) and bp16ap26.dbx (2026-04-16).
-- There is no archive. Both are recent, so even loading both would only
-- date-correct 2025+ events; nothing there helps 1996-2024.
--
-- zone_county_crosswalk therefore holds ONE vintage: its PK is
-- (statecode, zone, fips) and a second file would UPDATE those rows, not
-- sit beside them. Supporting true per-event-date lookup needs
-- effective-dating -- PK (statecode, zone, fips, validfrom) plus validto,
-- with the bridge selecting the vintage covering each event's date. That
-- is a small change, deliberately NOT made yet: with no historical files
-- to load it would add machinery with nothing to put in it.
--
-- It is NOT, however, undetectable. The file carries the zone NAME, and
-- NOAA's own CZ_NAME travels with the event. If a zone number has been
-- redrawn or reassigned, the two names diverge. Measured over 1996-2026:
--
--     91.8%  names match exactly          -> attribute
--      3.6%  names match on prefix         -> attribute (NOAA abbreviates)
--      4.6%  names DISAGREE                -> QUARANTINE, do not attribute
--
-- So ~95% of zone events carry positive corroborating evidence that the
-- 2026 mapping still applies, and the ~5% that do not are held back rather
-- than silently mis-attributed. This is the same principle as the county
-- code<->name agreement check: a successful join is necessary but not
-- sufficient.
--
-- What remains unfixable: a zone whose boundary shifted while KEEPING its
-- name would pass this check and be attributed with the wrong county set.
-- Nothing in the available data can detect that. It is disclosed on every
-- zone-derived figure via allocationmethod='equal' + crosswalkvintage.
-- =====================================================================

BEGIN;

-- ---------------------------------------------------------------------
-- STEP 1 -- curate the crosswalk.
-- Rows whose FIPS is not in `county` are dropped here: all 57 are
-- territories/FAS (FM, MH, PW, MP, AS, VI, GU) that have no county rows
-- at all -- the documented territory scope gap, not a new failure.
-- ---------------------------------------------------------------------
-- GROUP BY is required, not cosmetic: a zone made of several disjoint
-- polygons gets ONE ROW PER POLYGON in the source, identical except for
-- the centroid lat/lon. 27 (state, zone, fips) triples repeat that way
-- (e.g. FL011/Jackson twice), and without collapsing them the single
-- INSERT proposes the same key twice -- "ON CONFLICT DO UPDATE command
-- cannot affect row a second time". Centroids are not loaded, so the
-- duplicates carry no information we keep.
INSERT INTO zone_county_crosswalk (statecode, zone, fips, zonename, crosswalkvintage)
SELECT btrim(z.state),
       LPAD(btrim(z.zone), 3, '0'),
       LPAD(btrim(z.fips), 5, '0'),
       min(btrim(z.name)),
       -- Parsed from the filename stamp (bp16ap26 = 16 Apr 2026). Passed
       -- in by rebuild.sh so re-downloading a newer file updates it.
       COALESCE(NULLIF(current_setting('dip.zone_vintage', true), ''), '2026-04-16')::date
FROM raw.nws_zone_county z
JOIN state  s ON s.statecode = btrim(z.state)
JOIN county c ON c.fips      = LPAD(btrim(z.fips), 5, '0')
GROUP BY btrim(z.state), LPAD(btrim(z.zone), 3, '0'), LPAD(btrim(z.fips), 5, '0')
ON CONFLICT (statecode, zone, fips) DO UPDATE
    SET zonename         = EXCLUDED.zonename,
        crosswalkvintage = EXCLUDED.crosswalkvintage;

-- ---------------------------------------------------------------------
-- STEP 2 -- county-coded events: one row, weight 1.0, no modelling.
-- These go through the bridge too, so callers have exactly ONE county
-- access path and cannot forget the allocation for the zone rows.
-- ---------------------------------------------------------------------
INSERT INTO storm_event_county (eventid, fips, allocation, allocationmethod)
SELECT e.eventid, e.fips, 1.0, 'exact'
FROM storm_event e
WHERE e.sourcecztype = 'C' AND e.fips IS NOT NULL
ON CONFLICT (eventid, fips) DO UPDATE
    SET allocation = EXCLUDED.allocation, allocationmethod = EXCLUDED.allocationmethod;

-- ---------------------------------------------------------------------
-- STEP 3 -- zone events: fan out to the counties the zone overlaps,
-- EQUAL (1/N) allocation, but only where the zone name corroborates.
--
-- Equal weighting is a deliberate MVP simplification. It asserts a
-- blizzard affected a rural and an urban county in the same zone equally,
-- which is wrong for damage and casualties (both concentrate where people
-- are). Area- or population-weighting would be more faithful; the
-- allocation column exists so that can be swapped without touching any
-- consumer. See docs/Data_integration_challenges.md.
-- ---------------------------------------------------------------------
WITH ev AS (
    SELECT e.eventid, e.sourcezone,
           upper(regexp_replace(COALESCE(r.cz_name,''), '[^A-Za-z0-9]', '', 'g')) AS noaa_name
    FROM storm_event e
    JOIN raw.storm_events r ON r.event_id = e.eventid
    WHERE e.sourcecztype = 'Z' AND e.sourcezone IS NOT NULL
),
zone_agree AS (
    -- one verdict per zone key, from any of its rows (zonename is constant
    -- within a zone in the source file)
    SELECT statecode, zone,
           upper(regexp_replace(min(zonename), '[^A-Za-z0-9]', '', 'g')) AS file_name,
           count(*) AS n_counties
    FROM zone_county_crosswalk
    GROUP BY statecode, zone
),
attributable AS (
    SELECT ev.eventid, za.statecode, za.zone, za.n_counties
    FROM ev
    JOIN zone_agree za
      ON za.statecode = left(ev.sourcezone, 2)
     AND za.zone      = right(ev.sourcezone, 3)
    -- THE CORROBORATION GATE: exact or prefix name agreement only.
    WHERE ev.noaa_name = za.file_name
       OR left(ev.noaa_name, 8) = left(za.file_name, 8)
)
INSERT INTO storm_event_county (eventid, fips, allocation, allocationmethod)
SELECT a.eventid, x.fips, 1.0 / a.n_counties, 'equal'
FROM attributable a
JOIN zone_county_crosswalk x
  ON x.statecode = a.statecode AND x.zone = a.zone
ON CONFLICT (eventid, fips) DO UPDATE
    SET allocation = EXCLUDED.allocation, allocationmethod = EXCLUDED.allocationmethod;

-- ---------------------------------------------------------------------
-- STEP 4 -- quarantine the zone events that could NOT be attributed.
--
-- These reason codes describe an ATTRIBUTION failure, not a load failure:
-- the event itself is in storm_event with FIPS NULL. verify test 1's
-- reconciliation counts only load failures, so these are excluded there.
--
--   ZONE_UNMAPPED        zone key absent from the current NWS file
--   ZONE_NAME_MISMATCH   zone key present but NOAA's name disagrees with
--                        the file's -- evidence the number was redrawn or
--                        reused, so the county set cannot be trusted
--   (marine rows are NOT quarantined: a marine zone has no county by
--    nature, so there is no failure to report)
-- ---------------------------------------------------------------------
INSERT INTO etl.reject_rows (sourcesystem, sourcekey, reasoncode, rawpayload)
SELECT 'NOAA', e.eventid::text,
       CASE WHEN za.statecode IS NULL THEN 'ZONE_UNMAPPED' ELSE 'ZONE_NAME_MISMATCH' END,
       to_jsonb(r)
FROM storm_event e
JOIN raw.storm_events r ON r.event_id = e.eventid
LEFT JOIN (
    SELECT statecode, zone,
           upper(regexp_replace(min(zonename), '[^A-Za-z0-9]', '', 'g')) AS file_name
    FROM zone_county_crosswalk GROUP BY statecode, zone
) za ON za.statecode = left(e.sourcezone, 2) AND za.zone = right(e.sourcezone, 3)
WHERE e.sourcecztype = 'Z'
  AND e.sourcezone IS NOT NULL
  AND NOT EXISTS (SELECT 1 FROM storm_event_county b WHERE b.eventid = e.eventid)
ON CONFLICT (sourcesystem, sourcekey, reasoncode) DO NOTHING;

COMMIT;

ANALYZE zone_county_crosswalk;
ANALYZE storm_event_county;
