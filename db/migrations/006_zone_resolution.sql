-- =====================================================================
-- 006_zone_resolution.sql -- zone-name normalisation + attribution
--                            provenance on the county bridge.
--
-- Adds two things, both additive and safe to re-run:
--
--   etl.zone_name_key(text)        the NOTATION normaliser
--   storm_event_county.zoneresolution   HOW the zone key was resolved
--
-- ---------------------------------------------------------------------
-- WHY A NORMALISER EXISTS AT ALL
-- ---------------------------------------------------------------------
-- The zone bridge only attributes a zone event to counties when NOAA's
-- CZ_NAME corroborates the NWS file's zone name -- a successful join on
-- the zone NUMBER is necessary but not sufficient, because NWS reuses
-- numbers after a redraw. That gate is right, but it was comparing raw
-- text, and the two agencies write the same name differently:
--
--   NOAA  S & SE GRAND / W CENTRAL & SW BOULDER / GILPIN / ...
--   NWS   South and Southeast Grand/West Central and Southwest Boulder/...
--
-- Identical zone, pure notation. 28,005 events were quarantined as
-- ZONE_NAME_MISMATCH, and a measurable slice of them were false alarms.
-- Expanding the abbreviations makes the comparison see through the
-- notation without loosening what counts as agreement.
--
-- ---------------------------------------------------------------------
-- WHY *ONLY* ABBREVIATION EXPANSION
-- ---------------------------------------------------------------------
-- Looser rules were measured and REJECTED, on purpose:
--
--   substring containment   would rescue 8,871 more -- and would silently
--                           mis-attribute every zone SPLIT, because
--                           'Boulder' is contained in 'Boulder and
--                           Jefferson' while the county set genuinely
--                           changed. That is precisely the failure the
--                           corroboration gate exists to prevent.
--   prefix-8 on EXPANDED    worth only +17 events, and expansion makes
--     names                 many names begin 'NORTHEAST...' / 'SOUTH...',
--                           so an 8-char prefix starts colliding. Strictly
--                           worse than the raw-text prefix rule already in
--                           use, for no meaningful gain.
--
-- So the normaliser is deliberately conservative: it changes how the SAME
-- name is spelled, never how much difference counts as a match.
--
-- SAFETY, MEASURED: across all 4,000-odd (state, zone) pairs in the NWS
-- file, normalisation collapses ZERO pairs of distinct zone names that
-- were not already identical in raw text. The only two collisions
-- (ID Caribou Range 063/075, PA Bucks 105/106) are real NWS splits that
-- share a name verbatim, and both are excluded by the uniqueness guard in
-- the loader rather than by the normaliser.
-- =====================================================================

BEGIN;

-- ---------------------------------------------------------------------
-- Expand the directional abbreviations NOAA uses and NWS spells out, then
-- strip to alphanumerics. Word-boundary anchored (\m..\M) so 'S' in
-- 'S GRAND' expands but the S in 'SUMMIT' does not.
--
-- Two-letter forms are expanded BEFORE one-letter forms. Order is
-- load-bearing: rewriting 'N' first would turn 'NE' into 'NORTHE'.
--
-- Written as a CTE chain rather than 12 nested regexp_replace() calls
-- purely for legibility -- the nesting is unreadable and easy to
-- mis-parenthesise.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION etl.zone_name_key(p TEXT) RETURNS TEXT
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $fn$
    WITH s00 AS (SELECT replace(upper(COALESCE(p,'')), '&', ' AND ') AS s),
         s01 AS (SELECT regexp_replace(s, '\mNE\M',   'NORTHEAST', 'g') AS s FROM s00),
         s02 AS (SELECT regexp_replace(s, '\mNW\M',   'NORTHWEST', 'g') AS s FROM s01),
         s03 AS (SELECT regexp_replace(s, '\mSE\M',   'SOUTHEAST', 'g') AS s FROM s02),
         s04 AS (SELECT regexp_replace(s, '\mSW\M',   'SOUTHWEST', 'g') AS s FROM s03),
         s05 AS (SELECT regexp_replace(s, '\mN\M',    'NORTH',     'g') AS s FROM s04),
         s06 AS (SELECT regexp_replace(s, '\mS\M',    'SOUTH',     'g') AS s FROM s05),
         s07 AS (SELECT regexp_replace(s, '\mE\M',    'EAST',      'g') AS s FROM s06),
         s08 AS (SELECT regexp_replace(s, '\mW\M',    'WEST',      'g') AS s FROM s07),
         s09 AS (SELECT regexp_replace(s, '\mC\M',    'CENTRAL',   'g') AS s FROM s08),
         s10 AS (SELECT regexp_replace(s, '\mCTRL\M', 'CENTRAL',   'g') AS s FROM s09),
         s11 AS (SELECT regexp_replace(s, '\mMTNS?\M','MOUNTAINS', 'g') AS s FROM s10)
    SELECT regexp_replace(s, '[^A-Z0-9]', '', 'g') FROM s11
$fn$;

-- ---------------------------------------------------------------------
-- Attribution provenance. allocationmethod already records how the WEIGHT
-- was derived; this records how the zone KEY was resolved, which is a
-- different question and the one that carries the risk.
--
--   NULL          county-coded event -- no zone was involved
--   'direct'      zone number found in the NWS file and NOAA's name agreed
--                 verbatim (or on an 8-char prefix)
--   'normalized'  same zone number, names agreed only after abbreviation
--                 expansion. Same confidence as 'direct': the evidence is
--                 an exact match, just on normalised text.
--   'renumbered'  zone number ABSENT from the file, but NOAA's name maps to
--                 exactly one zone in that state -- NWS renumbered the zone
--                 and kept the name. Weaker than the other two: it trusts
--                 the name alone, so it is labelled separately and can be
--                 excluded from an analysis that wants only direct evidence.
--
-- Nullable with no default, so existing rows and existing consumers are
-- unaffected.
-- ---------------------------------------------------------------------
ALTER TABLE storm_event_county
    ADD COLUMN IF NOT EXISTS zoneresolution VARCHAR(12);

DO $do$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint
                    WHERE conname = 'storm_event_county_zoneres_chk') THEN
        ALTER TABLE storm_event_county ADD CONSTRAINT storm_event_county_zoneres_chk
            CHECK (zoneresolution IS NULL
                   OR zoneresolution IN ('direct','normalized','renumbered'));
    END IF;
END $do$;

-- A zone-derived row must say how it was resolved, and an exact county row
-- must not pretend it was. Keeps the two provenance columns honest.
--
-- ON AN EXISTING DATABASE this constraint cannot simply be added: every
-- zone row already present predates the column and carries NULL, so the
-- CHECK would be violated the moment it is created. Those rows are
-- therefore DELETED first -- which is safe, and not a data loss, because
-- noaa_02_zone_bridge.sql deletes and rebuilds every allocationmethod
-- ='equal' row on each run anyway, and rebuild.sh always runs the loaders
-- after the migrations. On a blank database the DELETE matches nothing.
--
-- Deliberately guarded on the constraint not already existing, so a
-- re-run of this migration against a fully loaded database is a no-op
-- rather than a needless 577k-row delete.
DO $do$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint
                    WHERE conname = 'storm_event_county_res_agrees_chk') THEN

        DELETE FROM storm_event_county
         WHERE allocationmethod = 'equal' AND zoneresolution IS NULL;

        ALTER TABLE storm_event_county ADD CONSTRAINT storm_event_county_res_agrees_chk
            CHECK ((allocationmethod = 'exact' AND zoneresolution IS NULL)
                OR (allocationmethod = 'equal' AND zoneresolution IS NOT NULL));
    END IF;
END $do$;

CREATE INDEX IF NOT EXISTS storm_event_county_zoneres_idx
    ON storm_event_county (zoneresolution) WHERE zoneresolution IS NOT NULL;

COMMIT;
