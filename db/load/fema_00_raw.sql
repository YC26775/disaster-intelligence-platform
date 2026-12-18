-- =====================================================================
-- fema_00_raw.sql -- landing table for the OpenFEMA source file
--
-- A raw table is a MIRROR of the file: same columns, same order, same
-- values, nothing cleaned. All text/int/timestamp -- no CHECKs, no FKs, no
-- business rules. Anything wrong with the source stays wrong here and is
-- dealt with in the transform, so `raw` always answers "what did FEMA
-- actually send us?"
--
-- Column ORDER must match the CSV exactly -- COPY is positional and
-- ignores the header names (the file is camelCase, the table snake_case).
--
-- Loaded by DROP + CREATE + COPY, not upsert: OpenFEMA publishes one
-- complete file, so a full replace is both simpler and genuinely
-- idempotent (it also removes rows FEMA has withdrawn, which an upsert
-- would leave behind as phantoms).
--
-- WHY DROP RATHER THAN TRUNCATE. Because COPY is positional, the table's
-- physical column order IS the contract with the file. `CREATE TABLE IF
-- NOT EXISTS` + TRUNCATE cannot honour that when FEMA adds a column: the
-- DDL below would describe the new shape while an existing database kept
-- the old one, and `ALTER TABLE ... ADD COLUMN` can only append, never
-- insert at position 22. Dropping costs nothing -- this table is a
-- mirror that is refilled on the very next statement -- and it
-- guarantees the running table always matches this file exactly.
--
-- 2026-12: FEMA added `declarationRequestDate` at position 22. Any
-- database built before that has the 28-column shape; the drop is what
-- migrates it.
-- =====================================================================

DROP TABLE IF EXISTS raw.fema_declarations;

CREATE TABLE raw.fema_declarations (
    fema_declaration_string    TEXT,
    disaster_number            INTEGER,
    state                      TEXT,
    declaration_type           TEXT,
    declaration_date           TIMESTAMP,
    fy_declared                INTEGER,
    incident_type              TEXT,
    declaration_title          TEXT,
    ih_program_declared        INTEGER,
    ia_program_declared        INTEGER,
    pa_program_declared        INTEGER,
    hm_program_declared        INTEGER,
    incident_begin_date        TIMESTAMP,
    incident_end_date          TIMESTAMP,
    disaster_closeout_date     TIMESTAMP,
    tribal_request             INTEGER,
    fips_state_code            TEXT,
    fips_county_code           TEXT,
    place_code                 TEXT,
    designated_area            TEXT,
    declaration_request_number INTEGER,
    declaration_request_date   TIMESTAMP,
    last_ia_filing_date        TIMESTAMP,
    incident_id                TEXT,
    region                     INTEGER,
    designated_incident_types  TEXT,
    last_refresh               TIMESTAMP,
    hash_id                    TEXT,
    id                         TEXT NOT NULL PRIMARY KEY
);

-- The table is created empty by the statement above; rebuild.sh COPYs
-- into it immediately after. No TRUNCATE is needed any more.
