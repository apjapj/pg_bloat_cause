-- test/11_stale_statistics.sql: a finding says when the table's statistics are stale. Added in 0.8.0.
--
-- Stale statistics are a fact in "then", never a cause: VACUUM updates reltuples as well, so old
-- statistics do not keep dead rows from being removed. They do mean the autovacuum thresholds in the
-- sentence (computed from reltuples) use an old row count, and ANALYZE is the cheap fix, so the line
-- names it. Four tables, all with autovacuum off so nothing analyzes them behind the test's back:
--   never      never vacuumed or analyzed (reltuples < 0)        -> "never been gathered"
--   stale      analyzed, then every row updated                  -> "stale", with the ANALYZE to run
--   fresh      analyzed after its writes reached the statistics  -> no line
--   tuned      as stale, but its own analyze threshold is higher -> no line (the reloption is honoured)
--
-- A backend reports its own counts to the statistics only after a command ends (support/wait.sql),
-- so every ANALYZE below follows a pg_sleep(1.2): an ANALYZE run before the writes were reported
-- resets the counter and the late report then counts them as changes since it.
\set ON_ERROR_STOP 1
\set QUIET 1
\o /dev/null
SET client_min_messages = warning;
\ir support/wait.sql
CREATE EXTENSION IF NOT EXISTS pgtap;
DO $ext$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_bloat_cause') THEN
    CREATE EXTENSION pg_bloat_cause;
  END IF;
END
$ext$;
ALTER EXTENSION pg_bloat_cause UPDATE;

DROP TABLE IF EXISTS bc_test_st_never, bc_test_st_stale, bc_test_st_fresh, bc_test_st_tuned;
CREATE TABLE bc_test_st_never (id int, filler text) WITH (autovacuum_enabled = false);
CREATE TABLE bc_test_st_stale (id int, filler text) WITH (autovacuum_enabled = false);
CREATE TABLE bc_test_st_fresh (id int, filler text) WITH (autovacuum_enabled = false);
CREATE TABLE bc_test_st_tuned (id int, filler text)
  WITH (autovacuum_enabled = false, autovacuum_analyze_threshold = 1000000);
INSERT INTO bc_test_st_never SELECT g, 'a' FROM generate_series(1, 2000) g;
INSERT INTO bc_test_st_stale SELECT g, 'a' FROM generate_series(1, 2000) g;
INSERT INTO bc_test_st_fresh SELECT g, 'a' FROM generate_series(1, 2000) g;
INSERT INTO bc_test_st_tuned SELECT g, 'a' FROM generate_series(1, 2000) g;
SELECT pg_sleep(1.2);
SELECT pg_temp.wait_until(
  $c$SELECT count(*) = 4 FROM pg_stat_user_tables WHERE relname LIKE 'bc_test_st_%' AND n_tup_ins = 2000$c$,
  'the inserts into the four bc_test_st_ tables in the statistics');
ANALYZE bc_test_st_stale;
ANALYZE bc_test_st_tuned;
UPDATE bc_test_st_stale SET filler = 'b';
UPDATE bc_test_st_tuned SET filler = 'b';
DELETE FROM bc_test_st_never WHERE id % 2 = 0;
DELETE FROM bc_test_st_fresh WHERE id % 2 = 0;
SELECT pg_sleep(1.2);
SELECT pg_temp.wait_until(
  $c$SELECT count(*) = 4 FROM pg_stat_user_tables WHERE relname LIKE 'bc_test_st_%' AND n_dead_tup > 0$c$,
  'the dead rows of the four bc_test_st_ tables in the statistics');
ANALYZE bc_test_st_fresh;
SELECT pg_sleep(1.2);
SELECT pg_temp.wait_until(
  $c$SELECT coalesce((SELECT last_analyze IS NOT NULL AND n_mod_since_analyze = 0 FROM pg_stat_user_tables WHERE relname = 'bc_test_st_fresh'), false)$c$,
  'the ANALYZE of bc_test_st_fresh in the statistics');

CREATE FUNCTION pg_temp.then_of(t text) RETURNS text LANGUAGE sql AS $f$
  SELECT array_to_string("then", ' | ') FROM bloat_cause_findings(interval '0', 1000) WHERE relname = t
$f$;
CREATE FUNCTION pg_temp.cause_of(t text) RETURNS text LANGUAGE sql AS $f$
  SELECT cause FROM bloat_cause_findings(interval '0', 1000) WHERE relname = t
$f$;
\o

SELECT plan(9);

SELECT ok(pg_temp.then_of('bc_test_st_never') LIKE '%its statistics have never been gathered%ANALYZE public.bc_test_st_never gathers them%',
          'never analyzed: the line says so and names the ANALYZE');
SELECT ok(pg_temp.then_of('bc_test_st_stale') LIKE '%its statistics are stale: 2000 rows changed since the last ANALYZE (%ago), past its analyze threshold of %',
          'stale: the line gives the changed rows, how long ago the ANALYZE ran, and the threshold');
SELECT ok(pg_temp.then_of('bc_test_st_stale') LIKE '%ANALYZE public.bc_test_st_stale refreshes them%',
          'stale: the line names the ANALYZE that refreshes them');
SELECT ok(coalesce(pg_temp.then_of('bc_test_st_fresh'), '') NOT LIKE '%statistics%',
          'freshly analyzed: no statistics line');
SELECT ok(coalesce(pg_temp.then_of('bc_test_st_tuned'), '') NOT LIKE '%statistics%',
          'a higher per-table analyze threshold is honoured: no statistics line');
SELECT is(pg_temp.cause_of('bc_test_st_never'), 'autovacuum disabled', 'never analyzed: the cause is unchanged');
SELECT is(pg_temp.cause_of('bc_test_st_stale'), 'autovacuum disabled', 'stale: the cause is unchanged');
SELECT ok((SELECT cause_detail FROM bloat_cause_findings(interval '0', 1000) WHERE relname = 'bc_test_st_stale') NOT LIKE '%statistics%',
          'the line is never in cause_detail, which the NOTIFY payload carries');
SELECT ok((SELECT string_agg(t, ' ') FROM bloat_cause_text(interval '0', 1000) t) LIKE '%bc_test_st_stale:%Then: %its statistics are stale%',
          'bloat_cause_text() carries the line in its Then: part');

SELECT * FROM finish();

\o /dev/null
DROP TABLE IF EXISTS bc_test_st_never, bc_test_st_stale, bc_test_st_fresh, bc_test_st_tuned;
\o
