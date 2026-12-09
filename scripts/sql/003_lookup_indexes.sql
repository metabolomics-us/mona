-- Lookup indexes behind the public search endpoints (/rest/spectra/search). Typical queries
-- filter by compound InChIKey, SPLASH, compound name or a compound metadata value, then join back
-- to spectrum. These were created by hand on production; this script keeps code and prod in sync.
-- Every statement is idempotent. Run with psql in autocommit (no BEGIN/COMMIT) because
-- CONCURRENTLY cannot run inside a transaction.

CREATE INDEX CONCURRENTLY IF NOT EXISTS compound_inchi_key_idx
    ON compound (inchi_key);

CREATE INDEX CONCURRENTLY IF NOT EXISTS splash_splash_idx
    ON splash (splash);

CREATE INDEX CONCURRENTLY IF NOT EXISTS name_name_idx
    ON name (name);

-- Equality-only lookups of a value among compound metadata rows. Hash keeps the index small for
-- long values; it cannot serve range or LIKE queries (see 001 for trigram indexes)
CREATE INDEX CONCURRENTLY IF NOT EXISTS metadata_compound_value_hash_idx
    ON metadata USING hash (value)
    WHERE compound_metadata_id IS NOT NULL;

ANALYZE compound;
ANALYZE splash;
ANALYZE name;
ANALYZE metadata;
