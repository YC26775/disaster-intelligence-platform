-- =====================================================================
-- fema_01_facts.sql -- raw.fema_declarations -> curated FEMA facts
--
-- Idempotent: re-running updates in place instead of appending.
-- Run AFTER 002_facts_fema.sql. Whole thing is one transaction, so a
-- failure anywhere leaves the curated tables untouched.
--
-- Expected results (verified against the current raw table):
--   femadisaster           5,214
--   femacountydesignation 67,570
--   femaareadesignation    1,598
--   reject_rows               83
--   reconciliation: 67,570 + 1,598 + 83 = 69,251;  70,088 - 69,251 = 837
--                   = the sub-county rows absorbed by the county collapse
--
-- (An earlier revision of this header read 67,304 / 349. Seeding the 13
-- island-area county-equivalents in seeds/005 turned 266 UNMAPPED_FIPS
-- rejects into real county designations: 349 - 266 = 83 and
-- 67,304 + 266 = 67,570. The 69,251 total is unchanged, which is the
-- point -- rows moved between buckets, none were created or lost.)
-- =====================================================================

BEGIN;

-- ---------------------------------------------------------------------
-- STEP 0 -- clear this source's quarantine before rebuilding it.
-- reject_rows is DERIVED, like every other table downstream of raw: it
-- must reflect the CURRENT loader, not the union of every loader that has
-- ever run. Without this, an event that used to fail and now succeeds
-- keeps its stale reject row and the quarantine over-reports for ever --
-- which is exactly what happened when the Puerto Rico state crosswalk
-- turned 5,194 UNMAPPED_FIPS rows into successful loads.
-- ---------------------------------------------------------------------
-- Only reject_rows: every FEMA failure here is a LOAD failure (the
-- designation row reaches no curated table). This loader writes nothing
-- to etl.unattributed, so there is nothing of its own to clear there.
DELETE FROM etl.reject_rows WHERE sourcesystem = 'FEMA';

-- ---------------------------------------------------------------------
-- STEP 1 -- Disaster-level facts (dedup 70,088 raw rows -> 5,214)
-- ---------------------------------------------------------------------
INSERT INTO femadisaster (
    disasternumber, declarationtype, incidenttype, declarationtitle,
    declarationdate, fiscalyeardeclared, incidentbegindate, incidentenddate
)
SELECT DISTINCT
    f.disaster_number,
    f.declaration_type,
    f.incident_type,
    f.declaration_title,
    f.declaration_date::date,
    f.fy_declared,
    f.incident_begin_date::date,
    f.incident_end_date::date
FROM raw.fema_declarations f
ON CONFLICT (disasternumber) DO UPDATE SET
    declarationtype    = EXCLUDED.declarationtype,
    incidenttype       = EXCLUDED.incidenttype,
    declarationtitle   = EXCLUDED.declarationtitle,
    declarationdate    = EXCLUDED.declarationdate,
    fiscalyeardeclared = EXCLUDED.fiscalyeardeclared,
    incidentbegindate  = EXCLUDED.incidentbegindate,
    incidentenddate    = EXCLUDED.incidentenddate;

-- ---------------------------------------------------------------------
-- STEP 2 -- County designations
--
--   a) build the raw 5-digit code with LPAD (never trust source padding)
--   b) resolve through the crosswalk with the identity default
--      COALESCE(canonicalfips, raw5) -- NEVER join raw FIPS to county
--   c) keep only codes that land on a real county row
--   d) collapse FEMA's sub-county grain to county grain, OR-ing the
--      program flags (1,627 raw rows across 204 disasters are townships,
--      plantations and cities inside a county)
-- ---------------------------------------------------------------------
WITH resolved AS (
    SELECT
        f.disaster_number,
        COALESCE(x.canonicalfips,
                 LPAD(f.fips_state_code, 2, '0') || LPAD(f.fips_county_code, 3, '0')
        ) AS canonicalfips,
        (f.ih_program_declared = 1) AS ih,
        (f.ia_program_declared = 1) AS ia,
        (f.pa_program_declared = 1) AS pa,
        (f.hm_program_declared = 1) AS hm
    FROM raw.fema_declarations f
    LEFT JOIN countyfipscrosswalk x
           ON x.rawfips = LPAD(f.fips_state_code, 2, '0') || LPAD(f.fips_county_code, 3, '0')
    WHERE f.fips_county_code <> '000'
)
INSERT INTO femacountydesignation (
    disasternumber, fips,
    ihprogramdeclared, iaprogramdeclared, paprogramdeclared, hmprogramdeclared
)
SELECT r.disaster_number,
       r.canonicalfips,
       bool_or(r.ih), bool_or(r.ia), bool_or(r.pa), bool_or(r.hm)
FROM resolved r
JOIN county c ON c.fips = r.canonicalfips        -- drops the 349 unmappable; step 4 quarantines them
GROUP BY r.disaster_number, r.canonicalfips
ON CONFLICT (disasternumber, fips) DO UPDATE SET
    ihprogramdeclared = EXCLUDED.ihprogramdeclared,
    iaprogramdeclared = EXCLUDED.iaprogramdeclared,
    paprogramdeclared = EXCLUDED.paprogramdeclared,
    hmprogramdeclared = EXCLUDED.hmprogramdeclared;

-- ---------------------------------------------------------------------
-- STEP 3 -- Non-county designations
--   statewide  = fips_county_code '000' AND place_code '0'   (464 rows)
--   sub_state  = fips_county_code '000' AND real place code (1,134 rows)
-- NOT a "statewide" boolean: treating all 1,598 as statewide would
-- inflate every statewide-assistance metric by ~3.4x.
--
-- areakind is NOT written here. It is GENERATED ALWAYS from placecode
-- (migration 011) because it is a function of the row, not a fact the
-- source asserts -- the same reasoning as storm_event.ismarine. Writing
-- it would be an error: Postgres rejects an INSERT into a generated
-- column, which is exactly the protection wanted.
-- ---------------------------------------------------------------------
INSERT INTO femaareadesignation (
    disasternumber, statefips, placecode, designatedarea,
    ihprogramdeclared, iaprogramdeclared, paprogramdeclared, hmprogramdeclared
)
SELECT
    f.disaster_number,
    LPAD(f.fips_state_code, 2, '0'),
    f.place_code,
    f.designated_area,
    bool_or(f.ih_program_declared = 1),
    bool_or(f.ia_program_declared = 1),
    bool_or(f.pa_program_declared = 1),
    bool_or(f.hm_program_declared = 1)
FROM raw.fema_declarations f
WHERE f.fips_county_code = '000'
GROUP BY f.disaster_number, LPAD(f.fips_state_code, 2, '0'), f.place_code,
         f.designated_area
ON CONFLICT (disasternumber, statefips, placecode) DO UPDATE SET
    designatedarea    = EXCLUDED.designatedarea,
    ihprogramdeclared = EXCLUDED.ihprogramdeclared,
    iaprogramdeclared = EXCLUDED.iaprogramdeclared,
    paprogramdeclared = EXCLUDED.paprogramdeclared,
    hmprogramdeclared = EXCLUDED.hmprogramdeclared;

-- ---------------------------------------------------------------------
-- STEP 4 -- Quarantine the unmappable (expected: 349)
-- All are territories / Freely Associated States absent from `county`:
-- VI, GU, AS, MP (no counties loaded) and MH, FM, PW (not even in `state`).
-- ---------------------------------------------------------------------
INSERT INTO etl.reject_rows (sourcesystem, sourcekey, reasoncode, rawpayload)
SELECT 'FEMA',
       f.id,
       'UNMAPPED_FIPS',
       to_jsonb(f)
FROM raw.fema_declarations f
LEFT JOIN countyfipscrosswalk x
       ON x.rawfips = LPAD(f.fips_state_code, 2, '0') || LPAD(f.fips_county_code, 3, '0')
LEFT JOIN county c
       ON c.fips = COALESCE(x.canonicalfips,
                            LPAD(f.fips_state_code, 2, '0') || LPAD(f.fips_county_code, 3, '0'))
WHERE f.fips_county_code <> '000'
  AND c.fips IS NULL
ON CONFLICT (sourcesystem, sourcekey, reasoncode) DO NOTHING;

COMMIT;
