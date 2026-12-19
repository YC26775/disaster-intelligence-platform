-- =====================================================================
-- verify/noaa.sql -- acceptance tests for the NOAA fact layer.
-- Every `result` must read PASS. Counts are for 1996 only; they will
-- change as more years load, so the count assertions are scoped by year.
-- =====================================================================

\echo '=== 1. Nothing lost: loaded + rejected = raw  (grain: the SOURCE row) ==='
-- No reason-code allowlist any more. Before migration 012 this test had to
-- enumerate the LOAD failure codes by hand, because the one quarantine
-- table also held ATTRIBUTION failures -- events that ARE in storm_event
-- with a NULL facet, and counting those here claimed rows went missing
-- that had not. That hand-maintained list silently miscounted every code
-- added later, which is exactly how the ZONE_* codes first broke this
-- test. The split moved the distinction into the schema, so the correct
-- set is now simply "all of etl.reject_rows" and cannot drift.
SELECT (SELECT count(*) FROM raw.storm_events)                                        AS raw_rows,
       (SELECT count(*) FROM storm_event)                                             AS loaded,
       (SELECT count(DISTINCT sourcekey) FROM etl.reject_rows
         WHERE sourcesystem='NOAA')                                                   AS not_loaded,
       CASE WHEN (SELECT count(*) FROM raw.storm_events)
                 = (SELECT count(*) FROM storm_event)
                 + (SELECT count(DISTINCT sourcekey) FROM etl.reject_rows
                     WHERE sourcesystem='NOAA')
            THEN 'PASS' ELSE 'FAIL' END AS result;

\echo '=== 1b. GUARDRAIL -- nothing in reject_rows actually loaded ==='
-- The property that makes test 1 meaningful, asserted directly instead of
-- trusted: if an event is in reject_rows it must be absent from
-- storm_event. Catches a loader that writes to the wrong table.
SELECT count(*) AS rejected_yet_loaded,
       CASE WHEN count(*)=0 THEN 'PASS' ELSE 'FAIL' END AS result
FROM etl.reject_rows r
JOIN storm_event e ON e.eventid::text = r.sourcekey
WHERE r.sourcesystem='NOAA';

\echo '=== 1c. GUARDRAIL -- everything in unattributed DID load ==='
-- The mirror property. Every unattributed row must be present in
-- storm_event; that is the whole difference between the two tables.
SELECT (SELECT count(*) FROM etl.unattributed WHERE sourcesystem='NOAA') AS unattributed_rows,
       (SELECT count(*) FROM etl.unattributed u
         WHERE u.sourcesystem='NOAA'
           AND NOT EXISTS (SELECT 1 FROM storm_event e
                            WHERE e.eventid::text = u.sourcekey))        AS missing_from_storm_event,
       CASE WHEN (SELECT count(*) FROM etl.unattributed u
                   WHERE u.sourcesystem='NOAA'
                     AND NOT EXISTS (SELECT 1 FROM storm_event e
                                      WHERE e.eventid::text = u.sourcekey)) = 0
            THEN 'PASS' ELSE 'FAIL' END AS result;

\echo '=== 1d. DETECTOR -- no curated event without a raw row (withdrawals) ==='
-- The direction test 1 cannot see. Test 1 compares TOTALS, so a withdrawn
-- event left behind in storm_event would be masked by any newly loaded
-- event -- the counts still add up while the rows are wrong.
--
-- A NOAA year reissue could in principle WITHDRAW an event. raw.storm_events
-- would lose it (rebuild.sh deletes the year before COPY) but the upsert in
-- noaa_01_facts.sql STEP 5 only visits eventids present in the file, so the
-- stale curated row would survive as an orphan.
--
-- This is a DETECTOR, not a regression test: nothing in the loader deletes
-- orphans, by deliberate choice (see the note at the end of
-- noaa_01_facts.sql). There is no evidence NOAA withdraws events -- the
-- archive ships one file per year, so there is no second vintage to diff --
-- and this has measured 0 since it was written. If it ever FAILS, the
-- problem is real, and THEN the anti-join delete is worth adding. Until
-- then this is the cheapest honest answer: measure it, do not assume it.
SELECT count(*) AS curated_events_not_in_raw,
       CASE WHEN count(*)=0 THEN 'PASS' ELSE 'FAIL' END AS result
FROM storm_event e
WHERE NOT EXISTS (SELECT 1 FROM raw.storm_events r WHERE r.event_id = e.eventid);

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

\echo '=== 6. reject_rows breakdown -- LOAD failures only, known codes only ==='
\echo '    The event is NOT in storm_event. Nothing downstream can see it.'
SELECT reasoncode, count(*) AS n,
       CASE WHEN reasoncode IN ('UNMAPPED_FIPS','NAME_CODE_MISMATCH')
            THEN 'PASS' ELSE 'FAIL' END AS result
FROM etl.reject_rows WHERE sourcesystem='NOAA' GROUP BY 1 ORDER BY 2 DESC;

\echo '=== 6b. unattributed breakdown -- ATTRIBUTION failures, known codes only ==='
\echo '    The event IS in storm_event; one attribute is NULL. These events'
\echo '    still count in every aggregate that does not need that attribute.'
\echo '    Marine events are in NEITHER table -- open water is out of SCOPE,'
\echo '    not a failure. See storm_event.ismarine and tests 21 and 23.'
SELECT attribute, reasoncode, count(*) AS n,
       CASE WHEN (attribute, reasoncode) IN (('county','ZONE_UNMAPPED'),
                                             ('county','ZONE_NAME_MISMATCH'),
                                             ('damage','UNPARSEABLE_DAMAGE'))
            THEN 'PASS' ELSE 'FAIL' END AS result
FROM etl.unattributed WHERE sourcesystem='NOAA' GROUP BY 1,2 ORDER BY 3 DESC;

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
\echo '    Uses ismarine, not cz_type=M: the M test alone missed the 43,860'
\echo '    CZ_TYPE=Z events over marine pseudo-states, the larger group.'
SELECT count(*) AS marine_in_bridge,
       CASE WHEN count(*)=0 THEN 'PASS' ELSE 'FAIL' END AS result
FROM storm_event_county b JOIN storm_event e ON e.eventid=b.eventid
WHERE e.ismarine;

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

\echo '=== 21. THE BOOKS CLOSE -- attributed + quarantined + out-of-scope = loaded ==='
\echo '    Three terms, not two. Marine events are OUT OF SCOPE: open water'
\echo '    is in no county, so they are excluded by predicate (ismarine),'
\echo '    NOT quarantined. Quarantining them would have stored 78 MB of'
\echo '    duplicated payload conveying nothing derivable, growing ~3,000'
\echo '    rows a year, and made "correct by nature" the largest entry in a'
\echo '    table that means "something went wrong".'
\echo '    The audit property is unchanged: nothing is unaccounted for.'
WITH t AS (
    SELECT (SELECT count(*) FROM storm_event)                          AS loaded,
           (SELECT count(DISTINCT eventid) FROM storm_event_county)    AS attributed,
           -- attribute='county', not a list of reason codes: the question
           -- is "which events lack a county", and one column answers it
           -- however many codes exist. UNPARSEABLE_DAMAGE is in the same
           -- table but attribute='damage', and 48 of its 50 events ARE
           -- attributed -- counting it here would double-count them.
           (SELECT count(DISTINCT sourcekey) FROM etl.unattributed
             WHERE sourcesystem='NOAA' AND attribute='county')           AS quarantined,
           (SELECT count(*) FROM storm_event WHERE ismarine)           AS out_of_scope
)
SELECT loaded, attributed, quarantined, out_of_scope,
       loaded - attributed - quarantined - out_of_scope AS unaccounted_for,
       CASE WHEN loaded = attributed + quarantined + out_of_scope
            THEN 'PASS' ELSE 'FAIL' END AS result
FROM t;

\echo '=== 22. No event is BOTH attributed and quarantined ==='
\echo '    Catches the stale-reject bug: a rule change rescues an event but'
\echo '    the append-only quarantine keeps the old verdict, and test 21'
\echo '    still balances because the double-count cancels out.'
SELECT count(*) AS attributed_yet_quarantined,
       CASE WHEN count(*)=0 THEN 'PASS' ELSE 'FAIL' END AS result
FROM (SELECT DISTINCT eventid FROM storm_event_county) b
JOIN etl.unattributed j
  ON j.sourcesystem='NOAA' AND j.sourcekey = b.eventid::text
 AND j.attribute = 'county';

\echo '=== 23. Marine is SCOPE -- NEITHER quarantine table holds any ==='
\echo '    Guards against the retired MARINE_NO_COUNTY design coming back,'
\echo '    e.g. by a rebuild against an older loader. Checks both tables:'
\echo '    marine is not a load failure and not an attribution failure, so'
\echo '    it belongs in neither -- it is carried by storm_event.ismarine.'
WITH m AS (
    SELECT (SELECT count(*) FROM storm_event WHERE ismarine) AS marine_events,
           (SELECT count(*) FROM etl.reject_rows
             WHERE sourcesystem='NOAA' AND reasoncode='MARINE_NO_COUNTY') AS in_reject_rows,
           (SELECT count(*) FROM etl.unattributed
             WHERE sourcesystem='NOAA' AND reasoncode='MARINE_NO_COUNTY') AS in_unattributed,
           (SELECT count(*) FROM etl.unattributed u
             WHERE u.sourcesystem='NOAA'
               AND EXISTS (SELECT 1 FROM storm_event e
                            WHERE e.eventid::text=u.sourcekey AND e.ismarine)) AS any_marine_unattributed
)
SELECT marine_events, in_reject_rows, in_unattributed, any_marine_unattributed,
       CASE WHEN in_reject_rows = 0 AND in_unattributed = 0
             AND any_marine_unattributed = 0 AND marine_events > 0
            THEN 'PASS' ELSE 'FAIL' END AS result
FROM m;

\echo '=== 24. GUARDRAIL -- the INFERRED half of ismarine never swallows a real state ==='
\echo '    ismarine has two clauses and they need different standards.'
\echo "    CZ_TYPE='M' is NOAA DECLARING the event marine -- taken at face"
\echo '    value by design. The Z clause is an INFERENCE we make: sourcezone'
\echo '    is NULL, therefore the state was a marine pseudo-code. That is'
\echo '    where a bug in OUR code would show up, so that is what is guarded.'
\echo '    If a real state ever failed to build a zone key, its events would'
\echo '    silently vanish from county analysis as "open water".'
SELECT count(*) AS real_state_events_inferred_marine,
       CASE WHEN count(*)=0 THEN 'PASS' ELSE 'FAIL' END AS result
FROM storm_event e JOIN raw.storm_events r ON r.event_id = e.eventid
WHERE e.sourcecztype='Z' AND e.sourcezone IS NULL
  AND EXISTS (SELECT 1 FROM state s WHERE upper(s.statename) = upper(btrim(r.state)));

\echo '=== 24b. NOAA anomaly watch: CZ_TYPE=M rows filed under a real state ==='
\echo '    Informational only -- this test has no pass/fail verdict, and the'
\echo '    word is spelled out nowhere above because rebuild.sh greps this'
\echo '    log for it. 7,512 of 7,513 marine rows'
\echo '    use a marine pseudo-state; exactly ONE does not -- event 5269674,'
\echo "    a 2001 waterspout filed as FLORIDA / SANTA ROSA (12113). It is a'"
\echo '    NOAA filing error, not ours, and it is inert: no damage, no'
\echo '    casualties, so no total moves whether it is counted or not. It'
\echo '    keeps FIPS NULL because migration 003 forbids a non-C row from'
\echo '    carrying a county, which is the right rule to keep for one row.'
\echo '    Printed every run so a future file adding more gets noticed.'
SELECT e.eventid, r.state, r.cz_name,
       LPAD(r.state_fips::text,2,'0') || LPAD(r.cz_fips::text,3,'0') AS implied_fips,
       r.event_type, e.propertydamageusd, e.deathsdirect
FROM storm_event e JOIN raw.storm_events r ON r.event_id = e.eventid
WHERE e.sourcecztype='M'
  AND EXISTS (SELECT 1 FROM state s WHERE upper(s.statename) = upper(btrim(r.state)))
ORDER BY e.eventid;

\echo '=== 25. ZONE RESOLUTION -- provenance breakdown (informational) ==='
SELECT COALESCE(zoneresolution,'(county-coded)') AS zoneresolution,
       count(DISTINCT eventid) AS events, count(*) AS bridge_rows
FROM storm_event_county GROUP BY 1 ORDER BY 2 DESC;

\echo '=== 26. GUARDRAIL -- normalisation collapsed no distinct zone names ==='
\echo '    Any collision here must ALSO exist in the raw names, i.e. be a'
\echo '    genuine NWS split sharing a name (ID Caribou Range, PA Bucks).'
\echo '    A collision the normaliser INVENTED would mean tier C could'
\echo '    re-key an event onto the wrong zone.'
WITH k AS (
    SELECT statecode, zone,
           upper(regexp_replace(min(zonename),'[^A-Za-z0-9]','','g')) AS raw_key,
           etl.zone_name_key(min(zonename))                           AS norm_key
    FROM zone_county_crosswalk GROUP BY statecode, zone
),
norm_dup AS (SELECT statecode, norm_key FROM k GROUP BY 1,2 HAVING count(*)>1),
raw_dup  AS (SELECT statecode, raw_key  FROM k GROUP BY 1,2 HAVING count(*)>1)
SELECT (SELECT count(*) FROM norm_dup) AS collisions_after_normalising,
       (SELECT count(*) FROM raw_dup)  AS collisions_already_in_source,
       CASE WHEN (SELECT count(*) FROM norm_dup) = (SELECT count(*) FROM raw_dup)
            THEN 'PASS' ELSE 'FAIL' END AS result;

\echo '=== 27. GUARDRAIL -- tier C never re-keyed onto an ambiguous name ==='
SELECT count(*) AS renumbered_with_ambiguous_name,
       CASE WHEN count(*)=0 THEN 'PASS' ELSE 'FAIL' END AS result
FROM storm_event_county b
JOIN storm_event e         ON e.eventid = b.eventid
JOIN raw.storm_events r    ON r.event_id = e.eventid
WHERE b.zoneresolution = 'renumbered'
  AND (SELECT count(*) FROM (
          SELECT statecode, zone FROM zone_county_crosswalk
          GROUP BY statecode, zone
          HAVING statecode = left(e.sourcezone,2)
             AND etl.zone_name_key(min(zonename)) = etl.zone_name_key(r.cz_name)
       ) t) <> 1;

\echo '=== 28. PER-CAPITA COVERAGE -- the blind spots are a CLOSED, KNOWN set ==='
\echo '    A county-attributed event whose county has no population for that'
\echo '    year yields NULL per-capita. Test 14 uses an INNER JOIN and so'
\echo '    cannot see these at all. Three causes exist and all three are'
\echo '    disclosed in the design doc (Appendix A.3, Known gaps):'
\echo '      A island areas  -- Census publishes no annual series (AS/GU/MP/VI)'
\echo '      B CT 2020+      -- events use the 8 legacy counties, but from 2020'
\echo '                         Census publishes only the 9 planning regions'
\echo '      C pre-creation  -- the NWS zone file is PRESENT-DAY geography, so a'
\echo '                         zone event predating a county attributes to it'
\echo '                         (08014 Broomfield 2001, 02105 Hoonah-Angoon 2007)'
\echo '    A is GU 302 + VI 179; AS and MP have counties but no events.'
\echo '    This asserts the exact counts. It fails if the set GROWS -- which'
\echo '    is the real risk: a new vintage or zone file silently widening the'
\echo '    blind spot with nothing erroring.'
WITH gap AS (
    SELECT b.fips, c.statecode, c.ishistorical,
           EXTRACT(YEAR FROM e.begindatetime)::int AS yr
    FROM storm_event_county b
    JOIN storm_event e ON e.eventid = b.eventid
    JOIN county c      ON c.fips    = b.fips
    LEFT JOIN countydemographic d
           ON d.fips = b.fips
          AND d.vintageyear = EXTRACT(YEAR FROM e.begindatetime)::int
    WHERE d.fips IS NULL
      AND EXTRACT(YEAR FROM e.begindatetime) BETWEEN 1996 AND 2025
),
cls AS (
    SELECT CASE
             WHEN statecode IN ('AS','GU','MP','VI')  THEN 'A island areas'
             WHEN statecode = 'CT' AND ishistorical   THEN 'B CT legacy 2020+'
             ELSE                                          'C pre-creation'
           END AS gap_class,
           count(DISTINCT fips) AS counties, min(yr) AS min_yr, max(yr) AS max_yr,
           count(*) AS bridge_rows
    FROM gap GROUP BY 1
)
-- Split: the CLASS and the COUNTY COUNT are the structural claim --
-- exactly three causes, over a fixed set of counties -- and that gates
-- the build. bridge_rows counts EVENTS on those counties, which grows
-- with every NOAA re-issue, so it only reports.
SELECT gap_class, counties, min_yr, max_yr, bridge_rows,
       CASE WHEN (gap_class,counties) IN (
                 ('A island areas',    4),
                 ('B CT legacy 2020+', 8),
                 ('C pre-creation',    2))
            THEN 'PASS' ELSE 'FAIL' END AS result,
       CASE WHEN (gap_class,bridge_rows) IN (
                 ('A island areas',    481),
                 ('B CT legacy 2020+', 1466),
                 ('C pre-creation',    151))
            THEN 'PASS' ELSE 'DRIFT' END AS rows_vs_2026_03
FROM cls ORDER BY gap_class;

\echo '--- 28b. PINNED: total rows without population, 2098 at 2026-03 ---'
-- "No fourth cause" is asserted by 28 above, which gates. This is the
-- magnitude, which moves with the event data.
SELECT count(*) FILTER (WHERE d.fips IS NULL) AS rows_without_population,
       CASE WHEN count(*) FILTER (WHERE d.fips IS NULL) = 2098
            THEN 'PASS' ELSE 'DRIFT' END AS result
FROM storm_event_county b
JOIN storm_event e ON e.eventid = b.eventid
LEFT JOIN countydemographic d
       ON d.fips = b.fips AND d.vintageyear = EXTRACT(YEAR FROM e.begindatetime)::int
WHERE EXTRACT(YEAR FROM e.begindatetime) BETWEEN 1996 AND 2025;

\echo '=== 29. CONNECTICUT -- the two geographies never meet (structural) ==='
\echo '    All CT events sit on the 8 legacy counties; the 9 planning regions'
\echo '    receive none. WHERE NOT ishistorical therefore erases Connecticut'
\echo '    from every ranking. Asserted so the day a town->region bridge lands'
\echo '    and this stops being true, the build says so.'
-- The structural claim is the ZERO: not one event reaches a planning
-- region. That gates. How many sit on the legacy counties grows with
-- the event data, so it reports separately.
SELECT
    count(DISTINCT b.eventid) FILTER (WHERE c.ishistorical)     AS events_on_legacy_counties,
    count(DISTINCT b.eventid) FILTER (WHERE NOT c.ishistorical) AS events_on_planning_regions,
    CASE WHEN count(DISTINCT b.eventid) FILTER (WHERE NOT c.ishistorical) = 0
         THEN 'PASS' ELSE 'FAIL' END AS result,
    CASE WHEN count(DISTINCT b.eventid) FILTER (WHERE c.ishistorical) = 6542
         THEN 'PASS' ELSE 'DRIFT' END AS legacy_count_vs_2026_03
FROM storm_event_county b
JOIN county c ON c.fips = b.fips
WHERE c.statecode = 'CT';
