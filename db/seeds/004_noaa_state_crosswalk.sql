-- =====================================================================
-- 004_noaa_state_crosswalk.sql -- the four NOAA territory state codes
--
-- Observed in raw.storm_events as STATE_FIPS values that no Census state
-- carries. Only PR currently yields anything: VI/AS/GU have no rows in
-- `county` (the Gazetteer excludes them), so their events still quarantine
-- -- but they quarantine as a COUNTY gap rather than a STATE mismatch,
-- which is the honest reason and the one that points at the real fix.
-- =====================================================================

INSERT INTO noaa_state_crosswalk (noaastatefips, statefips, note) VALUES
    ('99','72','NOAA codes Puerto Rico as 99; Census FIPS is 72'),
    ('96','78','NOAA codes U.S. Virgin Islands as 96; Census FIPS is 78'),
    ('97','60','NOAA codes American Samoa as 97; Census FIPS is 60'),
    ('98','66','NOAA codes Guam as 98; Census FIPS is 66')
ON CONFLICT (noaastatefips) DO UPDATE
    SET statefips = EXCLUDED.statefips, note = EXCLUDED.note;
