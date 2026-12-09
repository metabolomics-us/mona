-- Lookup indexes behind the public search endpoints (/rest/spectra/search). Typical queries
-- filter by compound InChIKey, SPLASH or compound name, then join back to spectrum. These exist
-- on production (created by hand); this script keeps code and prod in sync.
--
-- Built NON-concurrently on purpose: CREATE INDEX CONCURRENTLY waits for every older open
-- transaction, and on prod it stalled for hours behind the download-scheduler's long export
-- transaction (one open for 31 h was seen). These tables are small enough for a plain build, so we
-- take the brief lock instead and give up quickly if it cannot be had. Re-run if a lock times out.
-- Every statement is idempotent (IF NOT EXISTS, matches by name only).

SET lock_timeout = '5s';

CREATE INDEX IF NOT EXISTS compound_inchi_key_btree_idx ON compound (inchi_key);
CREATE INDEX IF NOT EXISTS splash_splash_idx ON splash (splash);
CREATE INDEX IF NOT EXISTS name_name_idx ON name (name);

ANALYZE compound;
ANALYZE splash;
ANALYZE name;

-- OPTIONAL, NOT created on prod and not required: equality-only lookups of a compound metadata
-- value. Large table, so a plain build blocks writes to metadata while it runs; only run it in a
-- maintenance window.
-- CREATE INDEX IF NOT EXISTS metadata_compound_value_hash_idx
--     ON metadata USING hash (value) WHERE compound_metadata_id IS NOT NULL;
