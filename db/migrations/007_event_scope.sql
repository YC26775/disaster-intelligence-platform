-- =====================================================================
-- 007_event_scope.sql -- marine events are OUT OF SCOPE, not REJECTED.
--
-- ---------------------------------------------------------------------
-- WHAT THIS REPLACES, AND WHY THE FIRST ATTEMPT WAS WRONG
-- ---------------------------------------------------------------------
-- Marine events (open water) can never have a county. They were first
-- left out of storm_event_county with nothing written down, which was an
-- auditing problem: 51,373 events unaccounted for by subtraction, with no
-- record saying why. That much was real.
--
-- The fix attempted was a MARINE_NO_COUNTY row in etl.reject_rows. That
-- was the wrong instrument, for a reason worth stating plainly:
--
--   etl.reject_rows exists to preserve what would otherwise be LOST --
--   the payload of a row that never loaded, or the verdict of a process
--   that cannot be re-derived from the surviving data.
--
-- Marine-ness is neither. Every one of those events loaded completely,
-- and "is it marine" is a one-line predicate over two columns that are
-- already on the row. The 51,373 quarantine rows carried ZERO information
-- that was not already in the database -- at a cost of 78 MB of duplicated
-- JSONB, growing ~3,000 rows (~4.6 MB) per year, for ever.
--
-- Worse, it corrupted the meaning of the table it was stored in. Marine
-- immediately became the LARGEST reason code, so any reading of
-- reject_rows as "things that went wrong" overstated the failure rate
-- roughly threefold, and every consumer had to learn an exception.
--
--   SCOPE is a property of the fact.       -> a column on the fact
--   FAILURE is a verdict about a process.  -> a row in the quarantine
--
-- Conflating them makes the quarantine grow without bound with rows that
-- are not problems and were never in question.
--
-- ---------------------------------------------------------------------
-- HOW THE BOOKS STILL CLOSE
-- ---------------------------------------------------------------------
-- The audit requirement is unchanged and still enforced -- the identity
-- simply gains a third term, and the third term is COUNTED by predicate
-- rather than STORED:
--
--     loaded = attributed + quarantined + out_of_scope
--
-- verify/noaa.sql test 21 asserts it. Nothing is silent, and nothing
-- accumulates.
-- =====================================================================

BEGIN;

-- ---------------------------------------------------------------------
-- GENERATED ALWAYS, not a plain column the loader fills in: the value is
-- a function of the row, so the database should compute it rather than
-- trust every future writer to remember. It cannot drift, cannot be set
-- wrong, and cannot be forgotten by a new loader.
--
-- WHY A COLUMN AT ALL, rather than leaving the predicate to callers:
-- the second clause is genuinely non-obvious. NOAA marks marine events
-- two different ways --
--
--   CZ_TYPE='M'                       explicitly marine        (7,513)
--   CZ_TYPE='Z' over a marine
--   pseudo-state (GULF OF MEXICO,
--   LAKE ERIE, ATLANTIC NORTH, ...)   looks like a land zone   (43,860)
--
-- The second group is nearly 6x larger and is invisible to the obvious
-- test. sourcezone is built from the state lookup, so it is NULL exactly
-- when the "state" is a marine pseudo-code -- verified: zero CZ_TYPE='Z'
-- rows with a NULL sourcezone belong to a real state (verify test 24).
--
-- Naming it once here means no analyst has to rediscover that, and no
-- county query silently includes the Gulf of Mexico.
-- ---------------------------------------------------------------------
ALTER TABLE storm_event
    ADD COLUMN IF NOT EXISTS ismarine BOOLEAN
    GENERATED ALWAYS AS (
        sourcecztype = 'M' OR (sourcecztype = 'Z' AND sourcezone IS NULL)
    ) STORED;

COMMENT ON COLUMN storm_event.ismarine IS
    'TRUE for open-water events, which can never be attributed to a county. '
    'County-grain analysis filters WHERE NOT ismarine. This is SCOPE, not a '
    'data defect: these rows are complete and correct, and they still count '
    'toward national damage and casualty totals.';

-- Partial index: the queries that care are county-grain ones excluding
-- marine, and marine is only ~2.9% of rows, so indexing the TRUE side is
-- what makes NOT ismarine cheap to verify and to exclude.
CREATE INDEX IF NOT EXISTS storm_event_marine_idx
    ON storm_event (ismarine) WHERE ismarine;

-- ---------------------------------------------------------------------
-- Retire the rows written by the previous design. Safe to re-run, and a
-- no-op on a database that never had them.
-- ---------------------------------------------------------------------
DELETE FROM etl.reject_rows
 WHERE sourcesystem = 'NOAA' AND reasoncode = 'MARINE_NO_COUNTY';

COMMIT;

ANALYZE storm_event;
