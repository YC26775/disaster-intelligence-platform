-- =====================================================================
-- 012_split_quarantine.sql -- split one quarantine table into two,
-- because it was holding failures at two different grains.
--
-- ---------------------------------------------------------------------
-- WHY
-- ---------------------------------------------------------------------
-- etl.reject_rows held every row any loader could not fully process.
-- That turned out to be two categorically different things:
--
--   LOAD failure         the source row is NOT in the curated fact
--                        table. It did not load. Nothing downstream
--                        can see it at all.
--
--   ATTRIBUTION failure  the source row IS in the curated fact table.
--                        It loaded fine; ONE ATTRIBUTE could not be
--                        resolved, and is NULL.
--
-- The name "reject_rows" is accurate for the first and misleading for
-- the second. A reader who sees 89,181 NOAA rows in a table called
-- "rejects" reasonably concludes 89,181 events are missing from
-- storm_event. They are not: every one of them is loaded, carries its
-- date, type, damage and narrative, and counts in every aggregate that
-- does not need geography. Only `fips` is NULL.
--
-- The ambiguity was not merely cosmetic -- it produced a real bug.
-- verify/noaa.sql test 1 asserts `raw = loaded + rejected`. When the
-- zone codes were added to the shared table that test began failing,
-- because it was subtracting rows that had in fact loaded. The fix at
-- the time was an explicit allowlist of reason codes in the test
-- (see the comment there), which works but puts the grain distinction
-- in the TEST rather than in the SCHEMA -- so every future reader and
-- every future query had to rediscover it.
--
-- This migration puts it in the schema:
--
--   etl.reject_rows    rows that did NOT load      (grain: source row)
--   etl.unattributed   rows that DID load, with
--                      one unresolved attribute    (grain: curated row)
--
-- Now "is it in reject_rows?" has one meaning, and the allowlist in
-- verify test 1 becomes "everything in reject_rows" -- which is what a
-- reader expects it to be.
--
-- ---------------------------------------------------------------------
-- THE `attribute` COLUMN
-- ---------------------------------------------------------------------
-- etl.unattributed adds a column reject_rows has no use for: WHICH
-- attribute is unresolved. Two reason codes mean "no county", one means
-- "no damage figure", and a consumer counting coverage needs to filter
-- on that -- previously by hardcoding reason codes, as the /meta
-- endpoint and four verify tests all did independently. One column
-- replaces five copies of the same list.
--
-- ---------------------------------------------------------------------
-- WHICH CODE GOES WHERE  (verified against the loaded database)
-- ---------------------------------------------------------------------
--   reject_rows   NOAA    UNMAPPED_FIPS           2,418   0 in storm_event
--                 NOAA    NAME_CODE_MISMATCH         39   0 in storm_event
--                 FEMA    UNMAPPED_FIPS              83   designation row dropped
--                 FEMA_PA PA_UNMAPPED_FIPS           23   in neither obligation table
--                 FEMA_PA PA_NAME_CODE_MISMATCH     612   in neither obligation table
--                 FEMA_PA PA_UNMAPPED_STATE           0   in neither obligation table
--                 FEMA_PA PA_ORPHAN_DISASTER          0   in neither obligation table
--                 FEMA_PA COST_ORPHAN_DISASTER       28   not in femadisastercost
--
--   unattributed  NOAA    ZONE_UNMAPPED          64,424   loaded, fips NULL
--                 NOAA    ZONE_NAME_MISMATCH     24,757   loaded, fips NULL
--                 NOAA    UNPARSEABLE_DAMAGE         50   loaded, damage NULL
--
-- Marine events appear in NEITHER. Open water is in no county, so that
-- is not a failure at either grain -- it is SCOPE, carried by
-- storm_event.ismarine (migration 007).
--
-- Safe to re-run: the backfill is driven off reject_rows, which is
-- emptied of those codes in the same transaction, so a second pass
-- moves nothing.
-- =====================================================================

BEGIN;

CREATE TABLE IF NOT EXISTS etl.unattributed (
    unattributedid BIGSERIAL   PRIMARY KEY,
    sourcesystem   VARCHAR(20) NOT NULL,          -- 'NOAA' | 'FEMA' | 'FEMA_PA'
    sourcekey      TEXT        NOT NULL,          -- key of the row that DID load
    attribute      VARCHAR(20) NOT NULL,          -- which attribute is unresolved
    reasoncode     VARCHAR(40) NOT NULL,          -- why it could not be resolved
    rawpayload     JSONB       NOT NULL,
    loadedat       TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE (sourcesystem, sourcekey, reasoncode),
    CONSTRAINT unattributed_attribute_chk
        CHECK (attribute IN ('county','damage'))
);

CREATE INDEX IF NOT EXISTS unattributed_reason_idx
    ON etl.unattributed (sourcesystem, reasoncode);
CREATE INDEX IF NOT EXISTS unattributed_attribute_idx
    ON etl.unattributed (sourcesystem, attribute);

COMMENT ON TABLE etl.unattributed IS
    'Rows that LOADED into a curated fact table but have one unresolved '
    'attribute, which is NULL there. Not failures to load -- failures to '
    'resolve one field. Contrast etl.reject_rows, which holds rows that '
    'are absent from the curated layer entirely. Rebuilt by each loader '
    'run, so it always reflects the CURRENT rules.';

COMMENT ON COLUMN etl.unattributed.attribute IS
    'The curated attribute left NULL: ''county'' (no storm_event_county '
    'row) or ''damage'' (storm_event damage columns NULL). Filter on this '
    'rather than enumerating reason codes.';

COMMENT ON TABLE etl.reject_rows IS
    'Rows that did NOT load into any curated fact table, with the reason '
    'and the full source payload. Grain is the SOURCE row. Contrast '
    'etl.unattributed, whose rows DID load. Rebuilt by each loader run.';

-- ---------------------------------------------------------------------
-- Backfill: move the three attribution codes across. A database built
-- from scratch by rebuild.sh runs the loaders after this migration and
-- moves nothing, because reject_rows is empty; an EXISTING database
-- gets its rows relocated here without a reload.
-- ---------------------------------------------------------------------
INSERT INTO etl.unattributed
       (sourcesystem, sourcekey, attribute, reasoncode, rawpayload, loadedat)
SELECT r.sourcesystem, r.sourcekey,
       CASE r.reasoncode WHEN 'UNPARSEABLE_DAMAGE' THEN 'damage'
                         ELSE 'county' END,
       r.reasoncode, r.rawpayload, r.loadedat
FROM etl.reject_rows r
WHERE r.reasoncode IN ('ZONE_UNMAPPED','ZONE_NAME_MISMATCH','UNPARSEABLE_DAMAGE')
ON CONFLICT (sourcesystem, sourcekey, reasoncode) DO NOTHING;

DELETE FROM etl.reject_rows
 WHERE reasoncode IN ('ZONE_UNMAPPED','ZONE_NAME_MISMATCH','UNPARSEABLE_DAMAGE');

COMMIT;

ANALYZE etl.unattributed;
ANALYZE etl.reject_rows;
