-- =====================================================================
-- verify/pr.sql -- Puerto Rico data integrity
--
-- PR is loaded from four Census products that are SEPARATE from the
-- 50-state county files, plus 234 interpolated rows. That is enough
-- special-casing to deserve its own suite: a silent regression here
-- would be invisible in the mainland tests.
--
-- The totals in PR-1 were computed from the source files with awk,
-- independently of the database, so this is a genuine cross-check and
-- not the loader agreeing with itself.
-- =====================================================================

\echo '=== PR-1. DB totals vs totals computed INDEPENDENTLY from the files ==='
SELECT d.vintageyear, sum(d.population) AS db_total, e.file_total,
       CASE WHEN sum(d.population)=e.file_total THEN 'PASS' ELSE 'FAIL' END AS result
FROM countydemographic d
JOIN (VALUES (1999,3889507::bigint),(2000,3810605),(2009,3740410),
             (2010,3721525),(2019,3193553),(2020,3281591),(2025,3184835)) AS e(yr,file_total)
  ON e.yr = d.vintageyear
WHERE substr(d.fips,1,2)='72'
GROUP BY 1,3 ORDER BY 1;

\echo '=== PR-2. Exactly 78 municipios in EVERY year 1996-2025 ==='
SELECT count(*) AS years_not_having_78,
       CASE WHEN count(*)=0 THEN 'PASS' ELSE 'FAIL' END AS result
FROM (SELECT vintageyear FROM countydemographic WHERE substr(fips,1,2)='72'
      GROUP BY vintageyear HAVING count(DISTINCT fips) <> 78) t;

\echo '=== PR-3. Every PR demographic FIPS is a real PR municipio ==='
SELECT count(*) AS bad_fips,
       CASE WHEN count(*)=0 THEN 'PASS' ELSE 'FAIL' END AS result
FROM countydemographic d LEFT JOIN county c ON c.fips = d.fips
WHERE substr(d.fips,1,2)='72' AND (c.fips IS NULL OR c.statecode <> 'PR');

\echo '=== PR-4. No (fips,year) written twice; no year owned by 2 sources ==='
SELECT 'duplicate (fips,year)' AS check, count(*) AS n,
       CASE WHEN count(*)=0 THEN 'PASS' ELSE 'FAIL' END AS result
FROM (SELECT fips, vintageyear FROM countydemographic WHERE substr(fips,1,2)='72'
      GROUP BY 1,2 HAVING count(*)>1) t
UNION ALL
SELECT 'year with 2+ sources', count(*),
       CASE WHEN count(*)=0 THEN 'PASS' ELSE 'FAIL' END
FROM (SELECT vintageyear FROM countydemographic WHERE substr(fips,1,2)='72'
      GROUP BY 1 HAVING count(DISTINCT source)>1) t;

\echo '=== PR-5. Interpolated rows: ONLY 1996-1998, and only PR ==='
SELECT count(*) FILTER (WHERE source='PR-99-1-INT')                       AS interp_rows,
       count(*) FILTER (WHERE source LIKE '%-INT' AND substr(fips,1,2)<>'72') AS interp_outside_pr,
       count(*) FILTER (WHERE source='PR-99-1-INT'
                          AND vintageyear NOT BETWEEN 1996 AND 1998)      AS interp_wrong_year,
       CASE WHEN count(*) FILTER (WHERE source='PR-99-1-INT')=234
             AND count(*) FILTER (WHERE source LIKE '%-INT' AND substr(fips,1,2)<>'72')=0
             AND count(*) FILTER (WHERE source='PR-99-1-INT'
                                    AND vintageyear NOT BETWEEN 1996 AND 1998)=0
            THEN 'PASS' ELSE 'FAIL' END AS result
FROM countydemographic;

\echo '=== PR-6. Interpolation is MONOTONIC (either direction) ==='
\echo '    NOT monotonically INCREASING: Cataño (-6.4%) and Maricao (-1.2%)'
\echo '    genuinely shrank 1990-1999, so their interpolated series must'
\echo '    DECREASE. What geometric interpolation guarantees is that the'
\echo '    sequence never wiggles -- it moves one way, toward the endpoint.'
WITH s AS (
    SELECT fips,
           max(population) FILTER (WHERE vintageyear=1996) AS p96,
           max(population) FILTER (WHERE vintageyear=1997) AS p97,
           max(population) FILTER (WHERE vintageyear=1998) AS p98,
           max(population) FILTER (WHERE vintageyear=1999) AS p99
    FROM countydemographic WHERE substr(fips,1,2)='72' AND vintageyear BETWEEN 1996 AND 1999
    GROUP BY fips
)
SELECT count(*) FILTER (WHERE p96<=p97 AND p97<=p98 AND p98<=p99) AS rising,
       count(*) FILTER (WHERE p96>=p97 AND p97>=p98 AND p98>=p99) AS falling,
       count(*) FILTER (WHERE NOT (p96<=p97 AND p97<=p98 AND p98<=p99)
                          AND NOT (p96>=p97 AND p97>=p98 AND p98>=p99)) AS wiggling,
       CASE WHEN count(*) FILTER (WHERE NOT (p96<=p97 AND p97<=p98 AND p98<=p99)
                                    AND NOT (p96>=p97 AND p97>=p98 AND p98>=p99))=0
            THEN 'PASS' ELSE 'FAIL' END AS result
FROM s;

\echo '=== PR-7. 1999 is the PUBLISHED value, not interpolated ==='
\echo '    Values below are read straight out of pr-99-1.txt.'
SELECT c.countyname, d.population, e.file_value, d.source,
       CASE WHEN d.population=e.file_value AND d.source='PR-99-1'
            THEN 'PASS' ELSE 'FAIL' END AS result
FROM countydemographic d
JOIN county c ON c.fips=d.fips
JOIN (VALUES ('72127',439604),('72033',32365),('72093',6130),
             ('72049',1771),('72147',9584)) AS e(fips,file_value) ON e.fips=d.fips
WHERE d.vintageyear=1999 ORDER BY 2 DESC;

\echo '=== PR-8. No implausible values ==='
SELECT count(*) FILTER (WHERE population <= 0)      AS nonpositive,
       count(*) FILTER (WHERE population > 500000)  AS over_500k,
       min(population) AS smallest, max(population) AS largest,
       CASE WHEN count(*) FILTER (WHERE population <= 0)=0 THEN 'PASS' ELSE 'FAIL' END AS result
FROM countydemographic WHERE substr(fips,1,2)='72';

\echo '=== PR-9. NOAA rescue: PR events now carry a county ==='
SELECT e.fipssource, count(*) AS pr_events,
       CASE WHEN e.fipssource='name' THEN 'PASS (name-derived, as designed)' ELSE 'FAIL' END AS result
FROM storm_event e JOIN county c ON c.fips=e.fips
WHERE c.statecode='PR' GROUP BY 1;

\echo '=== PR-10. No PR event was resolved by CODE (would be the OK bug) ==='
\echo '    NOAA cz_fips for PR is a pseudo-zone number; a code-derived'
\echo '    match would mean we rebuilt 99xxx as 72xxx and hit a real but'
\echo '    WRONG municipio.'
SELECT count(*) AS pr_events_code_derived,
       CASE WHEN count(*)=0 THEN 'PASS' ELSE 'FAIL' END AS result
FROM storm_event e JOIN county c ON c.fips=e.fips
WHERE c.statecode='PR' AND e.fipssource='code';

\echo '=== PR-11. Rescued events are GONE from quarantine (not stale) ==='
SELECT count(*) AS rescued_still_in_rejects,
       CASE WHEN count(*)=0 THEN 'PASS' ELSE 'FAIL' END AS result
FROM storm_event e
JOIN etl.reject_rows j ON j.sourcesystem='NOAA' AND j.sourcekey=e.eventid::text
                      AND j.reasoncode IN ('UNMAPPED_FIPS','NAME_CODE_MISMATCH')
WHERE e.fips IS NOT NULL;

\echo '=== PR-12. Per-capita path works end to end for PR ==='
SELECT count(*) AS pr_event_county_years_with_population,
       CASE WHEN count(*) > 0 THEN 'PASS' ELSE 'FAIL' END AS result
FROM storm_event e
JOIN storm_event_county b ON b.eventid = e.eventid
JOIN county c ON c.fips = b.fips AND c.statecode='PR'
JOIN countydemographic d ON d.fips = b.fips
                        AND d.vintageyear = EXTRACT(YEAR FROM e.begindatetime)::int;

\echo '=== PR-13. Remaining PR quarantine is the multi-name zone strings ==='
SELECT rawpayload->>'cz_name' AS noaa_name, count(*) AS n
FROM etl.reject_rows
WHERE sourcesystem='NOAA' AND reasoncode='UNMAPPED_FIPS'
  AND rawpayload->>'state' = 'PUERTO RICO'
GROUP BY 1 ORDER BY n DESC LIMIT 8;
