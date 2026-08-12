-- =====================================================================
-- noaa_00_raw.sql -- landing table for NOAA StormEvents details files
--
-- Mirror of the bulk CSV: same columns, same order, nothing cleaned.
-- Column ORDER must match the file exactly -- COPY is positional.
--
-- Unlike FEMA (one full file, TRUNCATE + COPY), NOAA ships ONE FILE PER
-- YEAR and reissues corrected files for past years. So this table is
-- append-per-year with a delete of that year first, and event_id carries
-- a PK so a duplicated row in a reissued file fails loudly.
-- =====================================================================

CREATE TABLE IF NOT EXISTS raw.storm_events (
    begin_yearmonth    INTEGER,
    begin_day          INTEGER,
    begin_time         INTEGER,
    end_yearmonth      INTEGER,
    end_day            INTEGER,
    end_time           INTEGER,
    episode_id         INTEGER,
    event_id           INTEGER,
    state              TEXT,
    state_fips         INTEGER,
    year               INTEGER,
    month_name         TEXT,
    event_type         TEXT,
    cz_type            TEXT,
    cz_fips            INTEGER,
    cz_name            TEXT,
    wfo                TEXT,
    begin_date_time    TEXT,
    cz_timezone        TEXT,
    end_date_time      TEXT,
    injuries_direct    INTEGER,
    injuries_indirect  INTEGER,
    deaths_direct      INTEGER,
    deaths_indirect    INTEGER,
    damage_property    TEXT,
    damage_crops       TEXT,
    source             TEXT,
    magnitude          NUMERIC,
    magnitude_type     TEXT,
    flood_cause        TEXT,
    category           INTEGER,
    tor_f_scale        TEXT,
    tor_length         NUMERIC,
    tor_width          NUMERIC,
    tor_other_wfo      TEXT,
    tor_other_cz_state TEXT,
    tor_other_cz_fips  INTEGER,
    tor_other_cz_name  TEXT,
    begin_range        NUMERIC,
    begin_azimuth      TEXT,
    begin_location     TEXT,
    end_range          NUMERIC,
    end_azimuth        TEXT,
    end_location       TEXT,
    begin_lat          NUMERIC,
    begin_lon          NUMERIC,
    end_lat            NUMERIC,
    end_lon            NUMERIC,
    episode_narrative  TEXT,
    event_narrative    TEXT,
    data_source        TEXT
);

-- Reloading a year replaces that year rather than appending to it, so a
-- reissued NOAA file cannot double-count. rebuild.sh deletes the year
-- immediately before COPYing it.
CREATE UNIQUE INDEX IF NOT EXISTS storm_events_event_id_uidx
    ON raw.storm_events (event_id);
CREATE INDEX IF NOT EXISTS storm_events_year_idx
    ON raw.storm_events (year);

-- ---------------------------------------------------------------------
-- NWS Zone-County Correlation file (weather.gov/gis/ZoneCounty).
-- Pipe-delimited, CRLF, .dbx extension but plain text. One row per
-- (zone, county) overlap. Mirror only -- curation happens in
-- noaa_02_zone_bridge.sql.
--
-- Full replace on load, but the TRUNCATE lives in rebuild.sh next to the
-- COPY -- NOT here. This file runs unconditionally; the zone file is
-- optional. Truncating here would empty the table on every run that has
-- no bp*.dbx present, and nothing would refill it.
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS raw.nws_zone_county (
    state      TEXT,   -- 2-char postal
    zone       TEXT,   -- 3-char zone number
    cwa        TEXT,
    name       TEXT,   -- zone name; used to detect zone-number reuse
    state_zone TEXT,   -- state || zone, e.g. 'NM201'
    county     TEXT,
    fips       TEXT,   -- 5-char county FIPS
    time_zone  TEXT,
    fe_area    TEXT,
    lat        TEXT,
    lon        TEXT
);
