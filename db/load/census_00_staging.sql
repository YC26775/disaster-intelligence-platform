-- =====================================================================
-- census_00_staging.sql -- staging tables for the Census raw files
--
-- Every column is TEXT: staging mirrors the file, casting happens in the
-- transform step so a bad value fails loudly there instead of silently at
-- COPY time. UNLOGGED because these are scratch -- they are dropped by
-- census_04_cleanup.sql once the dimensions are built.
--
-- Populated by rebuild.sh via `\copy ... FROM STDIN` (the container has no
-- mount, so files are piped in from the host).
-- =====================================================================

BEGIN;

-- On a fresh database every DROP ... IF EXISTS emits a NOTICE. They are
-- harmless but they bury real errors in the output, so quiet them here.
SET LOCAL client_min_messages = warning;

DROP TABLE IF EXISTS staging_state_ansi;
CREATE UNLOGGED TABLE staging_state_ansi (
    statecode TEXT, statefips TEXT, statens TEXT, statename TEXT
);

-- Hierarchical: rows with statefips '00' are the region/division HEADERS
-- that carry the names; rows with a real statefips carry the membership.
DROP TABLE IF EXISTS staging_state_geocodes;
CREATE UNLOGGED TABLE staging_state_geocodes (
    region TEXT, division TEXT, statefips TEXT, name TEXT
);

DROP TABLE IF EXISTS staging_gazetteer_county;
CREATE UNLOGGED TABLE staging_gazetteer_county (
    usps TEXT, geoid TEXT, geoidfq TEXT, ansicode TEXT, name TEXT,
    aland TEXT, awater TEXT, aland_sqmi TEXT, awater_sqmi TEXT,
    intptlat TEXT, intptlong TEXT
);

-- CO-99-10 is a fixed-layout TXT with banner lines, not a CSV. Land it one
-- line per row and parse in the transform. The \copy uses control-char
-- delimiters/quotes so that nothing in the text is ever treated as one.
DROP TABLE IF EXISTS staging_co9910_raw;
CREATE UNLOGGED TABLE staging_co9910_raw (line TEXT);

-- The three PEP CSVs are pre-cut on the host to the columns we need
-- (SUMLEV, STATE, COUNTY, then one POPESTIMATE column per owned year).
-- Verified safe: zero double-quotes in all three files, so no field can
-- contain an embedded comma.
DROP TABLE IF EXISTS staging_pep_v2010;
CREATE UNLOGGED TABLE staging_pep_v2010 (
    sumlev TEXT, state TEXT, county TEXT,
    pop2000 TEXT, pop2001 TEXT, pop2002 TEXT, pop2003 TEXT, pop2004 TEXT,
    pop2005 TEXT, pop2006 TEXT, pop2007 TEXT, pop2008 TEXT, pop2009 TEXT
);

DROP TABLE IF EXISTS staging_pep_v2020;
CREATE UNLOGGED TABLE staging_pep_v2020 (
    sumlev TEXT, state TEXT, county TEXT,
    pop2010 TEXT, pop2011 TEXT, pop2012 TEXT, pop2013 TEXT, pop2014 TEXT,
    pop2015 TEXT, pop2016 TEXT, pop2017 TEXT, pop2018 TEXT, pop2019 TEXT
);

DROP TABLE IF EXISTS staging_pep_v2025;
CREATE UNLOGGED TABLE staging_pep_v2025 (
    sumlev TEXT, state TEXT, county TEXT,
    pop2020 TEXT, pop2021 TEXT, pop2022 TEXT, pop2023 TEXT,
    pop2024 TEXT, pop2025 TEXT
);

COMMIT;
