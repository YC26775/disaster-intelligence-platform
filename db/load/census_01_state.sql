-- =====================================================================
-- census_01_state.sql -- staging -> state    (expect 57 rows)
--
-- Two sources joined on StateFIPS:
--   national_state2020.txt   -> code, FIPS, name        (all 57)
--   state-geocodes-v2025.csv -> region, division        (51: states + DC)
--
-- The geocodes file is hierarchical: rows with statefips='00' are header
-- rows carrying the region/division NAMES, so the names are derived from
-- the file itself rather than hardcoded. The 6 territories are absent from
-- it, which is why their region/division are NULL -- that is correct, not
-- a gap to be filled in.
-- =====================================================================

BEGIN;

INSERT INTO state (statecode, statefips, statename, censusregion, censusdivision)
SELECT
    btrim(a.statecode),
    LPAD(btrim(a.statefips), 2, '0'),
    btrim(a.statename),
    -- "Northeast Region" -> "Northeast"
    regexp_replace(r.name, '\s+Region$',   ''),
    -- "New England Division" -> "New England"
    regexp_replace(d.name, '\s+Division$', '')
FROM staging_state_ansi a
LEFT JOIN staging_state_geocodes g
       ON LPAD(btrim(g.statefips),2,'0') = LPAD(btrim(a.statefips),2,'0')
      AND btrim(g.statefips) <> '00'
LEFT JOIN staging_state_geocodes r
       ON btrim(r.region) = btrim(g.region)
      AND btrim(r.division) = '0'
      AND btrim(r.statefips) = '00'
LEFT JOIN staging_state_geocodes d
       ON btrim(d.region)   = btrim(g.region)
      AND btrim(d.division) = btrim(g.division)
      AND btrim(d.division) <> '0'
      AND btrim(d.statefips) = '00'
ON CONFLICT (statecode) DO UPDATE SET
    statefips      = EXCLUDED.statefips,
    statename      = EXCLUDED.statename,
    censusregion   = EXCLUDED.censusregion,
    censusdivision = EXCLUDED.censusdivision;

COMMIT;
