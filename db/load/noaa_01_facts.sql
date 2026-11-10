-- =====================================================================
-- noaa_01_facts.sql -- raw.storm_events -> event_type / storm_episode /
--                      storm_event, with quarantine
--
-- Idempotent: upserts on the natural keys (episode_id, event_id).
--
-- FOUR-TIER county resolution for CZ_TYPE='C'. A resolution-success check
-- alone is NOT sufficient -- NOAA sometimes puts a forecast-ZONE number in
-- cz_fips on a row labelled 'C', and that number can collide with a real
-- county FIPS. It then resolves perfectly, to the wrong county -- e.g.
-- Oklahoma's 40025 is labelled OKLAHOMA but resolves to Cimarron County
-- (pop. 3,000). Measured over 1996-2026 this affects FOUR states, and
-- Georgia is the worst: GA 58 events / 47 counties, OK 28 / 14, IL 1, VA 1.
-- Alaska adds 85 more whose codes resolve to nothing at all.
--
--   Tier 0  resolve NOAA's state code to canonical (PR 99 -> 72 etc.)
--   Tier 1  LPAD both parts, concatenate            -> raw5
--   Tier 2  resolve through the crosswalk           -> COALESCE(canon, raw5)
--   Tier 3  cz_name must AGREE with county.countyname
--   Tier 4  on disagreement, look the name up within the same state;
--           accept ONLY an unambiguous single match, tagged fipssource
--           = 'name' so it is never mistaken for a code-derived match
--   else    quarantine with a reason code -- never force-matched
--
-- SCALE NOTE. The verdict is computed ONCE into a temp table and shared
-- by the fact insert and the quarantine insert. Two things this buys:
-- the resolution logic exists in exactly one place (it used to be written
-- twice, which is a correctness hazard), and the per-row correlated
-- lookups are replaced by hash joins against small precomputed tables --
-- necessary at ~1.9M events across 31 years.
-- =====================================================================

BEGIN;

-- ---------------------------------------------------------------------
-- STEP 0 -- clear this source's quarantine before rebuilding it.
-- reject_rows is DERIVED, like every other table downstream of raw: it
-- must reflect the CURRENT loader, not the union of every loader that has
-- ever run. Without this, an event that used to fail and now succeeds
-- keeps its stale reject row and the quarantine over-reports for ever --
-- which is exactly what happened when the Puerto Rico state crosswalk
-- turned 5,194 UNMAPPED_FIPS rows into successful loads.
-- ---------------------------------------------------------------------
DELETE FROM etl.reject_rows  WHERE sourcesystem = 'NOAA';
DELETE FROM etl.unattributed WHERE sourcesystem = 'NOAA';

-- ---------------------------------------------------------------------
-- STEP 1 -- event_type: auto-register labels missing from the seed.
-- Events are real; a taxonomy gap must not drop them. 'Unclassified' is
-- an alarm, and verify/noaa.sql fails while any exist.
-- ---------------------------------------------------------------------
INSERT INTO event_type (noaalabel, normalizedcategory)
SELECT DISTINCT btrim(r.event_type), 'Unclassified'
FROM raw.storm_events r
WHERE btrim(COALESCE(r.event_type,'')) <> ''
ON CONFLICT (noaalabel) DO NOTHING;

-- ---------------------------------------------------------------------
-- STEP 2 -- storm_episode. Narrative verified constant within an episode.
-- ---------------------------------------------------------------------
INSERT INTO storm_episode (episodeid, episodenarrative)
SELECT r.episode_id, max(NULLIF(btrim(r.episode_narrative), ''))
FROM raw.storm_events r
WHERE r.episode_id IS NOT NULL
GROUP BY r.episode_id
ON CONFLICT (episodeid) DO UPDATE
    SET episodenarrative = EXCLUDED.episodenarrative;

-- ---------------------------------------------------------------------
-- STEP 3 -- precomputed lookups (small: ~3.2k counties, ~6.5k keys)
-- ---------------------------------------------------------------------
CREATE TEMP TABLE _county_keys ON COMMIT DROP AS
SELECT c.fips, s.statefips, etl.county_name_keys(c.countyname) AS keys
FROM county c JOIN state s ON s.statecode = c.statecode;
CREATE INDEX ON _county_keys (fips);

-- Name -> FIPS, but ONLY where the name is unambiguous within its state.
-- A key claimed by two counties is dropped, so Tier 4 can never guess.
CREATE TEMP TABLE _name_lookup ON COMMIT DROP AS
SELECT statefips, key, min(fips) AS fips
FROM (
    SELECT DISTINCT ck.statefips, k.key, ck.fips
    FROM _county_keys ck, unnest(ck.keys) AS k(key)
) d
GROUP BY statefips, key
HAVING count(DISTINCT fips) = 1;
CREATE INDEX ON _name_lookup (statefips, key);

-- ---------------------------------------------------------------------
-- STEP 4 -- resolve every raw row exactly once
-- ---------------------------------------------------------------------
CREATE TEMP TABLE _resolved ON COMMIT DROP AS
WITH parsed AS (
    SELECT
        r.event_id,
        r.episode_id,
        btrim(r.event_type)                  AS label,
        upper(btrim(COALESCE(r.cz_type,''))) AS cztype,
        -- GUARDRAIL: state_fips is an INT, so states 01-09 have already
        -- lost their leading zero. Without LPAD they build a 4-digit code
        -- and silently fail to resolve.
        -- Canonical state FIPS. NOAA numbers territories its own way
        -- (PR=99, VI=96, AS=97, GU=98); resolve through the crosswalk with
        -- the identity default, exactly like countyfipscrosswalk. Without
        -- this, every PR lookup keyed on the state misses and 5,194 real
        -- events quarantine as UNMAPPED_FIPS.
        COALESCE(ns.statefips, LPAD(r.state_fips::text, 2, '0')) AS statefips,
        -- raw5 deliberately keeps NOAA's ORIGINAL state code, not the
        -- canonical one. For PR that means '99011', which resolves to no
        -- county -- and that is correct: NOAA's cz_fips for PR is an
        -- internal pseudo-zone number, so rebuilding it as '72011' would
        -- produce a real municipio that is simply the WRONG one. Exactly
        -- the Oklahoma silent-mis-resolution failure. The canonical state
        -- is used only for the NAME lookup, which is evidence-based.
        LPAD(r.state_fips::text, 2, '0') || LPAD(r.cz_fips::text, 3, '0') AS raw5,
        etl.county_name_keys(btrim(COALESCE(r.cz_name,''))) AS namekeys,
        -- Zone key in the NWS file's STATE_ZONE form ('NM201'), so the
        -- curated layer can reach the zone crosswalk without touching raw.
        -- NULL for marine pseudo-states (GULF OF MEXICO etc.) -- no
        -- zone-county file covers them, so nothing usable is lost.
        (SELECT s2.statecode FROM state s2
          WHERE s2.statefips = COALESCE(ns.statefips, LPAD(r.state_fips::text,2,'0')))
          || LPAD(r.cz_fips::text,3,'0')                     AS zonekey,
        -- Build timestamps from the INTEGER parts, not begin_date_time:
        -- the text column carries a 2-digit year ('29-OCT-96'), ambiguous
        -- across 1996-2026. Verified identical on all 1996 rows.
        to_timestamp(r.begin_yearmonth::text || LPAD(r.begin_day::text,2,'0')
                     || LPAD(r.begin_time::text,4,'0'), 'YYYYMMDDHH24MI')::timestamp AS begindt,
        CASE WHEN r.end_yearmonth IS NOT NULL AND r.end_day IS NOT NULL AND r.end_time IS NOT NULL
             THEN to_timestamp(r.end_yearmonth::text || LPAD(r.end_day::text,2,'0')
                     || LPAD(r.end_time::text,4,'0'), 'YYYYMMDDHH24MI')::timestamp END AS enddt,
        -- NOAA writes 'CST' in older files and 'CST-6' in newer ones.
        NULLIF(regexp_replace(COALESCE(r.cz_timezone,''), '-?[0-9]+$', ''), '') AS tz,
        COALESCE(r.injuries_direct,0)   AS inj_d,
        COALESCE(r.injuries_indirect,0) AS inj_i,
        COALESCE(r.deaths_direct,0)     AS dth_d,
        COALESCE(r.deaths_indirect,0)   AS dth_i,
        -- DAMAGE: '' -> NULL (not recorded) but '0' -> 0 (recorded zero).
        -- Anything outside the numeric+suffix shape stays NULL here and is
        -- quarantined in STEP 6 rather than silently coerced.
        CASE WHEN btrim(COALESCE(r.damage_property,'')) = '' THEN NULL
             WHEN btrim(r.damage_property) ~ '^[0-9]*\.?[0-9]+$'
                  THEN round(btrim(r.damage_property)::numeric)::bigint
             WHEN btrim(r.damage_property) ~ '^[0-9]*\.?[0-9]+[Kk]$'
                  THEN round(left(btrim(r.damage_property), -1)::numeric * 1e3)::bigint
             WHEN btrim(r.damage_property) ~ '^[0-9]*\.?[0-9]+[Mm]$'
                  THEN round(left(btrim(r.damage_property), -1)::numeric * 1e6)::bigint
             WHEN btrim(r.damage_property) ~ '^[0-9]*\.?[0-9]+[Bb]$'
                  THEN round(left(btrim(r.damage_property), -1)::numeric * 1e9)::bigint
             ELSE NULL END AS prop_usd,
        CASE WHEN btrim(COALESCE(r.damage_crops,'')) = '' THEN NULL
             WHEN btrim(r.damage_crops) ~ '^[0-9]*\.?[0-9]+$'
                  THEN round(btrim(r.damage_crops)::numeric)::bigint
             WHEN btrim(r.damage_crops) ~ '^[0-9]*\.?[0-9]+[Kk]$'
                  THEN round(left(btrim(r.damage_crops), -1)::numeric * 1e3)::bigint
             WHEN btrim(r.damage_crops) ~ '^[0-9]*\.?[0-9]+[Mm]$'
                  THEN round(left(btrim(r.damage_crops), -1)::numeric * 1e6)::bigint
             WHEN btrim(r.damage_crops) ~ '^[0-9]*\.?[0-9]+[Bb]$'
                  THEN round(left(btrim(r.damage_crops), -1)::numeric * 1e9)::bigint
             ELSE NULL END AS crop_usd,
        r.magnitude,
        NULLIF(btrim(COALESCE(r.magnitude_type,'')),'') AS magtype,
        NULLIF(btrim(COALESCE(r.tor_f_scale,'')),'')    AS torf,
        NULLIF(btrim(COALESCE(r.flood_cause,'')),'')    AS floodcause,
        r.begin_lat, r.begin_lon,
        NULLIF(btrim(COALESCE(r.event_narrative,'')),'') AS evnarr
    FROM raw.storm_events r
    LEFT JOIN noaa_state_crosswalk ns
           ON ns.noaastatefips = LPAD(r.state_fips::text, 2, '0')
),
resolved AS (
    SELECT p.*, COALESCE(x.canonicalfips, p.raw5) AS canon
    FROM parsed p
    LEFT JOIN countyfipscrosswalk x ON x.rawfips = p.raw5
)
SELECT
    rz.*,
    ck.fips AS code_fips,
    nm.fips AS name_fips,
    CASE
        -- 'Z' forecast zone and 'M' marine zone: real events, no county.
        WHEN rz.cztype IN ('Z','M')                     THEN 'nocounty'
        WHEN rz.cztype <> 'C'                           THEN 'unmapped'
        WHEN ck.fips IS NULL AND nm.fips IS NOT NULL    THEN 'name'
        WHEN ck.fips IS NULL                            THEN 'unmapped'
        WHEN rz.namekeys && ck.keys                     THEN 'code'
        WHEN nm.fips IS NOT NULL                        THEN 'name'
        ELSE 'mismatch'
    END AS verdict
FROM resolved rz
LEFT JOIN _county_keys ck ON ck.fips = rz.canon
LEFT JOIN LATERAL (
    -- unambiguous name match inside the SAME state; NULL if 0 or 2+
    SELECT CASE WHEN count(DISTINCT nl.fips) = 1 THEN min(nl.fips) END AS fips
    FROM unnest(rz.namekeys) AS k(key)
    JOIN _name_lookup nl ON nl.statefips = rz.statefips AND nl.key = k.key
) nm ON TRUE;

CREATE INDEX ON _resolved (verdict);

-- ---------------------------------------------------------------------
-- STEP 5 -- storm_event
-- ---------------------------------------------------------------------
INSERT INTO storm_event (
    eventid, episodeid, fips, eventtypeid, begindatetime, enddatetime, cztimezone,
    injuriesdirect, injuriesindirect, deathsdirect, deathsindirect,
    propertydamageusd, cropdamageusd, magnitude, magnitudetype, torfscale,
    floodcause, sourcecztype, fipssource, sourcezone, beginlat, beginlon, eventnarrative
)
SELECT
    d.event_id, d.episode_id,
    CASE d.verdict WHEN 'code' THEN d.code_fips WHEN 'name' THEN d.name_fips END,
    et.eventtypeid,
    d.begindt, d.enddt, d.tz,
    d.inj_d, d.inj_i, d.dth_d, d.dth_i,
    d.prop_usd, d.crop_usd,
    d.magnitude, d.magtype, d.torf, d.floodcause,
    d.cztype,
    CASE d.verdict WHEN 'code' THEN 'code' WHEN 'name' THEN 'name' ELSE 'none' END,
    CASE WHEN d.cztype = 'Z' THEN d.zonekey END,
    d.begin_lat, d.begin_lon, d.evnarr
FROM _resolved d
JOIN event_type et ON et.noaalabel = d.label
WHERE d.verdict IN ('code','name','nocounty')
  AND d.begindt IS NOT NULL
ON CONFLICT (eventid) DO UPDATE SET
    episodeid         = EXCLUDED.episodeid,
    fips              = EXCLUDED.fips,
    eventtypeid       = EXCLUDED.eventtypeid,
    begindatetime     = EXCLUDED.begindatetime,
    enddatetime       = EXCLUDED.enddatetime,
    cztimezone        = EXCLUDED.cztimezone,
    injuriesdirect    = EXCLUDED.injuriesdirect,
    injuriesindirect  = EXCLUDED.injuriesindirect,
    deathsdirect      = EXCLUDED.deathsdirect,
    deathsindirect    = EXCLUDED.deathsindirect,
    propertydamageusd = EXCLUDED.propertydamageusd,
    cropdamageusd     = EXCLUDED.cropdamageusd,
    magnitude         = EXCLUDED.magnitude,
    magnitudetype     = EXCLUDED.magnitudetype,
    torfscale         = EXCLUDED.torfscale,
    floodcause        = EXCLUDED.floodcause,
    sourcecztype      = EXCLUDED.sourcecztype,
    fipssource        = EXCLUDED.fipssource,
    sourcezone        = EXCLUDED.sourcezone,
    beginlat          = EXCLUDED.beginlat,
    beginlon          = EXCLUDED.beginlon,
    eventnarrative    = EXCLUDED.eventnarrative;

-- ---------------------------------------------------------------------
-- STEP 6 -- quarantine. Never silently dropped, never force-matched.
--
-- TWO TABLES, because these are failures at two different grains
-- (migration 012). The test is simply: is the event in storm_event?
--
-- etl.reject_rows -- the event did NOT load. Absent from storm_event.
--
--   UNMAPPED_FIPS       the built code is not a county and no unambiguous
--                       name match exists (PR 99xxx pseudo-zones, AK
--                       zone-as-C rows with slash-joined multi-zone names)
--   NAME_CODE_MISMATCH  the code resolves to a REAL county, but cz_name
--                       names a different one, and the name is ambiguous
--
-- etl.unattributed -- the event DID load; one attribute is NULL.
--
--   UNPARSEABLE_DAMAGE  a damage string outside the numeric+K/M/B shape.
--                       The event is in storm_event with its date, type
--                       and narrative intact -- only the damage columns
--                       are NULL, so attribute='damage'. Calling this a
--                       "reject" claimed 50 events were missing that
--                       were not: 48 of them are attributed to counties.
-- ---------------------------------------------------------------------
INSERT INTO etl.reject_rows (sourcesystem, sourcekey, reasoncode, rawpayload)
SELECT 'NOAA', d.event_id::text,
       CASE d.verdict WHEN 'unmapped' THEN 'UNMAPPED_FIPS' ELSE 'NAME_CODE_MISMATCH' END,
       to_jsonb(r)
FROM _resolved d
JOIN raw.storm_events r ON r.event_id = d.event_id
WHERE d.verdict IN ('unmapped','mismatch')
ON CONFLICT (sourcesystem, sourcekey, reasoncode) DO NOTHING;

INSERT INTO etl.unattributed (sourcesystem, sourcekey, attribute, reasoncode, rawpayload)
SELECT 'NOAA', r.event_id::text, 'damage', 'UNPARSEABLE_DAMAGE', to_jsonb(r)
FROM raw.storm_events r
WHERE (btrim(COALESCE(r.damage_property,'')) <> ''
       AND btrim(r.damage_property) !~ '^[0-9]*\.?[0-9]+[KkMmBb]?$')
   OR (btrim(COALESCE(r.damage_crops,'')) <> ''
       AND btrim(r.damage_crops)    !~ '^[0-9]*\.?[0-9]+[KkMmBb]?$')
ON CONFLICT (sourcesystem, sourcekey, reasoncode) DO NOTHING;

-- ---------------------------------------------------------------------
-- NOT HANDLED HERE, DELIBERATELY -- withdrawn events.
--
-- NOAA reissues a year file under a later cYYYYMMDD stamp, and a reissue
-- could in principle WITHDRAW an event (reclassified, merged, or found
-- spurious). raw.storm_events would drop it -- rebuild.sh does
-- DELETE FROM raw.storm_events WHERE year = $yr before each COPY -- but
-- STEP 5 would not, because ON CONFLICT (eventid) DO UPDATE only visits
-- eventids present in the incoming file. The stale curated row would
-- survive as an orphan with no raw backing.
--
-- An anti-join delete here would close that. It is NOT added, on purpose:
-- there is no evidence NOAA actually does this. The archive ships one
-- file per year, so there is no second vintage of a year to diff against,
-- and the orphan count measures 0. Writing a fix for an unobserved
-- failure buys nothing and has to be reasoned about forever after.
--
-- Instead the condition is MEASURED: verify/noaa.sql test 1d asserts
-- curated_events_not_in_raw = 0 on every run. If NOAA ever withdraws an
-- event, that test fails loudly and the decision gets made with evidence
-- in hand. Detect first; fix when the problem is real.
--
-- Note the ADJACENT case, which IS already covered: a reissue that
-- changes an event's cz_name/cz_fips so the verdict flips to 'unmapped'
-- leaves a stale curated row that an anti-join would NOT catch either,
-- since the event is still in raw. Verify test 1b catches that one.
-- ---------------------------------------------------------------------

COMMIT;

ANALYZE storm_event;
ANALYZE storm_episode;
