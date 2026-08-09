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
-- Loaded by TRUNCATE + COPY, not upsert: OpenFEMA publishes one complete
-- file, so a full replace is both simpler and genuinely idempotent (it
-- also removes rows FEMA has withdrawn, which an upsert would leave
-- behind as phantoms).
-- =====================================================================

CREATE TABLE IF NOT EXISTS raw.fema_declarations (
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
    last_ia_filing_date        TIMESTAMP,
    incident_id                TEXT,
    region                     INTEGER,
    designated_incident_types  TEXT,
    last_refresh               TIMESTAMP,
    hash_id                    TEXT,
    id                         TEXT NOT NULL PRIMARY KEY
);

-- Full replace. Safe to re-run; rebuild.sh COPYs immediately after.
TRUNCATE raw.fema_declarations;
