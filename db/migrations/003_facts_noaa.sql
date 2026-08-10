-- =====================================================================
-- 003_facts_noaa.sql -- NOAA Storm Events curated facts
--
--   event_type     ~55 rows : NOAA label -> analytical category
--   storm_episode           : one weather system (narrative lives here)
--   storm_event             : one row per observed event (the core fact)
--
-- Plus etl.norm_county_name(), the helper that makes the code<->name
-- agreement check possible.
--
-- Safe to re-run.
-- =====================================================================

BEGIN;

-- ---------------------------------------------------------------------
-- Comparison keys for a county name, used to detect NOAA rows whose
-- cz_fips points at a DIFFERENT county than cz_name says.
--
-- Returns TWO keys and callers test with array overlap (&&), because a
-- single canonical form cannot work: "City" is sometimes a TYPE suffix
-- ("Richmond city") and sometimes part of the NAME ("Charles City
-- County", "James City County", "Carson City"). Stripping it always
-- breaks the second group; never stripping it breaks the first.
--
--   key 1 "full"     : punctuation/diacritics folded, type word kept
--   key 2 "stripped" : one trailing type designator also removed
--
-- Matching if EITHER key agrees resolves every case:
--   RICHMOND (C)       {RICHMOND,RICHMOND}          Richmond city        {RICHMONDCITY,RICHMOND}      -> stripped
--   CHARLES CITY (C)   {CHARLESCITY,CHARLES}        Charles City County  {CHARLESCITYCOUNTY,CHARLESCITY} -> full/stripped
--   BALTIMORE CITY (C) {BALTIMORECITY,BALTIMORE}    Baltimore city       {BALTIMORECITY,BALTIMORE}    -> full
--   HILLSBOROUGH       {HILLSBOROUGH,HILLSBOROUGH}  Hillsborough County  {HILLSBOROUGHCOUNTY,HILLSBOROUGH}
--   NOBLE              {NOBLE,NOBLE}                Bryan County         {BRYANCOUNTY,BRYAN}          -> no overlap, correct
--
-- The type word is only stripped after whitespace, so "HILLSBOROUGH"
-- never loses its own tail to the BOROUGH pattern. upper() runs BEFORE
-- translate(): the fold list is uppercase only, so a lowercase "ñ" would
-- otherwise survive it and then be dropped as non-A-Z, turning
-- "Doña Ana" into "DOAANA" and quarantining that county's events.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION etl.county_name_keys(p TEXT) RETURNS TEXT[]
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$
    WITH base AS (
        SELECT regexp_replace(
                 translate(upper(COALESCE(p,'')),
                           'ÑÁÉÍÓÚÜÀÈÌÒÙÇÂÊÎÔÛÄËÏÖ', 'NAEIOUUAEIOUCAEIOUAEIO'),
                 '\s*\((C|Z)\)\s*$', '', 'g') AS b
    )
    SELECT ARRAY[
        regexp_replace(b, '[^A-Z0-9]', '', 'g'),
        regexp_replace(
          regexp_replace(b,
            '\s+(COUNTY|PARISH|BOROUGH|CENSUS\s+AREA|CITY\s+AND\s+BOROUGH|MUNICIPALITY|MUNICIPIO|CITY|TOWN)$',
            '', 'g'),
          '[^A-Z0-9]', '', 'g')
    ]
    FROM base
$$;

DROP FUNCTION IF EXISTS etl.norm_county_name(TEXT);

-- ---------------------------------------------------------------------
-- event_type -- the label->category mapping lives here, not on the event.
-- NoaaLabel is UNIQUE, so NoaaLabel -> NormalizedCategory does not break
-- 3NF (it is a candidate key).
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS event_type (
    eventtypeid        SERIAL      PRIMARY KEY,
    noaalabel          VARCHAR(50) NOT NULL UNIQUE,
    normalizedcategory VARCHAR(30) NOT NULL
);

-- ---------------------------------------------------------------------
-- storm_episode -- EPISODE_NARRATIVE depends on EPISODE_ID, not EVENT_ID.
-- Holding it here removes the transitive dependency and stops a 12 KB
-- narrative repeating on every event of the episode.
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS storm_episode (
    episodeid        BIGINT PRIMARY KEY,
    episodenarrative TEXT
);

-- ---------------------------------------------------------------------
-- storm_event -- one row per observed event.
--
-- fips NULL is meaningful and load-bearing:
--   * SourceCZType='Z' (forecast zone) or 'M' (marine zone) -> both span
--     geography no single county represents, so they cannot be attributed
--     to one without inventing damage. Kept, excluded from county grain.
--     'M' appears from the 2000s on; it does not exist in the 1996 file.
--   * name-based fallback failed -> see fipssource.
--
-- propertydamageusd / cropdamageusd NULL means NOT RECORDED. It is NOT
-- zero, and conflating them corrupts every AVG and per-capita figure.
--
-- fipssource records HOW the county was determined, so a name-derived
-- match is never silently trusted as if it came from the code.
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS storm_event (
    eventid           BIGINT      PRIMARY KEY,
    episodeid         BIGINT      REFERENCES storm_episode(episodeid),
    fips              CHAR(5)     REFERENCES county(fips),
    eventtypeid       INT         NOT NULL REFERENCES event_type(eventtypeid),
    begindatetime     TIMESTAMP   NOT NULL,
    enddatetime       TIMESTAMP,
    cztimezone        VARCHAR(10),
    injuriesdirect    INT         NOT NULL DEFAULT 0,
    injuriesindirect  INT         NOT NULL DEFAULT 0,
    deathsdirect      INT         NOT NULL DEFAULT 0,
    deathsindirect    INT         NOT NULL DEFAULT 0,
    propertydamageusd BIGINT,
    cropdamageusd     BIGINT,
    magnitude         NUMERIC(10,2),
    magnitudetype     VARCHAR(10),
    torfscale         VARCHAR(5),
    floodcause        VARCHAR(50),
    sourcecztype      CHAR(1)     NOT NULL,
    fipssource        VARCHAR(6)  NOT NULL DEFAULT 'code',
    beginlat          NUMERIC(9,4),
    beginlon          NUMERIC(9,4),
    eventnarrative    TEXT,
    CONSTRAINT storm_event_cztype_chk    CHECK (sourcecztype IN ('C','Z','M')),
    CONSTRAINT storm_event_fipssource_chk CHECK (fipssource IN ('code','name','none')),
    -- Only county-coded rows may carry a county. 'Z' (forecast zone) and
    -- 'M' (marine zone) both span geography no single county represents.
    CONSTRAINT storm_event_noncounty_has_no_fips_chk
        CHECK (sourcecztype = 'C' OR fips IS NULL),
    -- fipssource must agree with whether a county was actually assigned.
    CONSTRAINT storm_event_fipssource_agrees_chk
        CHECK ((fips IS NULL AND fipssource = 'none') OR (fips IS NOT NULL AND fipssource <> 'none')),
    CONSTRAINT storm_event_damage_nonneg_chk
        CHECK (COALESCE(propertydamageusd,0) >= 0 AND COALESCE(cropdamageusd,0) >= 0)
);

CREATE INDEX IF NOT EXISTS storm_event_fips_idx        ON storm_event (fips) WHERE fips IS NOT NULL;
CREATE INDEX IF NOT EXISTS storm_event_begin_idx       ON storm_event (begindatetime);
CREATE INDEX IF NOT EXISTS storm_event_type_idx        ON storm_event (eventtypeid);
-- the county-grain analytics path: county x year x type
CREATE INDEX IF NOT EXISTS storm_event_county_year_idx
    ON storm_event (fips, begindatetime) WHERE sourcecztype = 'C' AND fips IS NOT NULL;

COMMIT;
