-- =====================================================================
-- 002_countyfipscrosswalk.sql -- RENAME / MERGE code changes only
--
-- Only codes with exactly ONE successor belong here. Splits/regroups go
-- to seeds/001 as historical county rows. A legacy code is in exactly one
-- of the two -- never both, never neither. (verify/census.sql asserts it.)
--
-- These 5 are the complete in-scope (post-1996) set. Source: Census
-- "Substantial Changes to Counties and County Equivalent Entities:
-- 1970-Present", cross-checked against NWS Service Change Notices.
--
-- MUST run AFTER the county load -- canonicalfips has an FK to county.
--
-- Note on noaaeffective: NWS adopted Shannon->Oglala on 2015-10-01, five
-- months after Census (2015-05-01), so NOAA rows from May-Sept 2015 still
-- carry 46113. Resolution is unconditional, so no date logic is needed to
-- resolve correctly -- the column exists for lineage/auditing.
-- =====================================================================

INSERT INTO countyfipscrosswalk
    (rawfips, canonicalfips, changetype, censuseffective, noaaeffective, note) VALUES
    ('02270','02158','rename','2015-07-01', NULL,        'Wade Hampton Census Area renamed to Kusilvak'),
    ('12025','12086','rename','1997-07-22', NULL,        'Dade County renamed to Miami-Dade County'),
    ('46113','46102','rename','2015-05-01','2015-10-01', 'Shannon County renamed to Oglala Lakota County'),
    ('51515','51019','merge', '2013-07-01', NULL,        'Bedford City merged into Bedford County'),
    ('51560','51005','merge', '2001-07-01', NULL,        'Clifton Forge City merged into Alleghany County')
ON CONFLICT (rawfips) DO NOTHING;
