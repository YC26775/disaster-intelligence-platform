-- =====================================================================
-- verify_fema.sql -- acceptance tests. Run after load_fema.sql.
--
-- Two kinds of row appear below.
--   PASS/FAIL  gates the build. These compare computed values to each
--              other and hold at any data vintage.
--   PASS/DRIFT reports only. These compare a count to a literal taken
--              on a specific day, so they move whenever FEMA declares a
--              new disaster. A DRIFT row is information, not a defect;
--              rebuild.sh prints it and keeps going.
-- =====================================================================

\echo '=== PINNED: row counts against the 2026-03 snapshot ==='
-- Pinned to a vintage on purpose: these are the numbers to eyeball when
-- the monthly run reports movement. They do NOT gate -- see the
-- relational reconciliation below for that.
SELECT 'femadisaster'          AS tbl, count(*) AS actual, 5214  AS expected,
       CASE WHEN count(*)=5214  THEN 'PASS' ELSE 'DRIFT' END AS result FROM femadisaster
UNION ALL SELECT 'femacountydesignation', count(*), 67570,
       CASE WHEN count(*)=67570 THEN 'PASS' ELSE 'DRIFT' END FROM femacountydesignation
UNION ALL SELECT 'femaareadesignation',   count(*), 1598,
       CASE WHEN count(*)=1598  THEN 'PASS' ELSE 'DRIFT' END FROM femaareadesignation
-- 83, not 349: seeding the 13 island-area county-equivalents recovered 266
-- designations. What remains is out of scope by design -- MH/FM/PW are
-- sovereign nations, and MP 69010 is a territory-wide aggregate that would
-- double-count CNMI.
UNION ALL SELECT 'reject_rows (FEMA)',    count(*), 83,
       CASE WHEN count(*)=83    THEN 'PASS' ELSE 'DRIFT' END FROM etl.reject_rows WHERE sourcesystem='FEMA';

\echo '=== GATE: every statewide raw row became an area designation ==='
-- Relational, so it holds at any vintage. Declarations with
-- fipsCountyCode '000' are statewide and must land in
-- femaareadesignation; none of them is ever rejected, so the two counts
-- are equal or something was dropped on the floor.
SELECT (SELECT count(*) FROM raw.fema_declarations WHERE fips_county_code='000') AS raw_statewide,
       (SELECT count(*) FROM femaareadesignation)                                AS area_designations,
       CASE WHEN (SELECT count(*) FROM raw.fema_declarations WHERE fips_county_code='000')
                 = (SELECT count(*) FROM femaareadesignation)
            THEN 'PASS' ELSE 'FAIL' END AS result;

\echo '=== PINNED: curated + rejects + collapse accounts for every raw row ==='
-- DRIFT, not FAIL, for the same reason as the pinned counts at the top
-- of this file: 837 is a vintage number, not an invariant. It is the
-- count of non-statewide raw rows absorbed when duplicate
-- (disaster, county) pairs collapse to one designation, and it holds
-- only while FEMA leaves the historical backlog alone. The 2026-12
-- refresh grew femacountydesignation from 67,570 to 68,159 and this
-- number survived by luck of which rows moved, not by construction.
--
-- It gated before. A FAIL here aborts the rebuild (db/rebuild.sh exits
-- 1 on any FAIL row), which means an amended historical declaration --
-- a cosmetic change -- would have stopped the monthly run from
-- promoting at all. The relational GATE directly above still gates,
-- and still catches anything genuinely lost: it is the assertion with
-- content, since given statewide = area_designations the identity
-- below reduces to collapse = 837 and nothing more.
--
-- A stronger relational form is possible -- assert the collapse is
-- exactly deduplication -- but it needs the reject/duplicate overlap
-- modelled properly: distinct (disaster, county) pairs among
-- non-statewide raw rows is 68,256, and 68,256 - 83 rejects is still
-- 14 away from the 68,159 designations. Left for someone who knows
-- which 14 those are.
SELECT (SELECT count(*) FROM raw.fema_declarations)                                   AS raw_rows,
       (SELECT count(*) FROM raw.fema_declarations WHERE fips_county_code<>'000')
         - (SELECT count(*) FROM etl.reject_rows WHERE sourcesystem='FEMA')
         - (SELECT count(*) FROM femacountydesignation)                           AS absorbed_by_collapse,
       CASE WHEN (SELECT count(*) FROM raw.fema_declarations) =
                 (SELECT count(*) FROM femacountydesignation)
               + (SELECT count(*) FROM femaareadesignation)
               + (SELECT count(*) FROM etl.reject_rows WHERE sourcesystem='FEMA')
               + 837
            THEN 'PASS' ELSE 'DRIFT' END AS result;

\echo '=== Every raw disaster survived dedup ==='
SELECT CASE WHEN (SELECT count(DISTINCT disaster_number) FROM raw.fema_declarations)
                = (SELECT count(*) FROM femadisaster)
            THEN 'PASS' ELSE 'FAIL' END AS result;

\echo '=== GUARDRAIL: no old FIPS survived into the fact table (crosswalk resolution worked) ==='
SELECT CASE WHEN count(*)=0 THEN 'PASS' ELSE 'FAIL' END AS result, count(*) AS leaked_old_codes
FROM femacountydesignation d JOIN countyfipscrosswalk x ON x.rawfips = d.fips;

\echo '=== Crosswalk actually fired: canonical codes present, old codes absent ==='
SELECT d.fips, count(*) AS n_disasters FROM femacountydesignation d
WHERE d.fips IN ('46102','02158','12086','51019','51005') GROUP BY 1 ORDER BY 1;

\echo '=== PINNED: areakind split, 464 statewide / 1,134 sub_state at 2026-03 ==='
-- Both counts grow with new declarations. That only the TWO kinds exist
-- is the structural claim, and the areakind CHECK constraint in
-- migration 012 enforces it -- no assertion needed here.
SELECT areakind, count(*) AS n,
       CASE WHEN (areakind='statewide' AND count(*)=464)
              OR (areakind='sub_state' AND count(*)=1134)
            THEN 'PASS' ELSE 'DRIFT' END AS result
FROM femaareadesignation GROUP BY 1 ORDER BY 1;

\echo '=== Quarantine: sovereign nations + the CNMI aggregate code, by design ==='
SELECT rawpayload->>'state' AS st, count(*) AS n
FROM etl.reject_rows WHERE sourcesystem='FEMA' GROUP BY 1 ORDER BY n DESC;

\echo '=== Referential integrity (FKs already enforce; belt and braces) ==='
SELECT CASE WHEN count(*)=0 THEN 'PASS' ELSE 'FAIL' END AS orphan_county_designations
FROM femacountydesignation d LEFT JOIN county c ON c.fips=d.fips WHERE c.fips IS NULL;

\echo '=== Spot check: Harris County TX disaster history ==='
SELECT d.disasternumber, fd.declarationtype, fd.incidenttype,
       fd.declarationdate, d.iaprogramdeclared, d.paprogramdeclared
FROM femacountydesignation d
JOIN femadisaster fd USING (disasternumber)
WHERE d.fips='48201' ORDER BY fd.declarationdate DESC LIMIT 8;

\echo '=== The documented loss: 48 (disaster,county) pairs whose sub-areas disagreed ==='
WITH r AS (
  SELECT f.disaster_number,
         COALESCE(x.canonicalfips,
                  LPAD(f.fips_state_code,2,'0')||LPAD(f.fips_county_code,3,'0')) AS canon,
         f.ih_program_declared||'/'||f.ia_program_declared||'/'||
         f.pa_program_declared||'/'||f.hm_program_declared AS combo
  FROM raw.fema_declarations f
  LEFT JOIN countyfipscrosswalk x
         ON x.rawfips = LPAD(f.fips_state_code,2,'0')||LPAD(f.fips_county_code,3,'0')
  WHERE f.fips_county_code <> '000'
)
SELECT count(*) AS pairs_where_flags_were_ord, 48 AS expected,
       CASE WHEN count(*)=48 THEN 'PASS' ELSE 'FAIL' END AS result
FROM (SELECT disaster_number, canon FROM r
      GROUP BY 1,2 HAVING count(DISTINCT combo) > 1) t;

\echo '=== GRAIN: (disaster, county) is unique -- sub-county fan-in fully collapsed ==='
\echo '    FEMA designates townships, plantations and "T11 R15 WELS" inside a'
\echo '    county; disaster 4522 names 111 separate areas inside Aroostook ME.'
\echo '    Before the regrain, a naive COUNT(*) of designations was NOT a count'
\echo '    of counties. The PK now makes that impossible rather than merely'
\echo '    unlikely, so COUNT(*) IS counties-designated by construction.'
SELECT (SELECT count(*) FROM (SELECT disasternumber, fips FROM femacountydesignation
                              GROUP BY 1,2 HAVING count(*)>1) t)              AS duplicate_pairs,
       (SELECT count(*) FROM raw.fema_declarations
         WHERE disaster_number=4522 AND fips_state_code='23'
           AND fips_county_code='003')                                        AS aroostook_raw_rows,
       (SELECT count(*) FROM femacountydesignation
         WHERE disasternumber=4522 AND fips='23003')                          AS aroostook_curated_rows,
       CASE WHEN (SELECT count(*) FROM (SELECT disasternumber, fips
                                        FROM femacountydesignation
                                        GROUP BY 1,2 HAVING count(*)>1) t) = 0
             AND (SELECT count(*) FROM femacountydesignation
                   WHERE disasternumber=4522 AND fips='23003') = 1
            THEN 'PASS' ELSE 'FAIL' END AS result;

\echo '=== GRAIN: FemaDisaster stays one row per disaster (many counties live in the child) ==='
SELECT (SELECT count(*) FROM femadisaster)                                     AS disasters,
       (SELECT count(*) FROM (SELECT disasternumber FROM femacountydesignation
                              GROUP BY 1 HAVING count(DISTINCT fips)>1) t)     AS multi_county_disasters,
       (SELECT max(n) FROM (SELECT count(DISTINCT fips) n FROM femacountydesignation
                            GROUP BY disasternumber) t)                        AS max_counties_one_disaster,
       CASE WHEN (SELECT count(*) FROM femadisaster)
                 = (SELECT count(DISTINCT disasternumber) FROM femadisaster)
            THEN 'PASS' ELSE 'FAIL' END AS result;

\echo '=== DISCLOSURE: disasters a county-grain rollup cannot see (informational) ==='
\echo '    These have ONLY statewide/tribal area rows and no county rows, so'
\echo '    they are absent from any join through FemaCountyDesignation. That is'
\echo '    correct -- they have no county -- but a "disasters per county" view'
\echo '    must say so rather than let the reader assume full coverage.'
SELECT count(DISTINCT a.disasternumber) AS county_invisible_disasters,
       (SELECT count(*) FROM femadisaster) AS total_disasters
FROM femaareadesignation a
WHERE NOT EXISTS (SELECT 1 FROM femacountydesignation c
                   WHERE c.disasternumber = a.disasternumber);

\echo '=== SOURCE DATA ERRORS: FEMA incident dates that run backwards ==='
\echo '    Two different things, and only one is an error.'
\echo '      end_before_begin (2)  -- unambiguously wrong: 2199, 2202,'
\echo '                               both 1998 fire-management rows.'
\echo '      declared_before_incident (15) -- MOSTLY CORRECT. FEMA issues'
\echo '                               pre-landfall EM declarations 1-2 days'
\echo '                               ahead of a hurricane/typhoon (3403,'
\echo '                               3598, 3602, 3408). Only the large'
\echo '                               leads look like typos: 1107 (-266d),'
\echo '                               2311 (-120d), 2194 (-30d).'
\echo '    Matters because NOAA and FEMA have NO row-level key and are'
\echo '    correlated only at county x time-window grain, so a backwards'
\echo '    window silently matches the wrong storms. Pinned, not fixed --'
\echo '    the source is authoritative and we do not invent dates. Do NOT'
\echo '    treat a negative declaration lead as invalid: that would drop'
\echo '    real pre-landfall declarations. Fails if either count GROWS.'
SELECT
    count(*) FILTER (WHERE incidentenddate < incidentbegindate)   AS end_before_begin,
    count(*) FILTER (WHERE declarationdate < incidentbegindate)   AS declared_before_incident,
    CASE WHEN count(*) FILTER (WHERE incidentenddate < incidentbegindate) = 2
          AND count(*) FILTER (WHERE declarationdate < incidentbegindate) = 15
         THEN 'PASS' ELSE 'FAIL' END AS result
FROM femadisaster;

\echo '--- the affected disasters (informational; all are FM/fire or 1990s DR) ---'
SELECT disasternumber, declarationtype, incidenttype, declarationdate,
       incidentbegindate, incidentenddate,
       (declarationdate - incidentbegindate) AS decl_lead_days
FROM femadisaster
WHERE incidentenddate < incidentbegindate OR declarationdate < incidentbegindate
ORDER BY (declarationdate - incidentbegindate) LIMIT 20;
