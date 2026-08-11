-- =====================================================================
-- verify/noaa.sql -- acceptance tests for the NOAA fact layer.
-- Every `result` must read PASS. Counts are for 1996 only; they will
-- change as more years load, so the count assertions are scoped by year.
-- =====================================================================

\echo '=== 1. Nothing lost: loaded + rejected = raw ==='
-- Only LOAD failures belong in this reconciliation. UNPARSEABLE_DAMAGE and
-- the ZONE_* codes are ATTRIBUTION failures: the event IS in storm_event
-- (with NULL damage or NULL fips), so counting them here would claim rows
-- went missing that did not. An explicit allowlist, not a NOT IN list --
-- the latter silently miscounts every reason code added later, which is
-- exactly how the zone codes first broke this test.
SELECT (SELECT count(*) FROM raw.storm_events)                                        AS raw_rows,
       (SELECT count(*) FROM storm_event)                                             AS loaded,
       (SELECT count(DISTINCT sourcekey) FROM etl.reject_rows
         WHERE sourcesystem='NOAA'
           AND reasoncode IN ('UNMAPPED_FIPS','NAME_CODE_MISMATCH'))                  AS not_loaded,
       CASE WHEN (SELECT count(*) FROM raw.storm_events)
                 = (SELECT count(*) FROM storm_event)
                 + (SELECT count(DISTINCT sourcekey) FROM etl.reject_rows
                     WHERE sourcesystem='NOAA'
                       AND reasoncode IN ('UNMAPPED_FIPS','NAME_CODE_MISMATCH'))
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

\echo '=== 6. Quarantine breakdown -- only known categories ==='
\echo '    LOAD failures: UNMAPPED_FIPS, NAME_CODE_MISMATCH (row not in storm_event)'
\echo '    ATTRIBUTION failures: UNPARSEABLE_DAMAGE, ZONE_* (row loaded, one facet failed)'
SELECT reasoncode, count(*) AS n,
       CASE WHEN reasoncode IN ('UNMAPPED_FIPS','NAME_CODE_MISMATCH',
                                'UNPARSEABLE_DAMAGE','ZONE_UNMAPPED','ZONE_NAME_MISMATCH')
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
       -- 3dp, NOT 1dp: rounding 99.994 to "100.0" made me claim Drought and
       -- Heat had zero county coverage when they have 5 and 12 events.
       round(100.0*count(*) FILTER (WHERE e.sourcecztype<>'C')/count(*),3) AS pct_invisible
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

\echo '=== 15. ZONE BRIDGE -- conservation: no double counting =========='
\echo '    SUM(damage x allocation) over the bridge MUST equal SUM(damage)'
\echo '    over the events it covers. This is what makes fan-out safe.'
SELECT round(sum(b.allocation),6) AS total_allocation,
       count(DISTINCT b.eventid)  AS events_attributed,
       CASE WHEN abs(sum(b.allocation) - count(DISTINCT b.eventid)) < 0.001
            THEN 'PASS' ELSE 'FAIL' END AS result
FROM storm_event_county b;

\echo '=== 16. ZONE BRIDGE -- every event allocates to exactly 1.0 ==='
SELECT count(*) AS events_not_summing_to_one,
       CASE WHEN (SELECT count(*) FROM storm_event_county) = 0 THEN 'FAIL (bridge empty)'
            WHEN count(*)=0 THEN 'PASS' ELSE 'FAIL' END AS result
FROM (SELECT eventid, sum(allocation) AS a FROM storm_event_county
      GROUP BY eventid HAVING abs(sum(allocation)-1.0) > 0.000001) t;

\echo '=== 17. ZONE BRIDGE -- damage conservation in dollars ==='
-- Single pass. The earlier three-correlated-subquery form fanned out
-- parallel workers and hit the container's 64 MB /dev/shm.
WITH per_event AS (
    SELECT e.eventid, e.propertydamageusd AS dmg, sum(b.allocation) AS alloc
    FROM storm_event e
    JOIN storm_event_county b ON b.eventid = e.eventid
    WHERE e.propertydamageusd IS NOT NULL
    GROUP BY e.eventid, e.propertydamageusd
)
SELECT sum(dmg)                    AS event_total,
       round(sum(dmg * alloc))     AS bridge_total,
       CASE WHEN count(*) = 0 THEN 'FAIL (bridge empty)'
            WHEN abs(sum(dmg * alloc) - sum(dmg)) < 1000 THEN 'PASS'
            ELSE 'FAIL' END        AS result
FROM per_event;

\echo '=== 18. ZONE BRIDGE -- marine events never attributed to a county ==='
SELECT count(*) AS marine_in_bridge,
       CASE WHEN count(*)=0 THEN 'PASS' ELSE 'FAIL' END AS result
FROM storm_event_county b JOIN storm_event e ON e.eventid=b.eventid
WHERE e.sourcecztype='M';

\echo '=== 19. ZONE BRIDGE -- attribution coverage (informational) ==='
SELECT e.sourcecztype,
       count(*) AS events,
       count(*) FILTER (WHERE EXISTS (SELECT 1 FROM storm_event_county b WHERE b.eventid=e.eventid)) AS attributed,
       round(100.0*count(*) FILTER (WHERE EXISTS (SELECT 1 FROM storm_event_county b WHERE b.eventid=e.eventid))/count(*),1) AS pct
FROM storm_event e GROUP BY 1 ORDER BY 1;

\echo '=== 20. ZONE BRIDGE -- county coverage before vs after ==='
SELECT (SELECT count(*) FROM storm_event WHERE sourcecztype='C' AND fips IS NOT NULL) AS county_coded_only,
       (SELECT count(DISTINCT eventid) FROM storm_event_county)                      AS with_zone_bridge,
       (SELECT count(DISTINCT eventid) FROM storm_event_county)
     - (SELECT count(*) FROM storm_event WHERE sourcecztype='C' AND fips IS NOT NULL) AS events_gained;
