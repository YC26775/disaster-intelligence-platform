-- =====================================================================
-- verify/noaa.sql -- acceptance tests for the NOAA fact layer.
-- Every `result` must read PASS. Counts are for 1996 only; they will
-- change as more years load, so the count assertions are scoped by year.
-- =====================================================================

\echo '=== 1. Nothing lost: loaded + rejected = raw ==='
SELECT (SELECT count(*) FROM raw.storm_events)                                        AS raw_rows,
       (SELECT count(*) FROM storm_event)                                             AS loaded,
       (SELECT count(DISTINCT sourcekey) FROM etl.reject_rows
         WHERE sourcesystem='NOAA' AND reasoncode <> 'UNPARSEABLE_DAMAGE')            AS rejected,
       CASE WHEN (SELECT count(*) FROM raw.storm_events)
                 = (SELECT count(*) FROM storm_event)
                 + (SELECT count(DISTINCT sourcekey) FROM etl.reject_rows
                     WHERE sourcesystem='NOAA' AND reasoncode <> 'UNPARSEABLE_DAMAGE')
            THEN 'PASS' ELSE 'FAIL' END AS result;

\echo '=== 2. GUARDRAIL -- zone/marine events carry NO county ==='
SELECT count(*) AS noncounty_rows_with_fips,
       CASE WHEN count(*)=0 THEN 'PASS' ELSE 'FAIL' END AS result
FROM storm_event WHERE sourcecztype <> 'C' AND fips IS NOT NULL;

\echo '=== 3. GUARDRAIL -- no old FIPS survived (crosswalk resolution worked) ==='
SELECT count(*) AS leaked_old_codes,
       CASE WHEN count(*)=0 THEN 'PASS' ELSE 'FAIL' END AS result
FROM storm_event e JOIN countyfipscrosswalk x ON x.rawfips = e.fips;

\echo '=== 4. GUARDRAIL -- fipssource agrees with whether a county was assigned ==='
SELECT count(*) AS inconsistent,
       CASE WHEN count(*)=0 THEN 'PASS' ELSE 'FAIL' END AS result
FROM storm_event
WHERE (fips IS NULL AND fipssource <> 'none') OR (fips IS NOT NULL AND fipssource = 'none');

\echo '=== 5. Event taxonomy fully mapped (no Unclassified labels) ==='
SELECT count(*) AS unclassified_labels,
       CASE WHEN count(*)=0 THEN 'PASS' ELSE 'FAIL' END AS result
FROM event_type WHERE normalizedcategory = 'Unclassified';
SELECT noaalabel FROM event_type WHERE normalizedcategory='Unclassified' ORDER BY 1;

\echo '=== 6. Quarantine breakdown -- only the three known categories ==='
SELECT reasoncode, count(*) AS n,
       CASE WHEN reasoncode IN ('UNMAPPED_FIPS','NAME_CODE_MISMATCH','UNPARSEABLE_DAMAGE')
            THEN 'PASS' ELSE 'FAIL' END AS result
FROM etl.reject_rows WHERE sourcesystem='NOAA' GROUP BY 1 ORDER BY 2 DESC;

\echo '=== 7. Quarantined geography -- expect only PR(99xxx) and AK zone-as-C ==='
SELECT rawpayload->>'state' AS state,
       count(*) AS n_events, count(DISTINCT rawpayload->>'cz_name') AS n_names
FROM etl.reject_rows
WHERE sourcesystem='NOAA' AND reasoncode='UNMAPPED_FIPS'
GROUP BY 1 ORDER BY n_events DESC;

\echo '=== 8. THE OKLAHOMA BUG -- zone numbers rescued by name, not silently mis-placed ==='
\echo '    Every one of these would otherwise load onto the WRONG county.'
SELECT e.fipssource, count(*) AS n_events,
       CASE WHEN e.fipssource='name' THEN 'rescued via unambiguous name match' END AS note
FROM storm_event e JOIN county c ON c.fips=e.fips
WHERE c.statecode='OK' AND e.fipssource='name'
GROUP BY 1;
SELECT c.countyname AS resolved_to, r.cz_name AS noaa_said, count(*) AS n
FROM storm_event e
JOIN county c ON c.fips=e.fips
JOIN raw.storm_events r ON r.event_id=e.eventid
WHERE e.fipssource='name' AND c.statecode='OK'
GROUP BY 1,2 ORDER BY 1 LIMIT 10;

\echo '=== 9. Damage: NULL (unrecorded) stays distinct from 0 (recorded zero) ==='
SELECT count(*) FILTER (WHERE propertydamageusd IS NULL) AS unrecorded_null,
       count(*) FILTER (WHERE propertydamageusd = 0)     AS recorded_zero,
       count(*) FILTER (WHERE propertydamageusd > 0)     AS has_damage,
       CASE WHEN count(*) FILTER (WHERE propertydamageusd = 0) > 0
             AND count(*) FILTER (WHERE propertydamageusd IS NULL) > 0
            THEN 'PASS' ELSE 'FAIL' END AS result
FROM storm_event;

\echo '=== 10. Damage magnitudes parsed correctly (K/M/B suffixes) ==='
SELECT r.damage_property AS raw, e.propertydamageusd AS parsed,
       CASE WHEN (r.damage_property='2.5M' AND e.propertydamageusd=2500000)
              OR (r.damage_property LIKE '%K' AND e.propertydamageusd =
                   round(left(r.damage_property,-1)::numeric*1000))
              OR (r.damage_property LIKE '%M' AND e.propertydamageusd =
                   round(left(r.damage_property,-1)::numeric*1000000))
              OR (r.damage_property LIKE '%B' AND e.propertydamageusd =
                   round(left(r.damage_property,-1)::numeric*1000000000))
            THEN 'PASS' ELSE 'FAIL' END AS result
FROM storm_event e JOIN raw.storm_events r ON r.event_id=e.eventid
-- Must match the WELL-FORMED shape, not just the suffix: 44 rows carry a
-- bare 'K' with no number, and left('K',-1) is '' -> numeric cast throws.
-- Those rows are correctly quarantined as UNPARSEABLE_DAMAGE by the loader
-- and must not be asserted against here.
WHERE r.damage_property ~ '^[0-9]*\.?[0-9]+[KMB]$'
ORDER BY e.propertydamageusd DESC LIMIT 6;

\echo '=== 11. Referential integrity ==='
SELECT 'orphan county fk' AS check, count(*) AS n,
       CASE WHEN count(*)=0 THEN 'PASS' ELSE 'FAIL' END AS result
FROM storm_event e LEFT JOIN county c ON c.fips=e.fips WHERE e.fips IS NOT NULL AND c.fips IS NULL
UNION ALL SELECT 'orphan episode fk', count(*),
       CASE WHEN count(*)=0 THEN 'PASS' ELSE 'FAIL' END
FROM storm_event e LEFT JOIN storm_episode ep ON ep.episodeid=e.episodeid
WHERE e.episodeid IS NOT NULL AND ep.episodeid IS NULL
UNION ALL SELECT 'events with no type', count(*),
       CASE WHEN count(*)=0 THEN 'PASS' ELSE 'FAIL' END
FROM storm_event e LEFT JOIN event_type t ON t.eventtypeid=e.eventtypeid WHERE t.eventtypeid IS NULL;

\echo '=== 12. Timestamps parsed and in range ==='
SELECT min(begindatetime)::date AS earliest, max(begindatetime)::date AS latest,
       count(*) FILTER (WHERE enddatetime < begindatetime) AS end_before_begin,
       CASE WHEN min(begindatetime) >= '1996-01-01'
             AND count(*) FILTER (WHERE enddatetime < begindatetime) = 0
            THEN 'PASS' ELSE 'FAIL' END AS result
FROM storm_event;

\echo '=== 13. COVERAGE BIAS (informational) -- categories invisible at county grain ==='
\echo '    These load with FIPS NULL, so county rankings show ZERO of them.'
SELECT t.normalizedcategory,
       count(*) FILTER (WHERE e.sourcecztype='C')  AS county_events,
       count(*) FILTER (WHERE e.sourcecztype<>'C') AS zone_marine_events,
       round(100.0*count(*) FILTER (WHERE e.sourcecztype<>'C')/count(*),1) AS pct_invisible
FROM storm_event e JOIN event_type t ON t.eventtypeid=e.eventtypeid
GROUP BY 1 HAVING count(*) > 100 ORDER BY pct_invisible DESC;

\echo '=== 14. Per-capita path works end to end (county x year x population) ==='
SELECT d.vintageyear AS yr, c.countyname, s.statecode, d.population,
       count(*) AS events_that_year,
       round(1000000.0*count(*)/d.population, 1) AS events_per_million
FROM storm_event e
JOIN county c ON c.fips = e.fips
JOIN state s ON s.statecode = c.statecode
JOIN countydemographic d ON d.fips = e.fips
                        AND d.vintageyear = EXTRACT(YEAR FROM e.begindatetime)::int
WHERE e.sourcecztype = 'C'
GROUP BY 1,2,3,4 ORDER BY events_that_year DESC LIMIT 5;
