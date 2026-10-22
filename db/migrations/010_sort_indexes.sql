-- =====================================================================
-- 010_sort_indexes.sql -- indexes for server-side sorting in /events.
--
-- The Explorer originally sorted client-side, within the current page,
-- which is a different (and much weaker) thing than sorting the result
-- set. Making the sort real moves ORDER BY into Postgres, and without an
-- index that is a parallel sequential scan over 1.8M rows: measured at
-- 373 ms for "costliest events, all years", which is inside the 500 ms
-- budget but spends most of it.
--
-- Both indexes are PARTIAL on `NOT ismarine`, because every Explorer
-- query excludes marine events by default -- that is the same predicate,
-- so the index stays small and matches the query exactly.
--
-- eventid is the tiebreaker column in both, so a sort is TOTAL. Without
-- it, two events with identical damage have no defined order and can
-- swap between pages, making rows appear twice or vanish while paging.
-- =====================================================================

BEGIN;

CREATE INDEX IF NOT EXISTS storm_event_damage_sort_idx
    ON storm_event (propertydamageusd DESC NULLS LAST, eventid)
    WHERE NOT ismarine;

CREATE INDEX IF NOT EXISTS storm_event_deaths_sort_idx
    ON storm_event (((deathsdirect + deathsindirect)) DESC, eventid)
    WHERE NOT ismarine;

COMMIT;

ANALYZE storm_event;
