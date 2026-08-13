-- =====================================================================
-- 005_county_territories.sql -- island-area county-equivalents
--
-- The Census Gazetteer national county file covers the 50 states + DC +
-- Puerto Rico only. American Samoa, Guam, the Northern Mariana Islands
-- and the U.S. Virgin Islands have NO rows in it, so FEMA designations
-- for them had nowhere to attach and quarantined as UNMAPPED_FIPS.
--
-- These 13 codes are hand-seeded, like the historical counties and the
-- FIPS crosswalk, because no single machine-readable Census file carries
-- them alongside the mainland. They are corroborated by TWO independent
-- federal sources that agree exactly:
--   * OpenFEMA DisasterDeclarationsSummaries (fipsStateCode+fipsCountyCode)
--   * NWS Zone-County Correlation file (bp16ap26.dbx)
--
-- centroidlat/lon are NULL: the Gazetteer is where centroids come from and
-- it does not cover these. verify/census.sql scopes its centroid check to
-- Gazetteer-sourced rows accordingly.
--
-- POPULATION IS NOT LOADED, and that is a deliberate scope decision, not
-- an oversight. Census runs the Island Areas Censuses only DECENNIALLY
-- (2000/2010/2020) and explicitly does not conduct the ACS or produce PEP
-- annual estimates there. So per-capita is undefined for these 13 --
-- exactly the limitation to surface in the UI rather than hide. Event
-- counts, declaration counts and damage totals all work normally.
--
-- DELIBERATELY EXCLUDED:
--   69010 "Northern Mariana Islands (County-equivalent)" -- a
--     TERRITORY-WIDE aggregate. It appears alongside all four real CNMI
--     municipalities in every one of its 6 disasters, so loading it as a
--     county would double-count the territory. It stays quarantined.
--   MH / FM / PW (Marshall Islands, Micronesia, Palau) -- sovereign
--     nations under Compacts of Free Association, not U.S. geography.
--     No Census county or population exists for them and none ever will.
--     Out of scope by design; see docs/Data_integration_challenges.md.
-- =====================================================================

INSERT INTO county (fips, countyname, statecode, centroidlat, centroidlon, ishistorical) VALUES
    -- American Samoa: 3 districts + 2 unorganised islands
    ('60010','Eastern District',              'AS', NULL, NULL, FALSE),
    ('60020','Manu''a District',              'AS', NULL, NULL, FALSE),
    ('60030','Rose Island',                   'AS', NULL, NULL, FALSE),
    ('60040','Swains Island',                 'AS', NULL, NULL, FALSE),
    ('60050','Western District',              'AS', NULL, NULL, FALSE),
    -- Guam: the whole territory is one county-equivalent
    ('66010','Guam',                          'GU', NULL, NULL, FALSE),
    -- Northern Mariana Islands: 4 municipalities
    ('69085','Northern Islands Municipality', 'MP', NULL, NULL, FALSE),
    ('69100','Rota Municipality',             'MP', NULL, NULL, FALSE),
    ('69110','Saipan Municipality',           'MP', NULL, NULL, FALSE),
    ('69120','Tinian Municipality',           'MP', NULL, NULL, FALSE),
    -- U.S. Virgin Islands: 3 island districts
    ('78010','St. Croix Island',              'VI', NULL, NULL, FALSE),
    ('78020','St. John Island',               'VI', NULL, NULL, FALSE),
    ('78030','St. Thomas Island',             'VI', NULL, NULL, FALSE)
ON CONFLICT (fips) DO NOTHING;
