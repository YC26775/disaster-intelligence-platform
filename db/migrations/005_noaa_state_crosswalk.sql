-- =====================================================================
-- 005_noaa_state_crosswalk.sql -- NOAA pseudo-state FIPS -> canonical
--
-- NOAA's STATE_FIPS is not always the Census state FIPS. For territories
-- it uses its own numbering, which is why 5,194 Puerto Rico events sat in
-- quarantine as UNMAPPED_FIPS: they carry STATE_FIPS = 99, the dimension
-- knows PR as 72, so every lookup keyed on the state missed.
--
-- Exceptions only, exactly like countyfipscrosswalk: any NOAA state code
-- absent from this table is already canonical and resolves to itself.
--
-- Marine pseudo-states (81-95: GULF OF MEXICO, LAKE ERIE, ...) are
-- deliberately NOT here. They are water, not states -- there is no
-- canonical FIPS to map them to, and inventing one would put marine
-- events into a state's county rollups.
-- =====================================================================

BEGIN;

CREATE TABLE IF NOT EXISTS noaa_state_crosswalk (
    noaastatefips CHAR(2)     NOT NULL PRIMARY KEY,
    statefips     CHAR(2)     NOT NULL REFERENCES state(statefips),
    note          VARCHAR(120),
    CONSTRAINT noaa_state_crosswalk_not_self_chk
        CHECK (noaastatefips <> statefips)
);

COMMIT;
