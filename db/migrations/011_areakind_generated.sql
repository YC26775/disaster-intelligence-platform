-- =====================================================================
-- 011_areakind_generated.sql -- AreaKind is a function of the row, so
-- the database computes it instead of trusting the loader to.
--
-- ---------------------------------------------------------------------
-- WHY
-- ---------------------------------------------------------------------
-- femaareadesignation.areakind was a plain NOT NULL column that
-- load/fema_01_facts.sql filled in with
--
--     CASE WHEN place_code = '0' THEN 'statewide' ELSE 'sub_state' END
--
-- That expression reads only placecode, which is part of the primary
-- key of the same row. So areakind carries no information the row does
-- not already hold -- it is a stored copy of a rule.
--
-- A stored copy of a rule is a rule that can be broken. Nothing stopped
-- a future writer -- a patch, a backfill, a second loader -- from
-- storing areakind='statewide' on a row whose placecode is 80662
-- (Ysleta del Sur Pueblo). No constraint would have objected, and the
-- symptom would be a silently inflated statewide-assistance metric.
--
-- That is not hypothetical: it is correction #9 in the design doc. The
-- original loader treated all 1,598 fipsCountyCode='000' rows as
-- statewide when only 464 are, overstating the statewide bucket 3.4x.
-- The DATA was fixed then; the RULE stayed unenforced until now.
--
--   A value derived from the row  -> GENERATED, computed by the database
--   A value asserted by a source  -> a plain column, loaded and checked
--
-- Same reasoning, same mechanism as storm_event.ismarine in migration
-- 007. See that file for the fuller statement of the principle.
--
-- ---------------------------------------------------------------------
-- WHY DROP AND RE-ADD RATHER THAN ALTER
-- ---------------------------------------------------------------------
-- Postgres has no "convert an existing column to GENERATED". The column
-- must be dropped and recreated, which also drops the CHECK constraint
-- that rode on it; the CHECK is re-added below. Dropping moves areakind
-- to the end of the column order -- harmless here, because the loader
-- and every verify query name their columns explicitly (no SELECT *
-- depends on position).
--
-- No data is lost: every value is recomputed from placecode, which is
-- in the primary key and therefore cannot be NULL or absent.
-- =====================================================================

BEGIN;

-- Idempotent: only drop if it is still the old, loader-filled column.
-- is_generated = 'ALWAYS' means a previous run already converted it.
DO $$
BEGIN
    IF EXISTS (
        SELECT 1 FROM information_schema.columns
         WHERE table_schema = 'public'
           AND table_name   = 'femaareadesignation'
           AND column_name  = 'areakind'
           AND is_generated = 'NEVER'
    ) THEN
        ALTER TABLE femaareadesignation DROP COLUMN areakind;
    END IF;
END $$;

ALTER TABLE femaareadesignation
    ADD COLUMN IF NOT EXISTS areakind VARCHAR(10)
    GENERATED ALWAYS AS (
        CASE WHEN placecode = '0' THEN 'statewide' ELSE 'sub_state' END
    ) STORED;

COMMENT ON COLUMN femaareadesignation.areakind IS
    'GENERATED from placecode: ''0'' is a genuine statewide designation, any '
    'other place code is a sub-state area (overwhelmingly tribal/reservation, '
    'but deliberately not labelled ''tribal'' -- FEMA publishes no area-level '
    'tribal flag). Computed, not loaded, so it cannot disagree with placecode.';

-- Redundant against a generated column by construction, and kept anyway:
-- it states the domain for a reader and would catch a future edit to the
-- generation expression that widened it.
ALTER TABLE femaareadesignation
    DROP CONSTRAINT IF EXISTS femaareadesignation_areakind_chk;
ALTER TABLE femaareadesignation
    ADD CONSTRAINT femaareadesignation_areakind_chk
        CHECK (areakind IN ('statewide','sub_state'));

COMMIT;

ANALYZE femaareadesignation;
