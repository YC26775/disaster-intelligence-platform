-- =====================================================================
-- census_02_county.sql -- staging -> county    (expect 3,222 current rows)
--
-- Source: 2025 Census Gazetteer national counties (pipe-delimited).
-- GEOID is already the 5-digit canonical FIPS; USPS is the postal code, so
-- this joins `state` directly. Census is the canonical FIPS authority and
-- is therefore NOT run through the crosswalk -- NOAA and FEMA are the
-- followers that get resolved TO these codes.
--
-- Covers 50 states + DC + PR (3,222). AS/GU/MP/UM/VI are absent from the
-- Gazetteer, so they have zero counties -- a known, documented scope gap,
-- not a load failure. FEMA carries 349 rows for those areas; they are
-- quarantined by design.
--
-- ishistorical is hardcoded FALSE and never touched on conflict, so
-- re-running cannot demote the seeded historical rows.
-- =====================================================================

BEGIN;

INSERT INTO county (fips, countyname, statecode, centroidlat, centroidlon, ishistorical)
SELECT
    btrim(g.geoid),
    btrim(g.name),
    btrim(g.usps),
    NULLIF(btrim(g.intptlat),  '')::NUMERIC(9,6),
    NULLIF(btrim(g.intptlong), '')::NUMERIC(9,6),
    FALSE
FROM staging_gazetteer_county g
WHERE btrim(g.geoid) ~ '^[0-9]{5}$'
ON CONFLICT (fips) DO UPDATE SET
    countyname  = EXCLUDED.countyname,
    statecode   = EXCLUDED.statecode,
    centroidlat = EXCLUDED.centroidlat,
    centroidlon = EXCLUDED.centroidlon;
    -- ishistorical intentionally NOT updated

COMMIT;
