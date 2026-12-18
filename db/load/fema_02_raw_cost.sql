-- =====================================================================
-- fema_02_raw_cost.sql -- landing tables for the two FEMA COST files
--
-- Same contract as fema_00_raw.sql: a MIRROR of the file. Same columns,
-- same order, nothing cleaned, no CHECKs and no FKs. Column ORDER must
-- match the CSV exactly -- COPY is positional and ignores header names.
--
-- TWO files, because FEMA publishes federal money at two different grains
-- and neither one subsumes the other:
--
--   FemaWebDisasterSummaries          4,003 rows, ONE PER DISASTER.
--     Every program in one row: IHP/HA/ONA (household assistance),
--     PA (public infrastructure), HMGP (mitigation). Broad but coarse.
--
--   PublicAssistanceFundedProjectsDetails  847,001 rows, ONE PER PROJECT,
--     already carrying stateNumberCode + countyCode. This is the file
--     that makes per-county federal dollars possible WITHOUT any
--     allocation model -- unlike the NOAA zone bridge, no weight has to
--     be invented, because FEMA states the county itself.
--
-- They cover DIFFERENT disasters, so loading only one loses real data:
--   disaster-level PA totals ....... 3,000 disasters
--   project-level PA detail ........ 1,783 disasters
-- The summaries reach back before the project system was digitised; the
-- project file is the only source of county grain. Keep both.
-- =====================================================================

-- ---------------------------------------------------------------------
-- TIER 1 -- disaster-level program totals.
--
-- Money columns are NUMERIC(16,2), not BIGINT: FEMA publishes cents, and
-- rounding at the landing stage would make the raw table stop being a
-- mirror. They are also mostly NULL -- deliberately preserved as NULL and
-- never coerced to 0, because "FEMA never digitised this disaster's
-- financials" and "FEMA obligated nothing" are different facts and only
-- NULL can tell them apart. Populated shares, measured:
--     totalObligatedAmountPa    3,000 / 4,003  (74.9%)
--     totalObligatedAmountHmgp  2,897 / 4,003  (72.4%)
--     totalAmountIhpApproved      615 / 4,003  (15.4%)
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS raw.fema_disaster_summaries;

CREATE TABLE raw.fema_disaster_summaries (
    disaster_number                INTEGER,
    -- NUMERIC, not INTEGER, because that is what FEMA now sends: as of
    -- December 2026 the v1 export renders this count as "28853.00".
    -- A raw table mirrors the file, so the widening belongs here and the
    -- narrowing belongs in the transform, where it is checked.
    total_number_ia_approved       NUMERIC,
    total_amount_ihp_approved      NUMERIC(16,2),
    total_amount_ha_approved       NUMERIC(16,2),
    total_amount_ona_approved      NUMERIC(16,2),
    total_obligated_amount_pa      NUMERIC(16,2),
    total_obligated_amount_cat_ab  NUMERIC(16,2),
    total_obligated_amount_cat_c2g NUMERIC(16,2),
    pa_load_date                   TIMESTAMPTZ,
    ia_load_date                   TIMESTAMPTZ,
    total_obligated_amount_hmgp    NUMERIC(16,2),
    hash                           TEXT,
    last_refresh                   TIMESTAMPTZ,
    id                             TEXT
);

-- ---------------------------------------------------------------------
-- TIER 2 -- one row per Public Assistance project worksheet.
--
-- county_code and state_number_code are TEXT and are loaded VERBATIM,
-- WITHOUT leading zeros -- because that is what the file contains:
--     countyCode length 1: 98,873 rows   ('9')
--     countyCode length 2: 485,264 rows  ('89')
--     countyCode length 3: 262,864 rows  ('145')
-- California arrives as stateNumberCode '6', not '06'. LPAD belongs in
-- the TRANSFORM, not here; padding at the landing stage would quietly
-- edit the source. This is the same trap that produced the NOAA
-- state_fips bug -- see load/noaa_01_facts.sql.
--
-- 19,126 rows carry a blank or '0' county code: PA projects with no
-- county, exactly like FEMA's '000' designations. They are NOT dropped;
-- fema_03_cost.sql routes them to femapastateobligation so their
-- $9.4 BILLION stays in the accounting.
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS raw.fema_pa_projects;

CREATE TABLE raw.fema_pa_projects (
    disaster_number           INTEGER,
    declaration_date          TIMESTAMPTZ,
    incident_type             TEXT,
    pw_number                 INTEGER,
    application_title         TEXT,
    applicant_id              TEXT,
    damage_category_code      TEXT,
    damage_category_descrip   TEXT,
    project_status            TEXT,
    project_process_step      TEXT,
    project_size              TEXT,
    county                    TEXT,
    county_code               TEXT,
    state_abbreviation        TEXT,
    state_number_code         TEXT,
    project_amount            NUMERIC(16,2),
    federal_share_obligated   NUMERIC(16,2),
    total_obligated           NUMERIC(16,2),
    last_obligation_date      TIMESTAMPTZ,
    first_obligation_date     TIMESTAMPTZ,
    mitigation_amount         NUMERIC(16,2),
    gm_project_id             TEXT,
    gm_applicant_id           TEXT,
    last_refresh              TIMESTAMPTZ,
    hash                      TEXT
);

-- Created empty above; rebuild.sh COPYs into both immediately after.
-- DROP rather than TRUNCATE for the same reason as fema_00_raw.sql: the
-- column list here IS the contract with a positional COPY, and
-- CREATE TABLE IF NOT EXISTS leaves an existing database on the old
-- shape while this file claims the new one.
