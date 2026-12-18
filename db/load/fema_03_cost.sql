-- =====================================================================
-- fema_03_cost.sql -- raw FEMA cost files -> curated cost tables.
--
-- Safe to re-run. Every step is a full rebuild of its target, because
-- both sources are complete-file publications.
-- =====================================================================

BEGIN;

-- ---------------------------------------------------------------------
-- STEP 0 -- own our rejects, like every other fact loader.
-- sourcesystem is 'FEMA_PA', distinct from 'FEMA': the two loaders key
-- on different things (gmProjectId vs disaster+area) and would collide on
-- sourcekey if they shared a namespace.
-- ---------------------------------------------------------------------
-- Only reject_rows: every FEMA_PA failure is a LOAD failure (the project
-- row reaches neither obligation table, the summary row reaches no cost
-- row). This loader writes nothing to etl.unattributed.
DELETE FROM etl.reject_rows WHERE sourcesystem = 'FEMA_PA';

-- ---------------------------------------------------------------------
-- STEP 1 -- TIER 1, disaster-level totals.
--
-- INNER JOIN to femadisaster, not a blind insert: the FK would reject an
-- orphan anyway, and joining makes the drop countable instead of fatal.
-- NULLs pass through untouched -- see migration 008 on why NULL must
-- never become 0.
-- ---------------------------------------------------------------------
INSERT INTO femadisastercost (
    disasternumber, iaapprovedcount, ihpapprovedusd, haapprovedusd, onaapprovedusd,
    paobligatedusd, pacatabusd, pacatc2gusd, hmgpobligatedusd,
    paloaddate, ialoaddate, sourcerefresh)
-- ::integer because iaapprovedcount is a count of applications and
-- FEMA now serialises it as "28853.00". Every value observed is whole;
-- verify/fema_cost.sql asserts that none was rounded, so a genuine
-- fraction appearing upstream fails the gate instead of vanishing.
SELECT s.disaster_number, s.total_number_ia_approved::integer,
       s.total_amount_ihp_approved, s.total_amount_ha_approved, s.total_amount_ona_approved,
       s.total_obligated_amount_pa, s.total_obligated_amount_cat_ab,
       s.total_obligated_amount_cat_c2g, s.total_obligated_amount_hmgp,
       s.pa_load_date::date, s.ia_load_date::date, s.last_refresh
FROM raw.fema_disaster_summaries s
JOIN femadisaster d ON d.disasternumber = s.disaster_number
ON CONFLICT (disasternumber) DO UPDATE SET
    iaapprovedcount  = EXCLUDED.iaapprovedcount,
    ihpapprovedusd   = EXCLUDED.ihpapprovedusd,
    haapprovedusd    = EXCLUDED.haapprovedusd,
    onaapprovedusd   = EXCLUDED.onaapprovedusd,
    paobligatedusd   = EXCLUDED.paobligatedusd,
    pacatabusd       = EXCLUDED.pacatabusd,
    pacatc2gusd      = EXCLUDED.pacatc2gusd,
    hmgpobligatedusd = EXCLUDED.hmgpobligatedusd,
    paloaddate       = EXCLUDED.paloaddate,
    ialoaddate       = EXCLUDED.ialoaddate,
    sourcerefresh    = EXCLUDED.sourcerefresh;

-- Rows FEMA has withdrawn must disappear, not linger as phantoms.
DELETE FROM femadisastercost c
 WHERE NOT EXISTS (SELECT 1 FROM raw.fema_disaster_summaries s
                    WHERE s.disaster_number = c.disasternumber);

-- The JOIN above drops summary rows for disasters that are not in
-- femadisaster. Quarantine them rather than letting them vanish: 3,975 of
-- 4,003 loading is only reassuring if the missing 28 are ACCOUNTED FOR.
--
-- All 28 are newer than the declarations file (mostly FM declarations
-- 5647-5668) and carry NULL financials. The cause is FILE VINTAGE, not
-- corruption: DisasterDeclarationsSummaries.csv predates
-- FemaWebDisasterSummaries.csv, so it does not know these disasters yet.
-- Re-downloading all three FEMA files together clears them. Recorded as
-- COST_ORPHAN_DISASTER so the count is visible instead of inferred.
INSERT INTO etl.reject_rows (sourcesystem, sourcekey, reasoncode, rawpayload)
SELECT 'FEMA_PA', 'summary:' || s.disaster_number, 'COST_ORPHAN_DISASTER', to_jsonb(s)
FROM raw.fema_disaster_summaries s
WHERE NOT EXISTS (SELECT 1 FROM femadisaster d WHERE d.disasternumber = s.disaster_number)
ON CONFLICT (sourcesystem, sourcekey, reasoncode) DO NOTHING;

-- ---------------------------------------------------------------------
-- STEP 2 -- resolve every PA project row to a scope.
--
-- Three questions in order: which STATE, which COUNTY, and does the NAME
-- agree. Materialised once because 847k rows are read several times
-- below and etl.county_name_keys() is not inlinable.
-- ---------------------------------------------------------------------
CREATE TEMP TABLE _pa ON COMMIT DROP AS
WITH base AS (
    SELECT p.gm_project_id, p.disaster_number,
           btrim(COALESCE(p.county_code,''))  AS cc,
           btrim(COALESCE(p.county,''))       AS cname,
           btrim(COALESCE(p.state_abbreviation,'')) AS sab,
           btrim(COALESCE(p.state_number_code,''))  AS snc,
           COALESCE(p.project_amount,0)        AS proj_usd,
           COALESCE(p.federal_share_obligated,0) AS fed_usd,
           COALESCE(p.total_obligated,0)       AS tot_usd,
           COALESCE(p.mitigation_amount,0)     AS mit_usd,
           p.first_obligation_date::date       AS first_obl,
           p.last_obligation_date::date        AS last_obl
    FROM raw.fema_pa_projects p
),
st AS (
    -- STATE FIRST, and from the ABBREVIATION in preference to the number.
    -- The numeric column is not trustworthy: 828 Northern Marianas rows
    -- carry '1001', which is not a FIPS at all, and 55 rows carry '0'.
    -- The abbreviation is populated and correct on every one of them, so
    -- resolving through `state` fixes both defects with one lookup and
    -- without a hand-maintained exception list.
    SELECT b.*,
           COALESCE((SELECT s.statefips FROM state s WHERE s.statecode = b.sab),
                    NULLIF(LPAD(b.snc, 2, '0'), '00')) AS statefips
    FROM base b
)
SELECT st.*,
       CASE WHEN st.statefips IS NULL              THEN 'no_state'
            -- 'Statewide' is a SCOPE DECLARATION and it OUTRANKS the
            -- county code. See migration 008: the code on these rows is
            -- the applicant's address, and trusting it would misplace
            -- $140.7 BILLION onto state-capital counties.
            WHEN st.cname = 'Statewide'            THEN 'statewide'
            WHEN st.cc IN ('','0')                 THEN 'nocounty'
            WHEN c.fips IS NULL                    THEN 'unmapped'
            -- Code resolves AND the name corroborates. split_part strips
            -- FEMA's inverted forms -- 'Baltimore, City of' vs Census
            -- 'Baltimore city', 'San Francisco, City and County of' vs
            -- 'San Francisco County' -- which alone accounts for 4,379 of
            -- the 4,991 apparent disagreements.
            WHEN etl.county_name_keys(split_part(st.cname, ',', 1))
                 && etl.county_name_keys(c.countyname) THEN 'county'
            ELSE 'name_mismatch'
       END AS verdict,
       c.fips AS county_fips
FROM st
LEFT JOIN county c ON c.fips = st.statefips || LPAD(st.cc, 3, '0');

CREATE INDEX ON _pa (verdict);
ANALYZE _pa;

-- ---------------------------------------------------------------------
-- STEP 3 -- county-scoped dollars.
-- ---------------------------------------------------------------------
DELETE FROM femapacountyobligation;
INSERT INTO femapacountyobligation (
    disasternumber, fips, projectcount, projectamountusd, federalshareusd,
    totalobligatedusd, mitigationusd, firstobligationdate, lastobligationdate)
SELECT p.disaster_number, p.county_fips, count(*),
       sum(p.proj_usd), sum(p.fed_usd), sum(p.tot_usd), sum(p.mit_usd),
       min(p.first_obl), max(p.last_obl)
FROM _pa p
JOIN femadisaster d ON d.disasternumber = p.disaster_number
WHERE p.verdict = 'county'
GROUP BY 1, 2;

-- ---------------------------------------------------------------------
-- STEP 4 -- state-scoped dollars (Statewide + no county code).
-- ---------------------------------------------------------------------
DELETE FROM femapastateobligation;
INSERT INTO femapastateobligation (
    disasternumber, statefips, obligationscope, projectcount,
    projectamountusd, federalshareusd, totalobligatedusd, mitigationusd)
SELECT p.disaster_number, p.statefips, p.verdict, count(*),
       sum(p.proj_usd), sum(p.fed_usd), sum(p.tot_usd), sum(p.mit_usd)
FROM _pa p
JOIN femadisaster d ON d.disasternumber = p.disaster_number
WHERE p.verdict IN ('statewide','nocounty')
GROUP BY 1, 2, 3;

-- ---------------------------------------------------------------------
-- STEP 5 -- quarantine what could not be placed.
--
--   PA_UNMAPPED_FIPS       state+county built a code that is not a county
--   PA_NAME_CODE_MISMATCH  code resolves but FEMA's own county NAME names
--                          a DIFFERENT county ('Frederick County' carrying
--                          Cambria County's code). A real FEMA error, and
--                          exactly the case where attributing on the code
--                          alone would be silently wrong.
--   PA_UNMAPPED_STATE      neither the abbreviation nor the numeric code
--                          identifies a state (MH/FM/PW -- sovereign
--                          nations, out of scope by design)
--   PA_ORPHAN_DISASTER     project references a disaster that is not in
--                          femadisaster
-- ---------------------------------------------------------------------
INSERT INTO etl.reject_rows (sourcesystem, sourcekey, reasoncode, rawpayload)
SELECT 'FEMA_PA', p.gm_project_id,
       CASE WHEN p.verdict = 'no_state'      THEN 'PA_UNMAPPED_STATE'
            WHEN p.verdict = 'unmapped'      THEN 'PA_UNMAPPED_FIPS'
            ELSE 'PA_NAME_CODE_MISMATCH' END,
       to_jsonb(r)
FROM _pa p
JOIN raw.fema_pa_projects r ON r.gm_project_id = p.gm_project_id
WHERE p.verdict IN ('no_state','unmapped','name_mismatch')
ON CONFLICT (sourcesystem, sourcekey, reasoncode) DO NOTHING;

INSERT INTO etl.reject_rows (sourcesystem, sourcekey, reasoncode, rawpayload)
SELECT 'FEMA_PA', p.gm_project_id, 'PA_ORPHAN_DISASTER', to_jsonb(r)
FROM _pa p
JOIN raw.fema_pa_projects r ON r.gm_project_id = p.gm_project_id
WHERE p.verdict IN ('county','statewide','nocounty')
  AND NOT EXISTS (SELECT 1 FROM femadisaster d WHERE d.disasternumber = p.disaster_number)
ON CONFLICT (sourcesystem, sourcekey, reasoncode) DO NOTHING;

COMMIT;

ANALYZE femadisastercost;
ANALYZE femapacountyobligation;
ANALYZE femapastateobligation;
