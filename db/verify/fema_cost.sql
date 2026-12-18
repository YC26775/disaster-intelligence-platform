-- =====================================================================
-- verify/fema_cost.sql -- FEMA federal-dollar tables.
--
-- The money tables get their own suite because the failure mode here is
-- not "the load broke" -- it is "the load succeeded and the dollars are
-- attached to the wrong places". Test 4 is the one that matters most.
-- =====================================================================

\echo '=== FC-1. Nothing lost: every PA project row is placed or quarantined ==='
WITH t AS (
    SELECT (SELECT count(*) FROM raw.fema_pa_projects)                    AS raw_rows,
           (SELECT COALESCE(sum(projectcount),0) FROM femapacountyobligation) AS to_counties,
           (SELECT COALESCE(sum(projectcount),0) FROM femapastateobligation)  AS to_states,
           (SELECT count(DISTINCT sourcekey) FROM etl.reject_rows
             WHERE sourcesystem='FEMA_PA' AND reasoncode <> 'COST_ORPHAN_DISASTER') AS rejected)
SELECT raw_rows, to_counties, to_states, rejected,
       raw_rows - to_counties - to_states - rejected AS unaccounted,
       CASE WHEN raw_rows = to_counties + to_states + rejected THEN 'PASS' ELSE 'FAIL' END AS result
FROM t;

\echo '=== FC-2. Nothing lost: DOLLARS conserved to the cent ==='
WITH t AS (
    SELECT (SELECT sum(federal_share_obligated) FROM raw.fema_pa_projects)  AS raw_usd,
           (SELECT COALESCE(sum(federalshareusd),0) FROM femapacountyobligation) AS county_usd,
           (SELECT COALESCE(sum(federalshareusd),0) FROM femapastateobligation)  AS state_usd,
           (SELECT COALESCE(sum(COALESCE((rawpayload->>'federal_share_obligated')::numeric,0)),0)
              FROM etl.reject_rows WHERE sourcesystem='FEMA_PA'
                AND reasoncode <> 'COST_ORPHAN_DISASTER')                   AS rejected_usd)
SELECT round(raw_usd) AS raw_usd, round(county_usd) AS county_usd,
       round(state_usd) AS state_usd, round(rejected_usd) AS rejected_usd,
       round(raw_usd - county_usd - state_usd - rejected_usd) AS difference,
       CASE WHEN abs(raw_usd - county_usd - state_usd - rejected_usd) < 0.01
            THEN 'PASS' ELSE 'FAIL' END AS result
FROM t;

\echo '=== FC-3. Every Tier 1 summary row is loaded or quarantined ==='
SELECT (SELECT count(*) FROM raw.fema_disaster_summaries) AS raw_rows,
       (SELECT count(*) FROM femadisastercost)            AS loaded,
       (SELECT count(*) FROM etl.reject_rows
         WHERE sourcesystem='FEMA_PA' AND reasoncode='COST_ORPHAN_DISASTER') AS orphaned,
       CASE WHEN (SELECT count(*) FROM raw.fema_disaster_summaries)
                 = (SELECT count(*) FROM femadisastercost)
                 + (SELECT count(*) FROM etl.reject_rows
                     WHERE sourcesystem='FEMA_PA' AND reasoncode='COST_ORPHAN_DISASTER')
            THEN 'PASS' ELSE 'FAIL' END AS result;

\echo '=== FC-4. THE $140 BILLION GUARDRAIL -- Statewide money never lands on a county ==='
\echo '    117,228 project rows say county="Statewide", and 112,689 of them'
\echo '    ALSO carry a real, resolvable county code -- the APPLICANT state'
\echo '    agency, whose address is the capital. WV->Kanawha, LA->East Baton'
\echo '    Rouge, FL->Leon, NY->Albany, TX->Travis. Trusting the code would'
\echo '    have put ~$142 BILLION -- about HALF of all PA money -- onto some'
\echo '    twenty capital counties, and nothing would have errored: the codes'
\echo '    resolve and the counties are real.'
\echo '    Recomputed here straight from raw, INDEPENDENTLY of the loader.'
\echo '    Combined with FC-2 (the three buckets sum to raw exactly), an'
\echo '    exact match proves no Statewide dollar reached a county row --'
\echo '    a capital county having its OWN projects in the same disaster is'
\echo '    normal and is NOT what this measures.'
WITH expected AS (
    SELECT count(*) AS n, sum(COALESCE(federal_share_obligated,0)) AS usd
    FROM raw.fema_pa_projects
    WHERE btrim(COALESCE(county,'')) = 'Statewide'
      AND EXISTS (SELECT 1 FROM state s WHERE s.statecode = btrim(state_abbreviation))
),
actual AS (
    SELECT COALESCE(sum(projectcount),0) AS n, COALESCE(sum(federalshareusd),0) AS usd
    FROM femapastateobligation WHERE obligationscope = 'statewide'
)
SELECT e.n AS expected_rows, a.n AS bucketed_rows,
       round(e.usd) AS expected_usd, round(a.usd) AS bucketed_usd,
       CASE WHEN e.n = a.n AND abs(e.usd - a.usd) < 0.01 THEN 'PASS' ELSE 'FAIL' END AS result
FROM expected e, actual a;

\echo '=== FC-5. Every county row cost-attributed has a corroborating NAME ==='
\echo '    A resolving code is necessary but not sufficient -- the same rule'
\echo '    the NOAA loader applies. 612 rows where FEMA names one county and'
\echo '    codes another are quarantined, not attributed.'
SELECT count(*) AS attributed_with_conflicting_name,
       CASE WHEN count(*)=0 THEN 'PASS' ELSE 'FAIL' END AS result
FROM raw.fema_pa_projects p
JOIN county c ON c.fips = (SELECT s.statefips FROM state s WHERE s.statecode=btrim(p.state_abbreviation))
                          || LPAD(btrim(p.county_code),3,'0')
JOIN femapacountyobligation o ON o.disasternumber=p.disaster_number AND o.fips=c.fips
WHERE btrim(COALESCE(p.county,'')) NOT IN ('','Statewide')
  AND NOT (etl.county_name_keys(split_part(btrim(p.county), ',', 1))
           && etl.county_name_keys(c.countyname))
  AND NOT EXISTS (SELECT 1 FROM raw.fema_pa_projects p2
                   WHERE p2.disaster_number=p.disaster_number
                     AND p2.gm_project_id <> p.gm_project_id
                     AND (SELECT s.statefips FROM state s WHERE s.statecode=btrim(p2.state_abbreviation))
                         || LPAD(btrim(p2.county_code),3,'0') = c.fips
                     AND etl.county_name_keys(split_part(btrim(p2.county), ',', 1))
                         && etl.county_name_keys(c.countyname));

\echo '=== FC-6. Referential integrity + no orphan county codes ==='
SELECT (SELECT count(*) FROM femapacountyobligation o
         WHERE NOT EXISTS (SELECT 1 FROM county c WHERE c.fips=o.fips))          AS bad_fips,
       (SELECT count(*) FROM femapacountyobligation o
         WHERE NOT EXISTS (SELECT 1 FROM femadisaster d
                            WHERE d.disasternumber=o.disasternumber))            AS bad_disaster,
       (SELECT count(*) FROM femadisastercost c
         WHERE NOT EXISTS (SELECT 1 FROM femadisaster d
                            WHERE d.disasternumber=c.disasternumber))            AS bad_cost_disaster,
       CASE WHEN (SELECT count(*) FROM femapacountyobligation o
                   WHERE NOT EXISTS (SELECT 1 FROM county c WHERE c.fips=o.fips)) = 0
            THEN 'PASS' ELSE 'FAIL' END AS result;

\echo '=== FC-7. DEOBLIGATION is preserved, not clamped ==='
\echo '    FEMA reverses money after audit. Negative totals are REAL --'
\echo '    disaster 3428 (COVID-19) nets -$23,499,530.30 at PA level. A'
\echo '    loader that clamped these to zero would break FC-2 and overstate'
\echo '    federal spending. This asserts the negatives survived the load.'
SELECT count(*) FILTER (WHERE federalshareusd < 0) AS counties_net_negative,
       round(min(federalshareusd))                 AS largest_recovery,
       CASE WHEN count(*) FILTER (WHERE federalshareusd < 0) > 0
            THEN 'PASS' ELSE 'FAIL (clamping suspected)' END AS result
FROM femapacountyobligation;

\echo '=== FC-8. DISCLOSURE -- share of PA dollars that is NOT county-attributable ==='
\echo '    This is a headline caveat, not a defect: more than half of all PA'
\echo '    money is obligated at state scope and can never be ranked by'
\echo '    county. Any "federal dollars per county" view must say so.'
WITH t AS (SELECT (SELECT sum(federalshareusd) FROM femapacountyobligation) c,
                  (SELECT sum(federalshareusd) FROM femapastateobligation)  s)
SELECT round(c) AS county_scoped_usd, round(s) AS state_scoped_usd,
       round(100.0*s/(c+s),1) AS pct_not_county_attributable FROM t;

\echo '=== FC-9. DISCLOSURE -- coverage of the cost data (informational) ==='
SELECT (SELECT count(*) FROM femadisaster)                                     AS disasters,
       (SELECT count(*) FROM femadisastercost)                                 AS with_any_cost_row,
       (SELECT count(*) FROM femadisastercost WHERE paobligatedusd IS NOT NULL) AS with_pa_total,
       (SELECT count(*) FROM femadisastercost WHERE ihpapprovedusd IS NOT NULL) AS with_ihp_total,
       (SELECT count(DISTINCT disasternumber) FROM femapacountyobligation)      AS with_county_detail;

\echo '=== FC-10. The two FEMA files DISAGREE -- by design, quantified ==='
\echo '    Both carry the same lastRefresh, so this is not staleness: the'
\echo '    project file simply does not break out every obligation. County'
\echo '    figures are a slight UNDERCOUNT of the disaster-level total.'
WITH p AS (SELECT disasternumber, sum(federalshareusd) amt FROM (
             SELECT disasternumber, federalshareusd FROM femapacountyobligation
             UNION ALL SELECT disasternumber, federalshareusd FROM femapastateobligation) u
           GROUP BY 1)
SELECT count(*) AS disasters_in_both,
       count(*) FILTER (WHERE abs(p.amt - c.paobligatedusd) < 1) AS agree_exactly,
       count(*) FILTER (WHERE c.paobligatedusd > p.amt + 1)      AS summary_higher,
       count(*) FILTER (WHERE p.amt > c.paobligatedusd + 1)      AS projects_higher,
       round(sum(c.paobligatedusd - p.amt))                      AS total_shortfall
FROM p JOIN femadisastercost c USING (disasternumber)
WHERE c.paobligatedusd IS NOT NULL;

\echo '=== FC-11. Spot check: Hurricane Katrina (1603) ==='
SELECT c.disasternumber, c.iaapprovedcount, round(c.ihpapprovedusd) AS ihp,
       round(c.paobligatedusd) AS pa, round(c.hmgpobligatedusd) AS hmgp,
       (SELECT count(*) FROM femapacountyobligation o WHERE o.disasternumber=1603) AS counties_with_pa,
       c.sourcerefresh::date AS obligated_as_of
FROM femadisastercost c WHERE c.disasternumber = 1603;

\echo '=== FC-12. Quarantine breakdown -- only known categories ==='
SELECT reasoncode, count(*) AS n,
       CASE WHEN reasoncode IN ('PA_UNMAPPED_FIPS','PA_NAME_CODE_MISMATCH',
                                'PA_UNMAPPED_STATE','PA_ORPHAN_DISASTER',
                                'COST_ORPHAN_DISASTER')
            THEN 'PASS' ELSE 'FAIL' END AS result
FROM etl.reject_rows WHERE sourcesystem='FEMA_PA' GROUP BY 1 ORDER BY 2 DESC;

\echo '=== iaapprovedcount: narrowed from NUMERIC without rounding ==='
-- FEMA began sending this count as "28853.00" in Dec 2026. The raw
-- table mirrors that as NUMERIC and the transform casts to INTEGER;
-- this asserts the cast lost nothing, so a genuinely fractional value
-- upstream fails the run rather than being silently rounded.
SELECT count(*) FILTER (WHERE s.total_number_ia_approved
                              <> trunc(s.total_number_ia_approved))  AS fractional_raw,
       count(*) FILTER (WHERE c.iaapprovedcount IS DISTINCT FROM
                              s.total_number_ia_approved::integer)   AS mismatched,
       CASE WHEN count(*) FILTER (WHERE s.total_number_ia_approved
                                        <> trunc(s.total_number_ia_approved)) = 0
             AND count(*) FILTER (WHERE c.iaapprovedcount IS DISTINCT FROM
                                        s.total_number_ia_approved::integer) = 0
            THEN 'PASS' ELSE 'FAIL' END AS result
FROM femadisastercost c
JOIN raw.fema_disaster_summaries s ON s.disaster_number = c.disasternumber;
