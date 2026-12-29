-- test/10_reclaim_and_vacuum_state.sql: the two PostgreSQL 19 features of 0.8.0, and that 14 to 18
-- keep what 0.7.2 gave them.
--
-- bloat_cause_reclaim(schema, table) returns the statement that gives one table's space back.
--   On 19: REPACK (CONCURRENTLY, VERBOSE) where the table allows it, with the old-snapshot caveat in
--   loses; REPACK (VERBOSE) and the reason where it does not (no identity index, unlogged).
--   Before 19: VACUUM (FULL, VERBOSE).
--   On every major: no statement for a partitioned parent or while a horizon holder is the cause,
--   and the printed statement, run as returned, really shrinks the table.
--
-- bloat_cause_findings() on 19 adds a "then" line for a vacuum running on the table, naming the
-- mode when it is aggressive. A manual VACUUM slowed down with vacuum_cost_delay runs in a dblink
-- session while the findings are read, so the line is there for as long as the assertion needs it.
-- On 14 to 18 the same running VACUUM adds no such line. (On every major the running VACUUM's own
-- ShareUpdateExclusiveLock is read as "lock keeps vacuum off", as in 0.7.2; that is not changed here.)
--
-- The queued line (pg_stat_autovacuum_scores) needs autovacuum workers busy elsewhere and is not
-- asserted here; it was measured on 19.0 by hand (CHANGELOG 0.8.0). Superuser and dblink required,
-- as for test/09. Holder and vacuum sessions are named bc_test_* so scripts/test-teardown.sh ends
-- any left over.
\set ON_ERROR_STOP 1
\set QUIET 1
\o /dev/null
SET client_min_messages = warning;
\ir support/wait.sql
CREATE EXTENSION IF NOT EXISTS pgtap;
CREATE EXTENSION IF NOT EXISTS dblink;
DO $ext$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_bloat_cause') THEN
    CREATE EXTENSION pg_bloat_cause;
  END IF;
END
$ext$;
ALTER EXTENSION pg_bloat_cause UPDATE;

CREATE TEMP TABLE bc_rc (k text PRIMARY KEY, v text);
INSERT INTO bc_rc SELECT 'v19', (current_setting('server_version_num')::int >= 190000)::text;

CREATE FUNCTION pg_temp.fixture(t text, ddl text, n int DEFAULT 2000) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
  EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', t);
  EXECUTE format(ddl, t);
  EXECUTE format('INSERT INTO %I SELECT g, repeat(''x'', 100) FROM generate_series(1, %s) g', t, n);
  EXECUTE format('DELETE FROM %I WHERE id %% 2 = 0', t);
END
$f$;
CREATE FUNCTION pg_temp.rc(t text) RETURNS TABLE (command text, loses text) LANGUAGE sql AS $f$
  SELECT command, loses FROM bloat_cause_reclaim('public', t, interval '0', 1000)
$f$;
CREATE FUNCTION pg_temp.then_of(t text) RETURNS text LANGUAGE sql AS $f$
  SELECT array_to_string("then", ' | ') FROM bloat_cause_findings(interval '0', 1000) WHERE relname = t
$f$;
CREATE FUNCTION pg_temp.wait_slots() RETURNS boolean LANGUAGE plpgsql AS $f$
DECLARE ready boolean;
BEGIN
  FOR i IN 1..300 LOOP
    SELECT coalesce(bool_and(age(sl.xmin) <= age(pg_snapshot_xmin(pg_current_snapshot())::text::xid)), true)
      INTO ready
      FROM pg_replication_slots sl
     WHERE sl.slot_type = 'physical' AND sl.active AND sl.xmin IS NOT NULL;
    IF ready THEN RETURN true; END IF;
    PERFORM pg_sleep(0.1);
  END LOOP;
  RETURN false;
END
$f$;

-- ------------------------------------------------------------- 1. a horizon holder: no statement
SELECT pg_temp.fixture('bc_test_rc_held', 'CREATE TABLE %I (id int PRIMARY KEY, filler text) WITH (autovacuum_enabled = false)');
SELECT dblink_connect('rc1', format('dbname=%s user=%s application_name=bc_test_rc_holder', current_database(), current_user));
SELECT dblink_exec('rc1', 'BEGIN');
SELECT * FROM dblink('rc1', 'SELECT txid_current()') AS x(t bigint);
INSERT INTO bc_test_rc_held SELECT g, 'y' FROM generate_series(10001, 12000) g;
DELETE FROM bc_test_rc_held WHERE id > 10000;
SELECT pg_temp.wait_slots();
VACUUM bc_test_rc_held;
SELECT pg_sleep(1.2);
SELECT pg_temp.wait_until(
  $c$SELECT coalesce((SELECT last_vacuum IS NOT NULL AND n_dead_tup > 0 FROM pg_stat_user_tables WHERE relid = 'bc_test_rc_held'::regclass), false)$c$,
  'the VACUUM of bc_test_rc_held and its dead rows in the statistics');
INSERT INTO bc_rc SELECT 'held_cause', cause FROM bloat_cause_findings(interval '0', 1000) WHERE relname = 'bc_test_rc_held';
INSERT INTO bc_rc SELECT 'held_cmd', coalesce(command, '(null)') FROM pg_temp.rc('bc_test_rc_held');
INSERT INTO bc_rc SELECT 'held_loses', loses FROM pg_temp.rc('bc_test_rc_held');
SELECT dblink_exec('rc1', 'ROLLBACK');
SELECT dblink_disconnect('rc1');

-- ------------------------------------------------------------- 2. which statement, per table
SELECT pg_temp.fixture('bc_test_rc_pk',   'CREATE TABLE %I (id int PRIMARY KEY, filler text) WITH (autovacuum_enabled = false)');
SELECT pg_temp.fixture('bc_test_rc_nopk', 'CREATE TABLE %I (id int, filler text) WITH (autovacuum_enabled = false)');
SELECT pg_temp.fixture('bc_test_rc_unl',  'CREATE UNLOGGED TABLE %I (id int PRIMARY KEY, filler text) WITH (autovacuum_enabled = false)');
DROP TABLE IF EXISTS bc_test_rc_part;
CREATE TABLE bc_test_rc_part (id int PRIMARY KEY, filler text) PARTITION BY RANGE (id);
CREATE TABLE bc_test_rc_part_1 PARTITION OF bc_test_rc_part FOR VALUES FROM (0) TO (100000);
INSERT INTO bc_rc SELECT 'pk_cmd',     command FROM pg_temp.rc('bc_test_rc_pk');
INSERT INTO bc_rc SELECT 'pk_loses',   loses   FROM pg_temp.rc('bc_test_rc_pk');
INSERT INTO bc_rc SELECT 'nopk_cmd',   command FROM pg_temp.rc('bc_test_rc_nopk');
INSERT INTO bc_rc SELECT 'nopk_loses', loses   FROM pg_temp.rc('bc_test_rc_nopk');
INSERT INTO bc_rc SELECT 'unl_cmd',    command FROM pg_temp.rc('bc_test_rc_unl');
INSERT INTO bc_rc SELECT 'unl_loses',  loses   FROM pg_temp.rc('bc_test_rc_unl');
INSERT INTO bc_rc SELECT 'part_cmd',   coalesce(command, '(null)') FROM pg_temp.rc('bc_test_rc_part');
INSERT INTO bc_rc SELECT 'part1_cmd',  command FROM pg_temp.rc('bc_test_rc_part_1');

-- ------------------------------------------------------------- 3. the statement, run as returned
INSERT INTO bc_rc SELECT 'pk_size_before', pg_relation_size('bc_test_rc_pk')::text;
-- In the CI pair a standby's slot can still carry an older horizon for a moment; a rewrite then
-- keeps the dead rows for the slot's sake. Wait for it, as test/09 does before each VACUUM.
SELECT pg_temp.wait_slots();
SET statement_timeout = '120s';
SELECT command FROM pg_temp.rc('bc_test_rc_pk') \gexec
SELECT command FROM pg_temp.rc('bc_test_rc_nopk') \gexec
RESET statement_timeout;
INSERT INTO bc_rc SELECT 'pk_size_after', pg_relation_size('bc_test_rc_pk')::text;
INSERT INTO bc_rc SELECT 'nopk_live_after', (SELECT count(*) FROM bc_test_rc_nopk)::text;

-- ------------------------------------------------------------- 4. a vacuum running on the table
-- 20,000 rows, half deleted, so a VACUUM at vacuum_cost_limit = 1 and 100 ms per sleep takes
-- minutes; it is cancelled as soon as the findings have been read.
SELECT pg_temp.fixture('bc_test_rc_slow', 'CREATE TABLE %I (id int PRIMARY KEY, filler text) WITH (autovacuum_enabled = false)', 20000);
SELECT pg_sleep(1.2);
SELECT pg_temp.wait_until(
  $c$SELECT coalesce((SELECT n_dead_tup > 0 FROM pg_stat_user_tables WHERE relid = 'bc_test_rc_slow'::regclass), false)$c$,
  'the dead rows of bc_test_rc_slow in the statistics');
INSERT INTO bc_rc SELECT 'slow_then_idle', coalesce(pg_temp.then_of('bc_test_rc_slow'), '');
-- One connection per VACUUM: a cancelled query leaves its connection with a result to drain, and a
-- second query sent on it is refused. Each is cancelled, waited out of the progress view, and closed.
CREATE FUNCTION pg_temp.slow_vacuum(conn text, stmt text) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
  PERFORM dblink_connect(conn, format('dbname=%s user=%s application_name=bc_test_rc_vacuum_%s', current_database(), current_user, conn));
  PERFORM dblink_exec(conn, 'SET vacuum_cost_delay = 100');
  PERFORM dblink_exec(conn, 'SET vacuum_cost_limit = 1');
  IF dblink_send_query(conn, stmt) <> 1 THEN
    RAISE EXCEPTION 'could not send % on %', stmt, conn;
  END IF;
END
$f$;
CREATE FUNCTION pg_temp.stop_vacuum(conn text) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
  PERFORM dblink_cancel_query(conn);
  PERFORM pg_temp.wait_until(
    $c$SELECT NOT EXISTS (SELECT 1 FROM pg_stat_progress_vacuum WHERE relid = 'bc_test_rc_slow'::regclass)$c$,
    'the cancelled VACUUM of bc_test_rc_slow gone from pg_stat_progress_vacuum');
  PERFORM dblink_disconnect(conn);
END
$f$;
SELECT pg_temp.slow_vacuum('rc2', 'VACUUM bc_test_rc_slow');
SELECT pg_temp.wait_until(
  $c$SELECT EXISTS (SELECT 1 FROM pg_stat_progress_vacuum WHERE relid = 'bc_test_rc_slow'::regclass)$c$,
  'a VACUUM of bc_test_rc_slow in pg_stat_progress_vacuum');
INSERT INTO bc_rc SELECT 'slow_then_manual', coalesce(pg_temp.then_of('bc_test_rc_slow'), '');
SELECT pg_temp.stop_vacuum('rc2');
SELECT pg_temp.slow_vacuum('rc3', 'VACUUM (FREEZE) bc_test_rc_slow');
SELECT pg_temp.wait_until(
  $c$SELECT EXISTS (SELECT 1 FROM pg_stat_progress_vacuum WHERE relid = 'bc_test_rc_slow'::regclass)$c$,
  'a VACUUM (FREEZE) of bc_test_rc_slow in pg_stat_progress_vacuum');
INSERT INTO bc_rc SELECT 'slow_then_freeze', coalesce(pg_temp.then_of('bc_test_rc_slow'), '');
SELECT pg_temp.stop_vacuum('rc3');
\o

SELECT plan(22);

-- The function itself.
SELECT has_function('bloat_cause_reclaim', ARRAY['name', 'name', 'interval', 'bigint'], 'bloat_cause_reclaim(name, name, interval, bigint) exists');
SELECT ok(NOT has_function_privilege('public', 'bloat_cause_reclaim(name,name,interval,bigint)', 'EXECUTE'),
          'bloat_cause_reclaim() is not executable by PUBLIC');
SELECT throws_ok($$ SELECT * FROM bloat_cause_reclaim('public', 'bc_test_rc_missing') $$, '42P01',
                 'no table named public.bc_test_rc_missing', 'a missing table raises 42P01 and names it');

-- 1. Holder.
SELECT is((SELECT v FROM bc_rc WHERE k = 'held_cause'), 'horizon holder', 'holder fixture: the cause is the horizon holder');
SELECT is((SELECT v FROM bc_rc WHERE k = 'held_cmd'), '(null)', 'holder: no statement while the holder is the cause');
SELECT ok((SELECT v FROM bc_rc WHERE k = 'held_loses') LIKE 'nothing to run yet: the table is held back by %bloat_cause_command()%',
          'holder: loses says why, names the holder and points at bloat_cause_command()');

-- 2. Which statement.
SELECT is((SELECT v FROM bc_rc WHERE k = 'pk_cmd'),
          CASE WHEN (SELECT v::bool FROM bc_rc WHERE k = 'v19')
               THEN 'REPACK (CONCURRENTLY, VERBOSE) public.bc_test_rc_pk;'
               ELSE 'VACUUM (FULL, VERBOSE) public.bc_test_rc_pk;' END,
          'a table with a primary key: REPACK (CONCURRENTLY) on 19, VACUUM FULL before');
SELECT ok(CASE WHEN (SELECT v::bool FROM bc_rc WHERE k = 'v19')
               THEN (SELECT v FROM bc_rc WHERE k = 'pk_loses') LIKE '%NOT MVCC-safe%sees the table as EMPTY%'
               ELSE (SELECT v FROM bc_rc WHERE k = 'pk_loses') LIKE '%ACCESS EXCLUSIVE for the whole rewrite%REPACK (CONCURRENTLY)%' END,
          'its loses carries the old-snapshot caveat on 19, the lock and the 19 alternative before');
SELECT is((SELECT v FROM bc_rc WHERE k = 'nopk_cmd'),
          CASE WHEN (SELECT v::bool FROM bc_rc WHERE k = 'v19')
               THEN 'REPACK (VERBOSE) public.bc_test_rc_nopk;'
               ELSE 'VACUUM (FULL, VERBOSE) public.bc_test_rc_nopk;' END,
          'no primary key: plain REPACK on 19, VACUUM FULL before');
SELECT ok(NOT (SELECT v::bool FROM bc_rc WHERE k = 'v19')
          OR (SELECT v FROM bc_rc WHERE k = 'nopk_loses') LIKE 'CONCURRENTLY is not possible here: it has no primary key or replica identity index.%ACCESS EXCLUSIVE%',
          'no primary key on 19: loses names why CONCURRENTLY is refused and the lock plain REPACK takes');
SELECT is((SELECT v FROM bc_rc WHERE k = 'unl_cmd'),
          CASE WHEN (SELECT v::bool FROM bc_rc WHERE k = 'v19')
               THEN 'REPACK (VERBOSE) public.bc_test_rc_unl;'
               ELSE 'VACUUM (FULL, VERBOSE) public.bc_test_rc_unl;' END,
          'an unlogged table: plain REPACK on 19, VACUUM FULL before');
SELECT ok(NOT (SELECT v::bool FROM bc_rc WHERE k = 'v19')
          OR (SELECT v FROM bc_rc WHERE k = 'unl_loses') LIKE 'CONCURRENTLY is not possible here: the table is not permanent%',
          'unlogged on 19: loses says the table is not permanent');
SELECT is((SELECT v FROM bc_rc WHERE k = 'part_cmd'), '(null)', 'a partitioned parent gets no statement');
SELECT is((SELECT v FROM bc_rc WHERE k = 'part1_cmd'),
          CASE WHEN (SELECT v::bool FROM bc_rc WHERE k = 'v19')
               THEN 'REPACK (CONCURRENTLY, VERBOSE) public.bc_test_rc_part_1;'
               ELSE 'VACUUM (FULL, VERBOSE) public.bc_test_rc_part_1;' END,
          'its partition gets the statement for a table with a primary key');

-- 3. Run as returned.
SELECT ok((SELECT v::bigint FROM bc_rc WHERE k = 'pk_size_after') < (SELECT v::bigint FROM bc_rc WHERE k = 'pk_size_before'),
          'the printed statement, run as returned, shrinks the table');
SELECT is((SELECT v FROM bc_rc WHERE k = 'nopk_live_after'), '1000', 'and keeps every live row (no primary key, the fallback)');
SELECT is((SELECT count(*)::text FROM bc_test_rc_pk), '1000', 'and keeps every live row (primary key)');

-- 4. A vacuum running on the table.
SELECT ok((SELECT v FROM bc_rc WHERE k = 'slow_then_idle') NOT LIKE '%running on it now%'
          AND (SELECT v FROM bc_rc WHERE k = 'slow_then_idle') NOT LIKE '%vacuuming it now%',
          'no vacuum running: no vacuum line');
SELECT ok(CASE WHEN (SELECT v::bool FROM bc_rc WHERE k = 'v19')
               THEN (SELECT v FROM bc_rc WHERE k = 'slow_then_manual') LIKE '%a manual VACUUM is running on it now, for %'
               ELSE (SELECT v FROM bc_rc WHERE k = 'slow_then_manual') NOT LIKE '%running on it now%' END,
          'a manual VACUUM running: named on 19; before 19 no vacuum line');
SELECT ok(NOT (SELECT v::bool FROM bc_rc WHERE k = 'v19')
          OR (SELECT v FROM bc_rc WHERE k = 'slow_then_manual') NOT LIKE '%aggressive%',
          'a plain VACUUM is not called aggressive');
SELECT ok(CASE WHEN (SELECT v::bool FROM bc_rc WHERE k = 'v19')
               THEN (SELECT v FROM bc_rc WHERE k = 'slow_then_freeze') LIKE '%a manual VACUUM is running on it now, in aggressive mode, for %'
               ELSE (SELECT v FROM bc_rc WHERE k = 'slow_then_freeze') NOT LIKE '%running on it now%' END,
          'VACUUM (FREEZE) running: aggressive mode named on 19; before 19 no vacuum line');
SELECT is((SELECT cause FROM bloat_cause_findings(interval '0', 1000) WHERE relname = 'bc_test_rc_slow'), 'autovacuum disabled',
          'the vacuum line never changes the cause');

SELECT * FROM finish();

\o /dev/null
DROP TABLE bc_rc;
DROP TABLE IF EXISTS bc_test_rc_held, bc_test_rc_pk, bc_test_rc_nopk, bc_test_rc_unl, bc_test_rc_slow;
DROP TABLE IF EXISTS bc_test_rc_part CASCADE;
\o
