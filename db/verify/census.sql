-- =====================================================================
-- verify/census.sql -- acceptance tests for the dimension layer.
-- Every `result` column must read PASS. These encode the invariants;
-- if one fails, the rebuild is not equivalent to the validated database.
-- =====================================================================

\echo '=== 1. Row counts ==='
SELECT 'state' AS tbl, count(*) AS actual, 57 AS expected,
       CASE WHEN count(*)=57 THEN 'PASS' ELSE 'FAIL' END AS result FROM state
UNION ALL SELECT 'county (total)', count(*), 3247,
       CASE WHEN count(*)=3247 THEN 'PASS' ELSE 'FAIL' END FROM county
UNION ALL SELECT 'county (current)', count(*), 3235,
       CASE WHEN count(*)=3235 THEN 'PASS' ELSE 'FAIL' END FROM county WHERE NOT ishistorical
UNION ALL SELECT 'county (historical)', count(*), 12,
       CASE WHEN count(*)=12 THEN 'PASS' ELSE 'FAIL' END FROM county WHERE ishistorical
UNION ALL SELECT 'countyfipscrosswalk', count(*), 5,
       CASE WHEN count(*)=5 THEN 'PASS' ELSE 'FAIL' END FROM countyfipscrosswalk
UNION ALL SELECT 'countydemographic', count(*), 96610,
       CASE WHEN count(*)=96610 THEN 'PASS' ELSE 'FAIL' END FROM countydemographic;

\echo '=== 2. GUARDRAIL -- crosswalk/county mutual exclusivity ==='
\echo '    A legacy code is EITHER a crosswalk rawfips OR a historical county row, never both.'
SELECT CASE WHEN count(*)=0 THEN 'PASS' ELSE 'FAIL' END AS result,
       count(*) AS rawfips_also_in_county
FROM countyfipscrosswalk x JOIN county c ON c.fips = x.rawfips;

\echo '=== 3. Crosswalk integrity: dangling targets / chains / self-maps / historical targets ==='
SELECT 'dangling canonicalfips' AS check, count(*) AS n,
       CASE WHEN count(*)=0 THEN 'PASS' ELSE 'FAIL' END AS result
FROM countyfipscrosswalk x LEFT JOIN county c ON c.fips=x.canonicalfips WHERE c.fips IS NULL
UNION ALL SELECT 'multi-hop chain', count(*),
       CASE WHEN count(*)=0 THEN 'PASS' ELSE 'FAIL' END
FROM countyfipscrosswalk a JOIN countyfipscrosswalk b ON b.rawfips = a.canonicalfips
UNION ALL SELECT 'target is historical', count(*),
       CASE WHEN count(*)=0 THEN 'PASS' ELSE 'FAIL' END
FROM countyfipscrosswalk x JOIN county c ON c.fips=x.canonicalfips WHERE c.ishistorical
UNION ALL SELECT 'crosses state boundary', count(*),
       CASE WHEN count(*)=0 THEN 'PASS' ELSE 'FAIL' END
FROM countyfipscrosswalk WHERE substr(rawfips,1,2) <> substr(canonicalfips,1,2);

\echo '=== 4. county <-> state consistency ==='
SELECT 'fips prefix matches statecode' AS check, count(*) AS n,
       CASE WHEN count(*)=0 THEN 'PASS' ELSE 'FAIL' END AS result
FROM county c JOIN state s ON s.statecode=c.statecode WHERE substr(c.fips,1,2) <> s.statefips
-- Scoped to Gazetteer-sourced rows. The 13 island-area county-equivalents
-- (AS/GU/MP/VI) are hand-seeded because the Gazetteer excludes them, so
-- they legitimately have no centroid.
UNION ALL SELECT 'gazetteer rows missing centroid', count(*),
       CASE WHEN count(*)=0 THEN 'PASS' ELSE 'FAIL' END
FROM county WHERE NOT ishistorical AND centroidlat IS NULL
  AND statecode NOT IN ('AS','GU','MP','VI')
UNION ALL SELECT 'duplicate (state, name) among current', count(*),
       CASE WHEN count(*)=0 THEN 'PASS' ELSE 'FAIL' END
FROM (SELECT 1 FROM county WHERE NOT ishistorical
      GROUP BY statecode, lower(btrim(countyname)) HAVING count(*)>1) t;

\echo '=== 5. state: exactly 6 territories with NULL region ==='
SELECT count(*) AS null_region, 6 AS expected,
       CASE WHEN count(*)=6 THEN 'PASS' ELSE 'FAIL' END AS result
FROM state WHERE censusregion IS NULL;

\echo '=== 6. GUARDRAIL -- population vintages must not overlap ==='
-- Scoped per STATE, not globally. Census publishes Puerto Rico in separate
-- products, so PR legitimately carries different source tags in the same
-- years as the mainland. A global check would flag that as a violation;
-- the invariant that actually matters is that no single county-year is
-- ever written by two vintages, which the (fips,year) check below covers.
SELECT '(state,year) owned by >1 source' AS check, count(*) AS n,
       CASE WHEN count(*)=0 THEN 'PASS' ELSE 'FAIL' END AS result
FROM (SELECT substr(fips,1,2) AS st, vintageyear FROM countydemographic
      GROUP BY 1,2 HAVING count(DISTINCT source)>1) t
UNION ALL SELECT '(fips,year) written twice', count(*),
       CASE WHEN count(*)=0 THEN 'PASS' ELSE 'FAIL' END
FROM (SELECT fips, vintageyear FROM countydemographic
      GROUP BY fips, vintageyear HAVING count(*)>1) t;

\echo '=== 7. Vintage ranges + row counts ==='
SELECT source, min(vintageyear) AS min_yr, max(vintageyear) AS max_yr, count(*) AS n_rows,
       -- mainland counts + Puerto Rico (78 municipios per year)
       CASE WHEN (source,min(vintageyear),max(vintageyear),count(*)) IN (
              ('CO-99-10',1996,1999,12556),    ('PR-99-1-INT',1996,1998,234),
              ('PR-99-1',1999,1999,78),        ('PEP-V2010',2000,2009,32200),
              ('PEP-V2020',2010,2019,32210),   ('PEP-V2025',2020,2025,19332))
            THEN 'PASS' ELSE 'FAIL' END AS result
FROM countydemographic GROUP BY source ORDER BY min(vintageyear);

\echo '=== 8. No year gaps 1996-2025 ==='
SELECT count(*) AS missing_years,
       CASE WHEN count(*)=0 THEN 'PASS' ELSE 'FAIL' END AS result
FROM generate_series(1996,2025) y
LEFT JOIN (SELECT DISTINCT vintageyear FROM countydemographic) d ON d.vintageyear=y
WHERE d.vintageyear IS NULL;

\echo '=== 9. Merge collapse summed correctly (51005 = Alleghany + Clifton Forge, 1996) ==='
SELECT fips, vintageyear, population, 16607 AS expected,
       CASE WHEN population=16607 THEN 'PASS' ELSE 'FAIL' END AS result
FROM countydemographic WHERE fips='51005' AND vintageyear=1996 AND source='CO-99-10'
UNION ALL
SELECT fips, vintageyear, population, 61253,
       CASE WHEN population=61253 THEN 'PASS' ELSE 'FAIL' END
FROM countydemographic WHERE fips='51019' AND vintageyear=1996 AND source='CO-99-10';

\echo '=== 10. National totals match published Census figures at vintage boundaries ==='
\echo '    Scoped to the 50 states + DC: the published US resident-population'
\echo '    figure EXCLUDES Puerto Rico, so PR is asserted separately below.'
SELECT vintageyear, sum(population) AS us_total_excl_pr, expected,
       CASE WHEN sum(population)=expected THEN 'PASS' ELSE 'FAIL' END AS result
FROM countydemographic
JOIN (VALUES (2000,282162411::bigint),(2010,309327143)) AS e(yr,expected)
  ON e.yr = vintageyear
WHERE substr(fips,1,2) <> '72'
GROUP BY vintageyear, expected ORDER BY vintageyear;

\echo '=== 10b. Puerto Rico totals match its own published series ==='
SELECT vintageyear, sum(population) AS pr_total, expected,
       CASE WHEN sum(population)=expected THEN 'PASS' ELSE 'FAIL' END AS result
FROM countydemographic
JOIN (VALUES (1999,3889507::bigint),(2000,3810605),(2010,3721525)) AS e(yr,expected)
  ON e.yr = vintageyear
WHERE substr(fips,1,2) = '72'
GROUP BY vintageyear, expected ORDER BY vintageyear;

\echo '=== 11. Continuity spot check -- Harris County TX should be smooth ==='
SELECT vintageyear, source, population FROM countydemographic
WHERE fips='48201' AND vintageyear IN (1996,1999,2000,2009,2010,2019,2020,2025)
ORDER BY vintageyear;

\echo '=== 12. Population coverage: 50 states + DC + PR complete ==='
\echo '    The 13 island-area county-equivalents (AS/GU/MP/VI) are EXCLUDED'
\echo '    by design: Census runs the Island Areas Censuses decennially only'
\echo '    and conducts no ACS or PEP there, so no annual series exists.'
\echo '    Per-capita is undefined for them -- surface that, do not hide it.'
SELECT count(*) AS counties_with_no_population_in_2025,
       CASE WHEN count(*)=0 THEN 'PASS' ELSE 'FAIL' END AS result
FROM county c
LEFT JOIN countydemographic d ON d.fips=c.fips AND d.vintageyear=2025
WHERE NOT c.ishistorical AND d.fips IS NULL
  AND c.statecode NOT IN ('AS','GU','MP','VI');

\echo '=== 12c. Island areas: counties present, population absent (expected) ==='
SELECT c.statecode, count(*) AS county_equivalents,
       count(d.fips) AS with_population,
       CASE WHEN count(d.fips)=0 THEN 'PASS (per-capita unavailable, by design)'
            ELSE 'INFO: population now exists -- update the docs' END AS result
FROM county c
LEFT JOIN countydemographic d ON d.fips=c.fips
WHERE c.statecode IN ('AS','GU','MP','VI')
GROUP BY 1 ORDER BY 1;

\echo '=== 12b. NO staging tables left behind ==='
\echo '    staging_* is scratch. Any survivor means a load aborted partway'
\echo '    or was run by hand without census_04_cleanup.sql.'
SELECT count(*) AS staging_tables_left,
       COALESCE(string_agg(tablename, ', '), '(none)') AS which,
       CASE WHEN count(*)=0 THEN 'PASS' ELSE 'FAIL' END AS result
FROM pg_tables WHERE tablename LIKE 'staging%';

\echo '=== 13. PUERTO RICO coverage (was zero rows in every year) ==='
SELECT source, min(vintageyear) AS min_yr, max(vintageyear) AS max_yr,
       count(DISTINCT fips) AS municipios, count(*) AS rows,
       CASE WHEN count(DISTINCT fips)=78 THEN 'PASS' ELSE 'FAIL' END AS result
FROM countydemographic WHERE substr(fips,1,2)='72'
GROUP BY source ORDER BY min(vintageyear);

\echo '=== 14. PR: no county-year gap 1996-2025 ==='
SELECT count(*) AS pr_county_years_missing,
       CASE WHEN count(*)=0 THEN 'PASS' ELSE 'FAIL' END AS result
FROM (SELECT c.fips, y.yr FROM county c
      CROSS JOIN generate_series(1996,2025) y(yr)
      WHERE c.statecode='PR') x
LEFT JOIN countydemographic d ON d.fips=x.fips AND d.vintageyear=x.yr
WHERE d.fips IS NULL;

\echo '=== 15. INTERPOLATED rows are isolated and labelled ==='
\echo '    Only 1996-1998 PR may be modelled; everything else is published.'
SELECT source, min(vintageyear) AS min_yr, max(vintageyear) AS max_yr, count(*) AS rows,
       CASE WHEN source='PR-99-1-INT' AND min(vintageyear)=1996 AND max(vintageyear)=1998
            THEN 'PASS' ELSE 'FAIL' END AS result
FROM countydemographic WHERE source LIKE '%-INT' GROUP BY source;

\echo '=== 16. PR national totals track the published series ==='
SELECT vintageyear, sum(population) AS pr_total, string_agg(DISTINCT source,',') AS src
FROM countydemographic WHERE substr(fips,1,2)='72'
  AND vintageyear IN (1996,1999,2000,2010,2020,2025)
GROUP BY 1 ORDER BY 1;
