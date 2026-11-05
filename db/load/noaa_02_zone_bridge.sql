-- =====================================================================
-- noaa_02_zone_bridge.sql -- county attribution for zone events
--
-- Populates zone_county_crosswalk from the NWS file, then builds
-- storm_event_county: the single county-grain access path.
--
-- ---------------------------------------------------------------------
-- THE VINTAGE PROBLEM, AND HOW FAR IT IS ACTUALLY SOLVED
-- ---------------------------------------------------------------------
-- The NWS file is a CURRENT snapshot. NWS redraws zone boundaries and
-- reuses zone numbers, so mapping a 1996 event through a 2026 file assumes
-- zone NM201 covered the same counties then.
--
-- VERIFIED (weather.gov/gis/ZoneCounty, checked): that page publishes only
-- TWO files -- bp18mr25.dbx (2025-03-18) and bp16ap26.dbx (2026-04-16).
-- There is no archive. Both are recent, so even loading both would only
-- date-correct 2025+ events; nothing there helps 1996-2024.
--
-- zone_county_crosswalk therefore holds ONE vintage: its PK is
-- (statecode, zone, fips) and a second file would UPDATE those rows, not
-- sit beside them. Supporting true per-event-date lookup needs
-- effective-dating -- PK (statecode, zone, fips, validfrom) plus validto,
-- with the bridge selecting the vintage covering each event's date. That
-- is a small change, deliberately NOT made yet: with no historical files
-- to load it would add machinery with nothing to put in it.
--
-- It is NOT, however, undetectable. The file carries the zone NAME, and
-- NOAA's own CZ_NAME travels with the event. If a zone number has been
-- redrawn or reassigned, the two names diverge. Measured over 1996-2026:
--
--     91.8%  names match exactly          -> attribute
--      3.6%  names match on prefix         -> attribute (NOAA abbreviates)
--      4.6%  names DISAGREE                -> QUARANTINE, do not attribute
--
-- So ~95% of zone events carry positive corroborating evidence that the
-- 2026 mapping still applies, and the ~5% that do not are held back rather
-- than silently mis-attributed. This is the same principle as the county
-- code<->name agreement check: a successful join is necessary but not
-- sufficient.
--
-- What remains unfixable: a zone whose boundary shifted while KEEPING its
-- name would pass this check and be attributed with the wrong county set.
-- Nothing in the available data can detect that. It is disclosed on every
-- zone-derived figure via allocationmethod='equal' + crosswalkvintage.
--
-- ---------------------------------------------------------------------
-- THREE TIERS OF ZONE RESOLUTION
-- ---------------------------------------------------------------------
-- The corroboration gate above was originally a single raw-text
-- comparison, which over-quarantined in two distinct ways. It is now
-- three tiers, each recorded in storm_event_county.zoneresolution so a
-- consumer can drop back to only the evidence it trusts:
--
--   'direct'      zone number found, NOAA's name agrees verbatim or on an
--                 8-char prefix. The original rule, unchanged.
--   'normalized'  zone number found, names agree after abbreviation
--                 expansion (etl.zone_name_key). NOAA writes 'S & SE
--                 GRAND', NWS writes 'South and Southeast Grand'. Same
--                 strength of evidence -- an exact match on normalised
--                 text -- just no longer defeated by notation.
--   'renumbered'  zone number ABSENT from the file, but the name maps to
--                 exactly ONE zone in that state. NWS renumbered the zone
--                 and kept the name. Weaker: the name is the only
--                 evidence, so it is labelled apart from the other two.
--
-- Rules that were measured and DELIBERATELY NOT adopted are documented in
-- migrations/006_zone_resolution.sql -- substring containment in
-- particular would rescue thousands more while silently mis-attributing
-- every zone split.
--
-- ---------------------------------------------------------------------
-- COMPLETE ACCOUNTING: EVERY EVENT IS EITHER ATTRIBUTED OR QUARANTINED
-- ---------------------------------------------------------------------
-- Marine events used to be neither. They cannot have a county -- open
-- water is not in any county -- so nothing was written for them, and they
-- were correct but INVISIBLE: an auditor reconciling storm_event against
-- storm_event_county found 51,373 events unaccounted for and no record
-- saying why. Absence of a row is not evidence of a decision.
--
-- They are now named by storm_event.ismarine (migration 007), a GENERATED
-- column, so the books close on a three-term identity:
--
--     attributed + quarantined + out_of_scope = every row in storm_event
--
-- and verify/noaa.sql test 21 asserts it.
--
-- The third term is COUNTED BY PREDICATE, NOT STORED. An earlier version
-- of this file wrote a MARINE_NO_COUNTY row into etl.reject_rows instead;
-- that was wrong and is retired. Marine-ness is a property of the event,
-- derivable from columns already on the row, so quarantining it stored
-- 78 MB of duplicated JSONB conveying nothing -- and growing ~3,000 rows
-- a year -- while making "no county by nature" the largest entry in a
-- table that is supposed to mean "something went wrong". Scope belongs on
-- the fact; failure belongs in the quarantine. See migration 007.
-- =====================================================================

BEGIN;

-- ---------------------------------------------------------------------
-- STEP 0 -- make THIS file independently idempotent.
--
-- noaa_01_facts.sql clears all NOAA rejects, so a full rebuild is already
-- clean. But this file is also run on its own when the crosswalk file or
-- a resolution rule changes, and both of these are append-only structures
-- that would otherwise keep stale verdicts:
--
--   * reject rows for the three codes this file owns -- an event rescued
--     by a new rule would stay quarantined forever alongside its new
--     bridge row, reported as both attributed and rejected.
--   * zone-derived bridge rows -- ON CONFLICT DO UPDATE refreshes a row
--     that is proposed again, but cannot remove one that should no longer
--     exist (a zone that lost a county, or an event a tightened rule now
--     rejects). Only a delete can.
--
-- Keyed on allocationmethod='equal', not on zoneresolution, so it also
-- catches rows written before 006 added the provenance column.
-- ---------------------------------------------------------------------
DELETE FROM etl.unattributed
 WHERE sourcesystem = 'NOAA'
   AND reasoncode IN ('ZONE_UNMAPPED','ZONE_NAME_MISMATCH',
                      -- retired by migration 007: marine is SCOPE, not a
                      -- failure, and lives in storm_event.ismarine. Still
                      -- deleted here so a database built under the old
                      -- design is cleaned up by a plain loader re-run.
                      'MARINE_NO_COUNTY');

-- Same codes in the OLD shared table. Migration 012 moved them to
-- etl.unattributed, but a database that ran an older loader after that
-- migration could still hold them here; clearing both keeps a plain
-- re-run sufficient to converge, with no ordering requirement.
DELETE FROM etl.reject_rows
 WHERE sourcesystem = 'NOAA'
   AND reasoncode IN ('ZONE_UNMAPPED','ZONE_NAME_MISMATCH','MARINE_NO_COUNTY');

DELETE FROM storm_event_county WHERE allocationmethod = 'equal';

-- ---------------------------------------------------------------------
-- STEP 1 -- curate the crosswalk.
-- Rows whose FIPS is not in `county` are dropped here: all 57 are
-- territories/FAS (FM, MH, PW, MP, AS, VI, GU) that have no county rows
-- at all -- the documented territory scope gap, not a new failure.
-- ---------------------------------------------------------------------
-- GROUP BY is required, not cosmetic: a zone made of several disjoint
-- polygons gets ONE ROW PER POLYGON in the source, identical except for
-- the centroid lat/lon. 27 (state, zone, fips) triples repeat that way
-- (e.g. FL011/Jackson twice), and without collapsing them the single
-- INSERT proposes the same key twice -- "ON CONFLICT DO UPDATE command
-- cannot affect row a second time". Centroids are not loaded, so the
-- duplicates carry no information we keep.
INSERT INTO zone_county_crosswalk (statecode, zone, fips, zonename, crosswalkvintage)
SELECT btrim(z.state),
       LPAD(btrim(z.zone), 3, '0'),
       LPAD(btrim(z.fips), 5, '0'),
       min(btrim(z.name)),
       -- Parsed from the filename stamp (bp16ap26 = 16 Apr 2026). Passed
       -- in by rebuild.sh so re-downloading a newer file updates it.
       COALESCE(NULLIF(current_setting('dip.zone_vintage', true), ''), '2026-04-16')::date
FROM raw.nws_zone_county z
JOIN state  s ON s.statecode = btrim(z.state)
JOIN county c ON c.fips      = LPAD(btrim(z.fips), 5, '0')
GROUP BY btrim(z.state), LPAD(btrim(z.zone), 3, '0'), LPAD(btrim(z.fips), 5, '0')
ON CONFLICT (statecode, zone, fips) DO UPDATE
    SET zonename         = EXCLUDED.zonename,
        crosswalkvintage = EXCLUDED.crosswalkvintage;

-- ---------------------------------------------------------------------
-- STEP 2 -- county-coded events: one row, weight 1.0, no modelling.
-- These go through the bridge too, so callers have exactly ONE county
-- access path and cannot forget the allocation for the zone rows.
-- ---------------------------------------------------------------------
INSERT INTO storm_event_county (eventid, fips, allocation, allocationmethod, zoneresolution)
SELECT e.eventid, e.fips, 1.0, 'exact', NULL
FROM storm_event e
WHERE e.sourcecztype = 'C' AND e.fips IS NOT NULL
ON CONFLICT (eventid, fips) DO UPDATE
    SET allocation = EXCLUDED.allocation, allocationmethod = EXCLUDED.allocationmethod,
        -- explicit: an 'exact' row must not keep a stale zone provenance
        zoneresolution = NULL;

-- ---------------------------------------------------------------------
-- STEP 3 -- materialise the two sides of the name comparison ONCE.
--
-- etl.zone_name_key() is a CTE-chained SQL function, so Postgres cannot
-- inline it: calling it inside a join predicate over ~730k zone events
-- evaluates it per row per candidate and takes minutes. Precomputing both
-- sides into indexed temp tables turns every tier below into a plain
-- equijoin on text.
-- ---------------------------------------------------------------------
-- _zone_key: one row per zone, carrying only the county count that the
-- 1/N allocation needs. It deliberately holds NO name -- see _zone_name.
CREATE TEMP TABLE _zone_key ON COMMIT DROP AS
SELECT statecode,
       zone,
       count(*) AS n_counties
FROM zone_county_crosswalk
GROUP BY statecode, zone;

CREATE INDEX ON _zone_key (statecode, zone);
ANALYZE _zone_key;

-- ---------------------------------------------------------------------
-- _zone_name: one row per zone per DISTINCT name it is written under.
--
-- WHY THIS IS NOT min(zonename).
--
-- zone_county_crosswalk stores the zone's name once per overlapped
-- county, so a zone with N counties holds N copies of its own name. The
-- previous code collapsed them with min(), i.e. it picked the
-- alphabetically smallest spelling and compared against that one.
--
-- When the copies DISAGREE, min() picks by alphabet rather than by
-- evidence -- and in the NWS source they do disagree, twice:
--
--   CO 065  'Saguache ...' / 'Saquache ...'        (lines 3857-3858)
--   CO 072  'Sangre de Cristo' / '... Christo'     (line 3879, vs 23 OK)
--
-- For CO 072, min() selects the MISSPELLED variant as the zone's key
-- ('Ch' < 'Cr'). All 270 of its events still matched, but only because
-- tier A also accepts an 8-character prefix and the typo falls at
-- character 20. Had it fallen inside the first 8, tier A would have
-- failed for the entire zone and every one of those events would have
-- been quarantined as ZONE_NAME_MISMATCH -- with no error raised, just
-- a smaller number. Correctness rested on where in the string a federal
-- typo happened to land.
--
-- Keeping every distinct spelling and accepting a match against ANY of
-- them removes the choice instead of making it better. This is strictly
-- more permissive than the old rule, so it can only ever recover events,
-- never lose them.
--
-- Cost is negligible: 4,039 zones produce 4,041 rows, because exactly
-- two zones in the current file carry more than one spelling.
-- ---------------------------------------------------------------------
CREATE TEMP TABLE _zone_name ON COMMIT DROP AS
SELECT DISTINCT
       statecode,
       zone,
       -- raw key: byte-for-byte the comparison tier A always made,
       -- now evaluated per spelling rather than per zone
       upper(regexp_replace(zonename, '[^A-Za-z0-9]', '', 'g')) AS raw_key,
       etl.zone_name_key(zonename)                              AS norm_key
FROM zone_county_crosswalk;

CREATE INDEX ON _zone_name (statecode, zone);
CREATE INDEX ON _zone_name (statecode, norm_key);
ANALYZE _zone_name;

CREATE TEMP TABLE _zone_ev ON COMMIT DROP AS
SELECT e.eventid,
       left(e.sourcezone, 2)  AS statecode,
       right(e.sourcezone, 3) AS zone,
       upper(regexp_replace(COALESCE(r.cz_name,''), '[^A-Za-z0-9]', '', 'g')) AS raw_key,
       etl.zone_name_key(r.cz_name)                                           AS norm_key
FROM storm_event e
JOIN raw.storm_events r ON r.event_id = e.eventid
WHERE e.sourcecztype = 'Z' AND e.sourcezone IS NOT NULL;

CREATE INDEX ON _zone_ev (eventid);
CREATE INDEX ON _zone_ev (statecode, zone);
ANALYZE _zone_ev;

-- ---------------------------------------------------------------------
-- STEP 4 -- TIER A 'direct': zone number found, raw names agree.
--
-- The original rule, unchanged: exact match, or an 8-char prefix because
-- NOAA truncates long names. Fan out EQUALLY (1/N) across the counties
-- the zone overlaps.
--
-- Equal weighting is a deliberate MVP simplification. It asserts a
-- blizzard affected a rural and an urban county in the same zone equally,
-- which is wrong for damage and casualties (both concentrate where people
-- are). Area- or population-weighting would be more faithful; the
-- allocation column exists so that can be swapped without touching any
-- consumer. See docs/data_integration_challenges.md.
-- ---------------------------------------------------------------------
INSERT INTO storm_event_county (eventid, fips, allocation, allocationmethod, zoneresolution)
SELECT v.eventid, x.fips, 1.0 / k.n_counties, 'equal', 'direct'
FROM _zone_ev v
JOIN _zone_key k ON k.statecode = v.statecode AND k.zone = v.zone
JOIN zone_county_crosswalk x ON x.statecode = k.statecode AND x.zone = k.zone
-- match against ANY spelling the file gives this zone, not one chosen
-- for it by min() -- see _zone_name above
WHERE EXISTS (SELECT 1 FROM _zone_name n
               WHERE n.statecode = v.statecode AND n.zone = v.zone
                 AND (v.raw_key = n.raw_key
                   OR left(v.raw_key, 8) = left(n.raw_key, 8)))
ON CONFLICT (eventid, fips) DO UPDATE
    SET allocation = EXCLUDED.allocation, allocationmethod = EXCLUDED.allocationmethod,
        zoneresolution = EXCLUDED.zoneresolution;

-- ---------------------------------------------------------------------
-- STEP 5 -- TIER B 'normalized': same zone number, names agree only once
-- the abbreviations are expanded.
--
--   NOAA  S & SE GRAND / W CENTRAL & SW BOULDER / GILPIN / ...
--   NWS   South and Southeast Grand/West Central and Southwest Boulder/...
--
-- EXACT match on normalised text -- no prefix, no containment. See
-- migrations/006_zone_resolution.sql for why the looser variants were
-- measured and rejected.
--
-- NOT EXISTS, not ON CONFLICT: an event already attributed by tier A must
-- keep its stronger label rather than be relabelled by this weaker pass.
-- ---------------------------------------------------------------------
INSERT INTO storm_event_county (eventid, fips, allocation, allocationmethod, zoneresolution)
SELECT v.eventid, x.fips, 1.0 / k.n_counties, 'equal', 'normalized'
FROM _zone_ev v
JOIN _zone_key k ON k.statecode = v.statecode AND k.zone = v.zone
JOIN zone_county_crosswalk x ON x.statecode = k.statecode AND x.zone = k.zone
WHERE EXISTS (SELECT 1 FROM _zone_name n
               WHERE n.statecode = v.statecode AND n.zone = v.zone
                 AND v.norm_key = n.norm_key)
  AND NOT EXISTS (SELECT 1 FROM storm_event_county b WHERE b.eventid = v.eventid)
ON CONFLICT (eventid, fips) DO NOTHING;

-- ---------------------------------------------------------------------
-- STEP 6 -- TIER C 'renumbered': the zone NUMBER is not in the file at
-- all, but the NAME identifies exactly one zone in that state.
--
-- This is NWS renumbering a zone while keeping its name. The number is
-- worthless, the name is the evidence, so the event is re-keyed onto the
-- zone that carries that name today.
--
-- THE UNIQUENESS GUARD (= 1, not >= 1) IS THE WHOLE SAFETY ARGUMENT.
-- If a name matches two zones there is no way to choose, and guessing is
-- exactly the silent mis-resolution this codebase refuses elsewhere. Two
-- such names exist in the current file -- ID 'Caribou Range' (zones 063
-- and 075) and PA 'Bucks' (105 and 106), both genuine NWS splits sharing
-- a name verbatim -- and both are excluded here rather than guessed at.
--
-- Note this collision is a property of the SOURCE, not of normalisation:
-- both pairs are already identical before etl.zone_name_key() touches
-- them, and normalisation was verified to collapse no other pair.
-- ---------------------------------------------------------------------
-- The unique-name map, materialised. Expressed as a correlated
-- "= 1" subquery this is 730k index probes and takes >10 minutes; as a
-- HAVING count(*) = 1 aggregate over ~4,000 zones it is instant, and the
-- uniqueness guarantee is identical -- a name only enters this table when
-- exactly one zone in the state carries it.
--
-- Built from _zone_name, so a zone written under two spellings is
-- reachable by either. The uniqueness guard counts DISTINCT ZONES, not
-- rows: two spellings of the SAME zone must not look like a collision,
-- and two different zones sharing a name must still be excluded. With
-- count(*) over per-spelling rows both cases would be read wrong.
CREATE TEMP TABLE _zone_by_name ON COMMIT DROP AS
SELECT n.statecode, n.norm_key,
       min(n.zone)        AS zone,
       min(k.n_counties)  AS n_counties
FROM _zone_name n
JOIN _zone_key k ON k.statecode = n.statecode AND k.zone = n.zone
GROUP BY n.statecode, n.norm_key
HAVING count(DISTINCT n.zone) = 1;

CREATE INDEX ON _zone_by_name (statecode, norm_key);
ANALYZE _zone_by_name;

INSERT INTO storm_event_county (eventid, fips, allocation, allocationmethod, zoneresolution)
SELECT v.eventid, x.fips, 1.0 / m.n_counties, 'equal', 'renumbered'
FROM _zone_ev v
JOIN _zone_by_name m ON m.statecode = v.statecode AND m.norm_key = v.norm_key
JOIN zone_county_crosswalk x ON x.statecode = m.statecode AND x.zone = m.zone
-- the zone number really is absent -- do not steal events from tier A/B
WHERE NOT EXISTS (SELECT 1 FROM _zone_key k
                   WHERE k.statecode = v.statecode AND k.zone = v.zone)
  AND NOT EXISTS (SELECT 1 FROM storm_event_county b WHERE b.eventid = v.eventid)
ON CONFLICT (eventid, fips) DO NOTHING;

-- ---------------------------------------------------------------------
-- STEP 7 -- record the zone events that could NOT be attributed.
--
-- These are ATTRIBUTION failures, not load failures: the event itself is
-- in storm_event with FIPS NULL, and counts in every aggregate that does
-- not need geography. So they go to etl.unattributed, NOT reject_rows
-- (migration 012) -- the grain distinction now lives in the schema
-- instead of in an allowlist inside verify test 1.
--
-- attribute='county': what is unresolved is which counties the zone
-- covers. Nothing else about the event is in doubt.
--
--   ZONE_UNMAPPED        zone key absent from the current NWS file AND the
--                        name did not uniquely identify a successor zone
--   ZONE_NAME_MISMATCH   zone key present, but NOAA's name disagrees with
--                        the file's even after normalisation -- evidence
--                        the number was redrawn or reused, so the county
--                        set cannot be trusted
--
-- Marine events never reach here: _zone_ev requires sourcezone IS NOT
-- NULL, which excludes them by construction.
-- ---------------------------------------------------------------------
INSERT INTO etl.unattributed (sourcesystem, sourcekey, attribute, reasoncode, rawpayload)
SELECT 'NOAA', v.eventid::text, 'county',
       CASE WHEN k.statecode IS NULL THEN 'ZONE_UNMAPPED' ELSE 'ZONE_NAME_MISMATCH' END,
       to_jsonb(r)
FROM _zone_ev v
JOIN raw.storm_events r ON r.event_id = v.eventid
LEFT JOIN _zone_key k ON k.statecode = v.statecode AND k.zone = v.zone
WHERE NOT EXISTS (SELECT 1 FROM storm_event_county b WHERE b.eventid = v.eventid)
ON CONFLICT (sourcesystem, sourcekey, reasoncode) DO NOTHING;

COMMIT;

ANALYZE zone_county_crosswalk;
ANALYZE storm_event_county;
