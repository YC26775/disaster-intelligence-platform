-- =====================================================================
-- 001_county_historical.sql -- retired SPLIT / REGROUP county codes
--
-- These are NOT in the Census Gazetteer (they no longer exist), but NOAA
-- and FEMA records from before the change still carry them. A split has
-- no single successor, so it cannot be a crosswalk row -- the old code is
-- kept as its own county row instead, resolving to itself.
--
-- MUST run AFTER the Gazetteer county load (FK to state, and so the
-- current rows are already present).
--
-- Centroids are deliberately NULL: these geographies no longer exist, and
-- inventing a point for them would imply a precision we do not have.
-- =====================================================================

INSERT INTO county (fips, countyname, statecode, centroidlat, centroidlon, ishistorical) VALUES
-- Alaska: split into multiple successors (no single canonical target)
    ('02201','Prince of Wales-Outer Ketchikan Census Area','AK',NULL,NULL,TRUE),  -- 2008 -> 02198 + 02105
    ('02232','Skagway-Hoonah-Angoon Census Area',          'AK',NULL,NULL,TRUE),  -- 2007 -> 02230 + 02105
    ('02261','Valdez-Cordova Census Area',                 'AK',NULL,NULL,TRUE),  -- 2019 -> 02063 + 02066
    ('02280','Wrangell-Petersburg Census Area',            'AK',NULL,NULL,TRUE),  -- 2008 -> 02275 + 02195
-- Connecticut: 8 legacy counties replaced by 9 planning regions (2022-06-06).
-- The regions REGROUP towns, so no county<->region code mapping is faithful.
-- Documented MVP limitation: legacy geography pre-2022, regions 2022+.
    ('09001','Fairfield County',  'CT',NULL,NULL,TRUE),
    ('09003','Hartford County',   'CT',NULL,NULL,TRUE),
    ('09005','Litchfield County', 'CT',NULL,NULL,TRUE),
    ('09007','Middlesex County',  'CT',NULL,NULL,TRUE),
    ('09009','New Haven County',  'CT',NULL,NULL,TRUE),
    ('09011','New London County', 'CT',NULL,NULL,TRUE),
    ('09013','Tolland County',    'CT',NULL,NULL,TRUE),
    ('09015','Windham County',    'CT',NULL,NULL,TRUE)
ON CONFLICT (fips) DO NOTHING;
