-- =====================================================================
-- 001_dimensions.sql -- canonical dimension layer (Census-sourced)
--
--   state                 57 rows  : 50 states + DC + PR + 5 territories
--   county             3,234 rows  : 3,222 current + 12 historical
--   countyfipscrosswalk    5 rows  : rename/merge exceptions only
--   countydemographic 94,270 rows  : 4 non-overlapping PEP vintages
--
-- Load order is forced by the FKs:
--   state -> county -> countyfipscrosswalk -> countydemographic
--
-- Safe to re-run.
-- =====================================================================

BEGIN;

-- ---------------------------------------------------------------------
-- state -- StateFIPS (numeric) <-> StateCode (postal) bridge.
-- Region/division are NULL for the 6 territories: the Census
-- region/division file covers only the 50 states + DC.
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS state (
    statecode      CHAR(2)     PRIMARY KEY,
    statefips      CHAR(2)     NOT NULL UNIQUE,
    statename      VARCHAR(50) NOT NULL,
    censusregion   VARCHAR(20),
    censusdivision VARCHAR(30),
    CONSTRAINT state_statefips_chk CHECK (statefips ~ '^[0-9]{2}$'),
    CONSTRAINT state_statecode_chk CHECK (statecode ~ '^[A-Z]{2}$')
);

-- ---------------------------------------------------------------------
-- county -- the canonical geographic anchor. NOT a single-vintage
-- snapshot: it is the union of every county referenced by any source
-- across 1996-present.
--
-- ishistorical = TRUE marks retired SPLIT/REGROUP codes kept for lineage
-- (8 CT legacy counties, 4 AK split-originals). These resolve to
-- themselves. Rename/merge codes do NOT live here -- they go in
-- countyfipscrosswalk. A code is in exactly one of the two, never both.
--
-- WARNING: `WHERE ishistorical = FALSE` is correct for present-day
-- geography lists ONLY. Applying it to historical event queries silently
-- deletes every Connecticut event before 2022.
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS county (
    fips         CHAR(5)      PRIMARY KEY,
    countyname   VARCHAR(100) NOT NULL,
    statecode    CHAR(2)      NOT NULL REFERENCES state(statecode),
    centroidlat  NUMERIC(9,6),
    centroidlon  NUMERIC(9,6),
    ishistorical BOOLEAN      NOT NULL DEFAULT FALSE,
    CONSTRAINT county_fips_chk CHECK (fips ~ '^[0-9]{5}$')
);

CREATE INDEX IF NOT EXISTS county_statecode_idx ON county (statecode);

-- ---------------------------------------------------------------------
-- countyfipscrosswalk -- exceptions only. Every code NOT in this table
-- resolves to itself (identity). ~5 rows, not 3,143.
--
-- Resolution pattern, used by every NOAA/FEMA loader:
--   COALESCE(x.canonicalfips, raw_fips)
--   ... LEFT JOIN countyfipscrosswalk x ON x.rawfips = raw_fips
-- Never join a raw source FIPS directly to county.
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS countyfipscrosswalk (
    rawfips         CHAR(5)     PRIMARY KEY,
    canonicalfips   CHAR(5)     NOT NULL REFERENCES county(fips),
    changetype      VARCHAR(10) NOT NULL,
    censuseffective DATE,
    noaaeffective   DATE,        -- may LAG census (Shannon->Oglala: 5 months)
    note            VARCHAR(120),
    CONSTRAINT countyfipscrosswalk_changetype_chk
        CHECK (changetype IN ('rename','merge')),
    CONSTRAINT countyfipscrosswalk_not_self_chk
        CHECK (rawfips <> canonicalfips)
);

-- ---------------------------------------------------------------------
-- countydemographic -- one population per (county, year, source).
--
-- Each PEP vintage restates its whole back-series, so vintages own
-- NON-OVERLAPPING year ranges and are never blended:
--   CO-99-10  1996-1999 | PEP-V2010 2000-2009
--   PEP-V2020 2010-2019 | PEP-V2025 2020-2025
-- Two vintages writing the same (fips, year) manufactures fake
-- year-over-year jumps. The PK makes that impossible per source; the
-- verify script asserts no year is owned by two sources.
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS countydemographic (
    fips        CHAR(5)     NOT NULL REFERENCES county(fips),
    vintageyear SMALLINT    NOT NULL,
    source      VARCHAR(12) NOT NULL,
    population  INT         NOT NULL,
    PRIMARY KEY (fips, vintageyear, source),
    CONSTRAINT countydemographic_population_chk CHECK (population >= 0),
    -- PR-99-1     published July 1999 PR municipio estimate
    -- PR-99-1-INT  1996-1998 PR, INTERPOLATED between the 1990 census and
    --              the 1999 estimate -- Census publishes no annual PR
    --              municipio series for the 1990s. The '-INT' suffix is the
    --              contract: a modelled value must never be mistaken for a
    --              published one. Filter with source NOT LIKE '%-INT'.
    CONSTRAINT countydemographic_source_chk
        CHECK (source IN ('CO-99-10','PEP-V2010','PEP-V2020','PEP-V2025',
                          'PR-99-1','PR-99-1-INT')),
    CONSTRAINT countydemographic_year_chk
        CHECK (vintageyear BETWEEN 1990 AND 2100)
);

-- per-capita joins filter by year across all counties
CREATE INDEX IF NOT EXISTS countydemographic_year_idx
    ON countydemographic (vintageyear);

COMMIT;
