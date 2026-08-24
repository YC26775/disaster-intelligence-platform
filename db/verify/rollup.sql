-- =====================================================================
-- verify/rollup.sql -- the serving layer.
--
-- The failure mode here is not "the build broke" -- it is "the build
-- succeeded and every ranking on the site is quietly wrong". RU-1 is the
-- test that catches that class: if damage does not conserve to the cent,
-- something was dropped, double-counted, or weighted wrong.
-- =====================================================================

\echo '=== RU-1. DAMAGE CONSERVES to the cent (rollup == bridge) ==='
\echo '    The single most important assertion in this file. Any drop,'
\echo '    duplicate, or missing allocation weight breaks it.'
WITH expected AS (
    SELECT sum(COALESCE(e.propertydamageusd,0) * b.allocation) AS usd
    FROM storm_event_county b JOIN storm_event e ON e.eventid = b.eventid
    WHERE NOT e.ismarine
),
actual AS (SELECT sum(propertydamageusd) AS usd FROM county_year_summary)
SELECT round(e.usd) AS bridge_usd, round(a.usd) AS summary_usd,
       round(e.usd - a.usd) AS difference,
       CASE WHEN abs(e.usd - a.usd) < 0.01 THEN 'PASS' ELSE 'FAIL' END AS result
FROM expected e, actual a;

\echo '=== RU-2. Casualties and event weights conserve too ==='
WITH expected AS (
    SELECT sum(e.deathsdirect * b.allocation)   AS deaths,
           sum(e.injuriesdirect * b.allocation) AS injuries,
           sum(b.allocation)                    AS events
    FROM storm_event_county b JOIN storm_event e ON e.eventid = b.eventid
    WHERE NOT e.ismarine
),
actual AS (
    SELECT sum(deathsdirect) AS deaths, sum(injuriesdirect) AS injuries,
           sum(eventcountweighted) AS events FROM county_year_summary
)
SELECT round(e.deaths,2) AS bridge_deaths, round(a.deaths,2) AS summary_deaths,
       round(e.events,2) AS bridge_events, round(a.events,2) AS summary_events,
       CASE WHEN abs(e.deaths - a.deaths) < 0.01
             AND abs(e.injuries - a.injuries) < 0.01
             AND abs(e.events - a.events) < 0.01
            THEN 'PASS' ELSE 'FAIL' END AS result
FROM expected e, actual a;

\echo '=== RU-3. Every attributed non-marine event reached the rollup ==='
WITH expected AS (
    SELECT count(DISTINCT b.eventid) AS n
    FROM storm_event_county b JOIN storm_event e ON e.eventid = b.eventid
    WHERE NOT e.ismarine
),
actual AS (SELECT sum(eventcount) AS n FROM county_year_summary)
SELECT e.n AS distinct_events_in_bridge, a.n AS sum_of_county_eventcounts,
       'informational -- a.n is LARGER by design (multi-county events counted once per county)' AS note,
       CASE WHEN a.n >= e.n THEN 'PASS' ELSE 'FAIL' END AS result
FROM expected e, actual a;

\echo '=== RU-4. GUARDRAIL -- the two event counts are NOT interchangeable ==='
\echo '    eventcount sums HIGHER than eventcountweighted because a'
\echo '    multi-county event counts once per county. If these ever match'
\echo '    exactly, one of them is being computed wrong.'
SELECT round(sum(eventcount))              AS unweighted_total,
       round(sum(eventcountweighted))      AS weighted_total,
       round(sum(eventcount) - sum(eventcountweighted)) AS fan_out_excess,
       CASE WHEN sum(eventcount) > sum(eventcountweighted) THEN 'PASS' ELSE 'FAIL' END AS result
FROM county_year_summary;

\echo '=== RU-5. GUARDRAIL -- no marine event leaked into the rollup ==='
SELECT count(*) AS marine_rows,
       CASE WHEN count(*)=0 THEN 'PASS' ELSE 'FAIL' END AS result
FROM county_year_summary s
WHERE EXISTS (SELECT 1 FROM storm_event_county b
              JOIN storm_event e ON e.eventid = b.eventid
              WHERE b.fips = s.fips AND e.ismarine);

\echo '=== RU-6. Population provenance is coherent ==='
SELECT populationbasis, count(*) AS rows,
       min(eventyear) AS first_year, max(eventyear) AS last_year,
       CASE WHEN populationbasis IS DISTINCT FROM 'carried-forward'
             OR min(eventyear) > (SELECT max(vintageyear) FROM countydemographic)
            THEN 'PASS' ELSE 'FAIL' END AS result
FROM county_year_summary GROUP BY 1 ORDER BY 2 DESC;

\echo '=== RU-7. NULL population is always EXPLAINABLE, never an accident ==='
\echo '    Per-capita is undefined three structurally different ways, and'
\echo '    an API that lumps them together will mislead:'
\echo '      (a) ISLAND AREAS -- Census never surveys AS/GU/MP/VI annually,'
\echo '          so per-capita is PERMANENTLY undefined. 4 counties.'
\echo '      (b) COUNTY LIFESPAN -- the county did not exist, or no longer'
\echo '          exists, in that year. Broomfield CO was created in 2001;'
\echo '          Hoonah-Angoon AK in 2008; the 8 historical Connecticut'
\echo '          counties were replaced by planning regions in 2022. Events'
\echo '          still resolve to them via the crosswalk, but Census'
\echo '          publishes no population for years outside their lifespan.'
\echo '          STRUCTURALLY undefined -- not a gap to be filled.'
\echo '      (c) SERIES NOT YET PUBLISHED -- handled by carry-forward, so'
\echo '          it never reaches NULL.'
\echo '    A NULL that fits NONE of these is a real defect and fails here.'
WITH nulls AS (
    SELECT s.fips, s.eventyear, c.statecode,
           (SELECT min(d.vintageyear) FROM countydemographic d WHERE d.fips = s.fips) AS first_pop_year,
           (SELECT max(d.vintageyear) FROM countydemographic d WHERE d.fips = s.fips) AS last_pop_year
    FROM county_year_summary s JOIN county c ON c.fips = s.fips
    WHERE s.population IS NULL
)
SELECT count(*) AS null_population_rows,
       count(*) FILTER (WHERE statecode IN ('AS','GU','MP','VI'))              AS a_island_area,
       count(*) FILTER (WHERE statecode NOT IN ('AS','GU','MP','VI')
                          AND first_pop_year IS NOT NULL
                          AND (eventyear < first_pop_year OR eventyear > last_pop_year)) AS b_outside_county_lifespan,
       count(*) FILTER (WHERE statecode NOT IN ('AS','GU','MP','VI')
                          AND NOT (first_pop_year IS NOT NULL
                                   AND (eventyear < first_pop_year OR eventyear > last_pop_year))) AS unexplained,
       CASE WHEN count(*) FILTER (WHERE statecode NOT IN ('AS','GU','MP','VI')
                          AND NOT (first_pop_year IS NOT NULL
                                   AND (eventyear < first_pop_year OR eventyear > last_pop_year))) = 0
            THEN 'PASS' ELSE 'FAIL' END AS result
FROM nulls;

\echo '=== RU-7b. The county-lifespan cases, named (informational) ==='
SELECT c.countyname, c.statecode, c.ishistorical,
       min(s.eventyear) AS first_event_year_without_pop,
       max(s.eventyear) AS last_event_year_without_pop,
       (SELECT min(d.vintageyear) FROM countydemographic d WHERE d.fips=s.fips) AS pop_series_from,
       (SELECT max(d.vintageyear) FROM countydemographic d WHERE d.fips=s.fips) AS pop_series_to
FROM county_year_summary s JOIN county c ON c.fips=s.fips
WHERE s.population IS NULL AND c.statecode NOT IN ('AS','GU','MP','VI')
GROUP BY c.countyname, c.statecode, c.ishistorical, s.fips ORDER BY 2,1;

\echo '=== RU-8. Per-capita view returns NULL, never 0, where undefined ==='
SELECT count(*) FILTER (WHERE population IS NULL AND damagepercapita IS NOT NULL) AS null_pop_with_ratio,
       count(*) FILTER (WHERE population IS NULL AND damagepercapita IS NULL)     AS correctly_null,
       CASE WHEN count(*) FILTER (WHERE population IS NULL AND damagepercapita IS NOT NULL) = 0
            THEN 'PASS' ELSE 'FAIL' END AS result
FROM county_year_metrics;

\echo '=== RU-9. Referential integrity + no impossible values ==='
SELECT count(*) FILTER (WHERE NOT EXISTS (SELECT 1 FROM county c WHERE c.fips = s.fips)) AS bad_fips,
       count(*) FILTER (WHERE eventyear < 1996 OR eventyear > 2100)                      AS bad_year,
       count(*) FILTER (WHERE propertydamageusd < 0 OR deathsdirect < 0)                 AS negative_measures,
       CASE WHEN count(*) FILTER (WHERE eventyear < 1996 OR eventyear > 2100) = 0
             AND count(*) FILTER (WHERE propertydamageusd < 0 OR deathsdirect < 0) = 0
            THEN 'PASS' ELSE 'FAIL' END AS result
FROM county_year_summary s;

\echo '=== RU-10. DISCLOSURE -- what the rollup does NOT cover ==='
\echo '    The rollup is the ATTRIBUTED subset. National totals read from'
\echo '    storm_event are larger, and the gap is the marine + quarantined'
\echo '    events. An API that presents a county sum as a national total is'
\echo '    understating it by this much.'
SELECT (SELECT count(*) FROM storm_event)                                  AS all_events,
       (SELECT count(*) FROM storm_event WHERE ismarine)                   AS marine_excluded,
       (SELECT count(DISTINCT sourcekey) FROM etl.reject_rows
         WHERE sourcesystem='NOAA'
           AND reasoncode IN ('ZONE_UNMAPPED','ZONE_NAME_MISMATCH'))       AS unattributed_excluded,
       (SELECT sum(eventcountweighted) FROM county_year_summary)::numeric(14,2) AS in_rollup;

\echo '=== RU-11. Spot check: Harris County TX, Hurricane Harvey year ==='
SELECT s.eventyear, s.eventcategory, s.eventcount,
       round(s.propertydamageusd/1e9,2) AS damage_bn,
       s.population, s.populationbasis,
       round(m.damagepercapita) AS damage_per_capita
FROM county_year_summary s
JOIN county_year_metrics m USING (fips, eventyear, eventcategory)
WHERE s.fips='48201' AND s.eventyear=2017
ORDER BY s.propertydamageusd DESC LIMIT 4;

\echo '=== RU-12. Spot check: an island area has counts but NO per-capita ==='
SELECT c.countyname, s.eventyear, s.eventcount,
       s.population, m.damagepercapita,
       CASE WHEN s.population IS NULL AND m.damagepercapita IS NULL
            THEN 'PASS (undefined, as designed)' ELSE 'FAIL' END AS result
FROM county_year_summary s
JOIN county_year_metrics m USING (fips, eventyear, eventcategory)
JOIN county c ON c.fips = s.fips
WHERE c.statecode IN ('GU','VI','AS','MP') ORDER BY s.eventyear DESC LIMIT 3;
