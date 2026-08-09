-- =====================================================================
-- verify/census.sql -- acceptance tests for the dimension layer.
-- Every `result` column must read PASS. These encode the invariants;
-- if one fails, the rebuild is not equivalent to the validated database.
-- =====================================================================

\echo '=== 1. Row counts ==='
SELECT 'state' AS tbl, count(*) AS actual, 57 AS expected,
       CASE WHEN count(*)=57 THEN 'PASS' ELSE 'FAIL' END AS result FROM state
UNION ALL SELECT 'county (total)', count(*), 3234,
       CASE WHEN count(*)=3234 THEN 'PASS' ELSE 'FAIL' END FROM county
UNION ALL SELECT 'county (current)', count(*), 3222,
       CASE WHEN count(*)=3222 THEN 'PASS' ELSE 'FAIL' END FROM county WHERE NOT ishistorical
UNION ALL SELECT 'county (historical)', count(*), 12,
       CASE WHEN count(*)=12 THEN 'PASS' ELSE 'FAIL' END FROM county WHERE ishistorical
UNION ALL SELECT 'countyfipscrosswalk', count(*), 5,
       CASE WHEN count(*)=5 THEN 'PASS' ELSE 'FAIL' END FROM countyfipscrosswalk
UNION ALL SELECT 'countydemographic', count(*), 94270,
       CASE WHEN count(*)=94270 THEN 'PASS' ELSE 'FAIL' END FROM countydemographic;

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
UNION ALL SELECT 'current rows missing centroid', count(*),
       CASE WHEN count(*)=0 THEN 'PASS' ELSE 'FAIL' END
FROM county WHERE NOT ishistorical AND centroidlat IS NULL
UNION ALL SELECT 'duplicate (state, name) among current', count(*),
       CASE WHEN count(*)=0 THEN 'PASS' ELSE 'FAIL' END
FROM (SELECT 1 FROM county WHERE NOT ishistorical
      GROUP BY statecode, lower(btrim(countyname)) HAVING count(*)>1) t;

\echo '=== 5. state: exactly 6 territories with NULL region ==='
SELECT count(*) AS null_region, 6 AS expected,
       CASE WHEN count(*)=6 THEN 'PASS' ELSE 'FAIL' END AS result
FROM state WHERE censusregion IS NULL;

\echo '=== 6. GUARDRAIL -- population vintages must not overlap ==='
SELECT 'years owned by >1 source' AS check, count(*) AS n,
       CASE WHEN count(*)=0 THEN 'PASS' ELSE 'FAIL' END AS result
FROM (SELECT vintageyear FROM countydemographic
      GROUP BY vintageyear HAVING count(DISTINCT source)>1) t
UNION ALL SELECT '(fips,year) written twice', count(*),
       CASE WHEN count(*)=0 THEN 'PASS' ELSE 'FAIL' END
FROM (SELECT fips, vintageyear FROM countydemographic
      GROUP BY fips, vintageyear HAVING count(*)>1) t;

\echo '=== 7. Vintage ranges + row counts ==='
SELECT source, min(vintageyear) AS min_yr, max(vintageyear) AS max_yr, count(*) AS n_rows,
       CASE WHEN (source,min(vintageyear),max(vintageyear),count(*)) IN (
              ('CO-99-10',1996,1999,12556), ('PEP-V2010',2000,2009,31420),
              ('PEP-V2020',2010,2019,31430),('PEP-V2025',2020,2025,18864))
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
SELECT vintageyear, sum(population) AS us_total, expected,
       CASE WHEN sum(population)=expected THEN 'PASS' ELSE 'FAIL' END AS result
FROM countydemographic
JOIN (VALUES (2000,282162411::bigint),(2010,309327143)) AS e(yr,expected)
  ON e.yr = vintageyear
GROUP BY vintageyear, expected ORDER BY vintageyear;

\echo '=== 11. Continuity spot check -- Harris County TX should be smooth ==='
SELECT vintageyear, source, population FROM countydemographic
WHERE fips='48201' AND vintageyear IN (1996,1999,2000,2009,2010,2019,2020,2025)
ORDER BY vintageyear;

\echo '=== 12. Known gap (informational, not a failure): PR has no population ==='
SELECT c.statecode, count(*) AS counties_with_no_population_in_2025
FROM county c
LEFT JOIN countydemographic d ON d.fips=c.fips AND d.vintageyear=2025
WHERE NOT c.ishistorical AND d.fips IS NULL
GROUP BY 1 ORDER BY 2 DESC;
