-- =====================================================================
-- 002_facts_fema.sql  --  FEMA curated fact tables
--
-- Grain contract enforced here, not merely documented:
--   femadisaster            : 1 row per disaster
--   femacountydesignation   : 1 row per (disaster, county)   FIPS NOT NULL
--   femaareadesignation     : 1 row per (disaster, state, place)  -- no county
--   etl.reject_rows         : rows that did NOT load, shared with NOAA
--                             (etl.unattributed, for rows that DID load
--                              with one NULL attribute, is in 012)
--
-- Safe to re-run: every CREATE is IF NOT EXISTS.
-- =====================================================================

BEGIN;

-- ---------------------------------------------------------------------
-- 1. Disaster-level facts. Deduplicated from the raw file, where all
--    seven of these columns repeat identically on every designated-area
--    row (verified: 0 disasters with a varying value on any of them).
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS femadisaster (
    disasternumber     INT          PRIMARY KEY,
    declarationtype    CHAR(2)      NOT NULL,
    incidenttype       VARCHAR(40)  NOT NULL,
    declarationtitle   VARCHAR(120) NOT NULL,
    declarationdate    DATE         NOT NULL,
    fiscalyeardeclared SMALLINT     NOT NULL,
    incidentbegindate  DATE         NOT NULL,
    incidentenddate    DATE,                    -- NULL = ongoing (564 raw rows)
    CONSTRAINT femadisaster_declarationtype_chk
        CHECK (declarationtype IN ('DR','EM','FM'))
);

-- ---------------------------------------------------------------------
-- 2. County designations. The composite PK IS the grain statement:
--    one row per disaster per county. FIPS is NOT NULL, so the key
--    contains no NULLs and the grain cannot be violated silently.
--    No surrogate DesignationID -- it would guarantee row uniqueness
--    while leaving semantic uniqueness unenforced.
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS femacountydesignation (
    disasternumber    INT     NOT NULL REFERENCES femadisaster(disasternumber),
    fips              CHAR(5) NOT NULL REFERENCES county(fips),
    ihprogramdeclared BOOLEAN NOT NULL,
    iaprogramdeclared BOOLEAN NOT NULL,
    paprogramdeclared BOOLEAN NOT NULL,
    hmprogramdeclared BOOLEAN NOT NULL,
    PRIMARY KEY (disasternumber, fips)
);

-- "which disasters hit county X" -- the PK only serves the other direction
CREATE INDEX IF NOT EXISTS femacountydesignation_fips_idx
    ON femacountydesignation (fips);

-- ---------------------------------------------------------------------
-- 3. Designations with no county: statewide declarations and sub-state
--    areas (overwhelmingly tribal/reservation, but NOT exclusively --
--    e.g. "Aleutian Islands (Census Subarea)", "Palau Island (State)").
--
--    statefips is the RAW 2-digit code with NO foreign key: FEMA carries
--    MH / FM / PW (Marshall Is., Micronesia, Palau), which have no row in
--    `state`. It cannot be derived from fips here because there is none.
--    placecode is unique only within a state, so both are in the key.
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS femaareadesignation (
    disasternumber    INT          NOT NULL REFERENCES femadisaster(disasternumber),
    statefips         CHAR(2)      NOT NULL,
    placecode         VARCHAR(5)   NOT NULL,   -- variable length 1-5, never NULL/empty
    areakind          VARCHAR(10)  NOT NULL,
    designatedarea    VARCHAR(120) NOT NULL,
    ihprogramdeclared BOOLEAN      NOT NULL,
    iaprogramdeclared BOOLEAN      NOT NULL,
    paprogramdeclared BOOLEAN      NOT NULL,
    hmprogramdeclared BOOLEAN      NOT NULL,
    PRIMARY KEY (disasternumber, statefips, placecode),
    CONSTRAINT femaareadesignation_areakind_chk
        CHECK (areakind IN ('statewide','sub_state'))
);

CREATE INDEX IF NOT EXISTS femaareadesignation_statefips_idx
    ON femaareadesignation (statefips);

-- ---------------------------------------------------------------------
-- 4. Quarantine. Shared by the FEMA and (later) NOAA loaders.
--    Unresolved codes are never silently dropped and never force-matched.
--    The unique key makes re-running the loader idempotent instead of
--    duplicating every reject on each pass.
--
--    Holds rows that did NOT load into any curated fact table. Rows that
--    DID load but have one unresolved attribute go to etl.unattributed
--    (migration 012) -- two grains, two tables, so that "it is in
--    reject_rows" has exactly one meaning.
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS etl.reject_rows (
    rejectid     BIGSERIAL   PRIMARY KEY,
    sourcesystem VARCHAR(20) NOT NULL,          -- 'FEMA' | 'NOAA'
    sourcekey    TEXT        NOT NULL,          -- natural id of the rejected row
    reasoncode   VARCHAR(40) NOT NULL,
    rawpayload   JSONB       NOT NULL,
    loadedat     TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE (sourcesystem, sourcekey, reasoncode)
);

CREATE INDEX IF NOT EXISTS reject_rows_reason_idx
    ON etl.reject_rows (sourcesystem, reasoncode);

COMMIT;
