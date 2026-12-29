-- test/09_command_frees_horizon.sql: the statement bloat_cause_command() prints really clears the
-- cause. Added in 0.7.2.
--
-- Up to 0.7.1 the session case printed pg_cancel_backend(pid) whatever the session was doing. For a
-- session idle in transaction that returns true and changes nothing: the session keeps its xid, and
-- VACUUM keeps leaving the dead rows. Every earlier test compared the printed text with an expected
-- text, so the wrong statement passed them all. This file runs the statement and then asks VACUUM.
--
-- The proof is the table's size. Each fixture deletes every row, so a VACUUM that may remove them
-- also truncates the table to zero pages, and one that may not leaves it as it was. That reads no
-- statistics and needs no pgstattuple, so it means the same on every major.
--
-- The holders are dblink sessions, named bc_test_* so scripts/test-teardown.sh ends any left over.
-- Five cases, each with one holder open at a time, because the command names the OLDEST holder:
--   1. idle in transaction with an xid  -> pg_terminate_backend; a cancel is shown to leave the rows
--   2. a running query in a transaction -> pg_cancel_backend, and the session stays connected
--   3. a running query inside a savepoint: the cancel leaves the transaction open, and the next call
--      names pg_terminate_backend for the same session
--   4. idle in transaction in another database -> a holder here only through a standby's slot:
--      with no standby it is not listed and holds nothing; in the CI pair (a hot standby with
--      hot_standby_feedback) the slot carries its xid, it holds the rows, and it is listed
--   5. an idle session holding a lock vacuum needs -> pg_terminate_backend, and the lock goes
-- Superuser and the dblink contrib module are required, as for test/04.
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

-- A fixture table: autovacuum off so nothing but these VACUUMs touches it, every row deleted.
CREATE FUNCTION pg_temp.fixture(t text) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
  EXECUTE format('DROP TABLE IF EXISTS %I', t);
  EXECUTE format('CREATE TABLE %I (id int, filler text) WITH (autovacuum_enabled = false)', t);
  EXECUTE format('INSERT INTO %I SELECT g, repeat(''x'', 100) FROM generate_series(1, 2000) g', t);
END
$f$;
-- Open a named holder connection and return its pid.
CREATE FUNCTION pg_temp.holder(conn text, db text DEFAULT current_database()) RETURNS int LANGUAGE plpgsql AS $f$
DECLARE p int;
BEGIN
  PERFORM dblink_connect(conn, format('dbname=%s user=%s application_name=bc_test_cmd_%s', db, current_user, conn));
  SELECT x.pid INTO p FROM dblink(conn, 'SELECT pg_backend_pid()') AS x(pid int);
  RETURN p;
END
$f$;
-- Wait until the table's VACUUM and its dead rows are in the statistics findings() reads. On 15 and
-- later this is immediate; on 14 the statistics collector delivers it a moment later.
CREATE FUNCTION pg_temp.wait_vacuumed(t text) RETURNS void LANGUAGE sql AS $f$
  SELECT pg_temp.wait_until(
    format('SELECT coalesce((SELECT last_vacuum IS NOT NULL AND n_dead_tup > 0 FROM pg_stat_user_tables WHERE relid = %L::regclass), false)', t),
    'the VACUUM of ' || t || ' and its dead rows in the statistics')
$f$;
-- After a printed statement is run, the wait must not raise: if the statement did nothing (the
-- defect this file exists for), the session never ends, and the assertions below must say so as a
-- failure rather than the file stopping at a timeout. So this waits up to 10 seconds and returns.
CREATE FUNCTION pg_temp.wait_soft(condition_sql text) RETURNS boolean LANGUAGE plpgsql AS $f$
DECLARE ready boolean;
BEGIN
  FOR i IN 1..100 LOOP
    PERFORM pg_stat_clear_snapshot();
    EXECUTE condition_sql INTO ready;
    IF ready THEN RETURN true; END IF;
    PERFORM pg_sleep(0.1);
  END LOOP;
  RETURN false;
END
$f$;
CREATE FUNCTION pg_temp.wait_gone(p int) RETURNS boolean LANGUAGE sql AS $f$
  SELECT pg_temp.wait_soft(format('SELECT NOT EXISTS (SELECT 1 FROM pg_stat_activity WHERE pid = %s)', p))
$f$;
-- A hot standby with hot_standby_feedback holds the primary back through its physical slot, and it
-- reports its horizon only every wal_receiver_status_interval (10 s by default). The CI job runs this
-- file on a primary with such a standby, so after a holder ends the slot still carries the old
-- horizon for up to one interval, and a VACUUM straight after would keep the rows for the slot's
-- sake, not the holder's. Before every VACUUM, wait until each active physical slot has caught up
-- with this session's own snapshot horizon. Soft, like wait_soft: 30 seconds, then go on and let the
-- assertion speak. With no standby this returns at once.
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
CREATE FUNCTION pg_temp.cmd(t text) RETURNS TABLE (cause text, command text, loses text) LANGUAGE sql AS $f$
  SELECT cause, command, loses FROM bloat_cause_command(interval '0', 1000) WHERE relname = t
$f$;
CREATE TEMP TABLE bc_cmd (k text PRIMARY KEY, v text);

-- ------------------------------------------------------------- 1. idle in transaction
SELECT pg_temp.fixture('bc_test_cmd_idle');
INSERT INTO bc_cmd SELECT 'pid1', pg_temp.holder('h1')::text;
SELECT dblink_exec('h1', 'BEGIN');
SELECT * FROM dblink('h1', 'SELECT txid_current()') AS x(t bigint);
DELETE FROM bc_test_cmd_idle;
SELECT pg_temp.wait_slots();
VACUUM bc_test_cmd_idle;
SELECT pg_temp.wait_vacuumed('bc_test_cmd_idle');
INSERT INTO bc_cmd SELECT 'size1_held', pg_relation_size('bc_test_cmd_idle')::text;
INSERT INTO bc_cmd SELECT 'cause1', cause FROM pg_temp.cmd('bc_test_cmd_idle');
INSERT INTO bc_cmd SELECT 'cmd1', command FROM pg_temp.cmd('bc_test_cmd_idle');
INSERT INTO bc_cmd SELECT 'loses1', loses FROM pg_temp.cmd('bc_test_cmd_idle');
-- What 0.7.1 printed, run first, so the file shows on every major why it was wrong.
SELECT pg_cancel_backend((SELECT v::int FROM bc_cmd WHERE k = 'pid1'));
SELECT pg_sleep(0.5);
SELECT pg_temp.wait_slots();
VACUUM bc_test_cmd_idle;
INSERT INTO bc_cmd SELECT 'size1_cancel', pg_relation_size('bc_test_cmd_idle')::text;
-- Now what 0.7.2 prints, executed as returned.
SELECT command FROM pg_temp.cmd('bc_test_cmd_idle') \gexec
SELECT pg_temp.wait_gone((SELECT v::int FROM bc_cmd WHERE k = 'pid1'));
SELECT pg_temp.wait_slots();
VACUUM bc_test_cmd_idle;
INSERT INTO bc_cmd SELECT 'size1_after', pg_relation_size('bc_test_cmd_idle')::text;
SELECT dblink_disconnect('h1');
\o

SELECT plan(19);

SELECT ok((SELECT v::bigint FROM bc_cmd WHERE k = 'size1_held') > 0,
          'idle in transaction: the holder keeps the deleted rows through a VACUUM');
SELECT is((SELECT v FROM bc_cmd WHERE k = 'cause1'), 'horizon holder',
          'idle in transaction: the cause is the horizon holder');
SELECT is((SELECT v FROM bc_cmd WHERE k = 'cmd1'),
          format('SELECT pg_terminate_backend(%s);', (SELECT v FROM bc_cmd WHERE k = 'pid1')),
          'idle in transaction: the command terminates that session');
SELECT ok((SELECT v FROM bc_cmd WHERE k = 'loses1') LIKE 'ends session%',
          'idle in transaction: loses says the session is ended');
SELECT is((SELECT v FROM bc_cmd WHERE k = 'size1_cancel'), (SELECT v FROM bc_cmd WHERE k = 'size1_held'),
          'idle in transaction: pg_cancel_backend (what 0.7.1 printed) leaves every dead row');
SELECT is((SELECT v FROM bc_cmd WHERE k = 'size1_after'), '0',
          'idle in transaction: running the printed command frees the horizon, and VACUUM removes the rows');

-- ------------------------------------------------------------- 2. a running query
\o /dev/null
SELECT pg_temp.fixture('bc_test_cmd_active');
INSERT INTO bc_cmd SELECT 'pid2', pg_temp.holder('h2')::text;
SELECT dblink_exec('h2', 'BEGIN');
SELECT * FROM dblink('h2', 'SELECT txid_current()') AS x(t bigint);
SELECT dblink_send_query('h2', 'SELECT pg_sleep(600)');
SELECT pg_temp.wait_until(format('SELECT EXISTS (SELECT 1 FROM pg_stat_activity WHERE pid = %s AND state = ''active'')',
                                 (SELECT v FROM bc_cmd WHERE k = 'pid2')), 'the holder to be running its query');
DELETE FROM bc_test_cmd_active;
SELECT pg_temp.wait_slots();
VACUUM bc_test_cmd_active;
SELECT pg_temp.wait_vacuumed('bc_test_cmd_active');
INSERT INTO bc_cmd SELECT 'size2_held', pg_relation_size('bc_test_cmd_active')::text;
INSERT INTO bc_cmd SELECT 'cmd2', command FROM pg_temp.cmd('bc_test_cmd_active');
SELECT command FROM pg_temp.cmd('bc_test_cmd_active') \gexec
SELECT pg_temp.wait_soft(format('SELECT NOT EXISTS (SELECT 1 FROM pg_stat_activity WHERE pid = %s AND backend_xid IS NOT NULL)',
                                (SELECT v FROM bc_cmd WHERE k = 'pid2')));
SELECT pg_temp.wait_slots();
VACUUM bc_test_cmd_active;
INSERT INTO bc_cmd SELECT 'size2_after', pg_relation_size('bc_test_cmd_active')::text;
INSERT INTO bc_cmd SELECT 'alive2', EXISTS (SELECT 1 FROM pg_stat_activity WHERE pid = (SELECT v::int FROM bc_cmd WHERE k = 'pid2'))::text;
SELECT dblink_disconnect('h2');
\o

SELECT ok((SELECT v::bigint FROM bc_cmd WHERE k = 'size2_held') > 0,
          'running query: the holder keeps the deleted rows through a VACUUM');
SELECT is((SELECT v FROM bc_cmd WHERE k = 'cmd2'),
          format('SELECT pg_cancel_backend(%s);', (SELECT v FROM bc_cmd WHERE k = 'pid2')),
          'running query: the command cancels it rather than ending the session');
SELECT is((SELECT v FROM bc_cmd WHERE k = 'size2_after'), '0',
          'running query: the cancel frees the horizon, and VACUUM removes the rows');
SELECT is((SELECT v FROM bc_cmd WHERE k = 'alive2'), 'true',
          'running query: the cancelled session is still connected');

-- ------------------------------------------------------------- 3. a running query in a savepoint
\o /dev/null
SELECT pg_temp.fixture('bc_test_cmd_savepoint');
INSERT INTO bc_cmd SELECT 'pid3', pg_temp.holder('h3')::text;
SELECT dblink_exec('h3', 'BEGIN');
SELECT * FROM dblink('h3', 'SELECT txid_current()') AS x(t bigint);
SELECT dblink_exec('h3', 'SAVEPOINT s');
SELECT dblink_send_query('h3', 'SELECT pg_sleep(600)');
SELECT pg_temp.wait_until(format('SELECT EXISTS (SELECT 1 FROM pg_stat_activity WHERE pid = %s AND state = ''active'')',
                                 (SELECT v FROM bc_cmd WHERE k = 'pid3')), 'the holder to be running its query');
DELETE FROM bc_test_cmd_savepoint;
SELECT pg_temp.wait_slots();
VACUUM bc_test_cmd_savepoint;
SELECT pg_temp.wait_vacuumed('bc_test_cmd_savepoint');
INSERT INTO bc_cmd SELECT 'size3_held', pg_relation_size('bc_test_cmd_savepoint')::text;
INSERT INTO bc_cmd SELECT 'cmd3a', command FROM pg_temp.cmd('bc_test_cmd_savepoint');
SELECT command FROM pg_temp.cmd('bc_test_cmd_savepoint') \gexec
SELECT pg_temp.wait_soft(format('SELECT NOT EXISTS (SELECT 1 FROM pg_stat_activity WHERE pid = %s AND state = ''active'')',
                                (SELECT v FROM bc_cmd WHERE k = 'pid3')));
SELECT pg_temp.wait_slots();
VACUUM bc_test_cmd_savepoint;
INSERT INTO bc_cmd SELECT 'size3_cancel', pg_relation_size('bc_test_cmd_savepoint')::text;
-- Run the function again, as the active row's loses tells the reader to.
INSERT INTO bc_cmd SELECT 'cmd3b', command FROM pg_temp.cmd('bc_test_cmd_savepoint');
SELECT command FROM pg_temp.cmd('bc_test_cmd_savepoint') \gexec
SELECT pg_temp.wait_gone((SELECT v::int FROM bc_cmd WHERE k = 'pid3'));
SELECT pg_temp.wait_slots();
VACUUM bc_test_cmd_savepoint;
INSERT INTO bc_cmd SELECT 'size3_after', pg_relation_size('bc_test_cmd_savepoint')::text;
SELECT dblink_disconnect('h3');
\o

SELECT is((SELECT v FROM bc_cmd WHERE k = 'cmd3a'),
          format('SELECT pg_cancel_backend(%s);', (SELECT v FROM bc_cmd WHERE k = 'pid3')),
          'savepoint: a running query is first given the cancel');
SELECT is((SELECT v FROM bc_cmd WHERE k = 'size3_cancel'), (SELECT v FROM bc_cmd WHERE k = 'size3_held'),
          'savepoint: the cancel aborts only the savepoint, and the transaction still holds the rows');
SELECT is((SELECT v FROM bc_cmd WHERE k = 'cmd3b'),
          format('SELECT pg_terminate_backend(%s);', (SELECT v FROM bc_cmd WHERE k = 'pid3')),
          'savepoint: run again, the command terminates the session, which is now idle in transaction (aborted)');
SELECT is((SELECT v FROM bc_cmd WHERE k = 'size3_after'), '0',
          'savepoint: running the second command frees the horizon');

-- ------------------------------------------------------------- 4. another database
\o /dev/null
SELECT 'CREATE DATABASE bc_test_cmd_other'
 WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = 'bc_test_cmd_other') \gexec
SELECT pg_temp.fixture('bc_test_cmd_otherdb');
INSERT INTO bc_cmd SELECT 'pid4', pg_temp.holder('h4', 'bc_test_cmd_other')::text;
SELECT dblink_exec('h4', 'BEGIN');
SELECT * FROM dblink('h4', 'SELECT txid_current()') AS x(t bigint);
INSERT INTO bc_cmd SELECT 'xid4', backend_xid::text FROM pg_stat_activity WHERE pid = (SELECT v::int FROM bc_cmd WHERE k = 'pid4');
DELETE FROM bc_test_cmd_otherdb;
SELECT pg_temp.wait_slots();
VACUUM bc_test_cmd_otherdb;
INSERT INTO bc_cmd SELECT 'size4', pg_relation_size('bc_test_cmd_otherdb')::text;
INSERT INTO bc_cmd SELECT 'slot4', EXISTS (SELECT 1 FROM pg_replication_slots
  WHERE slot_type = 'physical' AND xmin::text = (SELECT v FROM bc_cmd WHERE k = 'xid4'))::text;
INSERT INTO bc_cmd SELECT 'listed4', count(*)::text FROM bloat_cause_holder(interval '0', 1000)
  WHERE pid = (SELECT v::int FROM bc_cmd WHERE k = 'pid4');
INSERT INTO bc_cmd SELECT 'who4', coalesce(max(who), '') FROM bloat_cause_holder(interval '0', 1000)
  WHERE pid = (SELECT v::int FROM bc_cmd WHERE k = 'pid4');
SELECT dblink_disconnect('h4');
SELECT pg_temp.wait_gone((SELECT v::int FROM bc_cmd WHERE k = 'pid4'));
-- A snapshot alone (REPEATABLE READ, no xid) in another database never reaches a standby, so it is
-- never a holder here, standby or not. This is the half every environment can check.
INSERT INTO bc_cmd SELECT 'pid6', pg_temp.holder('h6', 'bc_test_cmd_other')::text;
SELECT dblink_exec('h6', 'BEGIN ISOLATION LEVEL REPEATABLE READ');
SELECT * FROM dblink('h6', 'SELECT count(*) FROM pg_class') AS x(n bigint);
INSERT INTO bc_cmd SELECT 'listed6', count(*)::text FROM bloat_cause_holder(interval '0', 1000)
  WHERE pid = (SELECT v::int FROM bc_cmd WHERE k = 'pid6');
INSERT INTO bc_cmd SELECT 'xmin6', (backend_xmin IS NOT NULL)::text FROM pg_stat_activity
  WHERE pid = (SELECT v::int FROM bc_cmd WHERE k = 'pid6');
SELECT dblink_disconnect('h6');
SELECT pg_temp.wait_gone((SELECT v::int FROM bc_cmd WHERE k = 'pid6'));
DROP DATABASE bc_test_cmd_other;
\o

-- Both outcomes are asserted against the slot, read after its feedback caught up, so each
-- environment checks the half it can produce: locally the session holds nothing and is not listed;
-- beside a feedback standby it holds the rows and is listed, naming the database and the slot.
SELECT is((SELECT v FROM bc_cmd WHERE k = 'size4') = '0', (SELECT v FROM bc_cmd WHERE k = 'slot4') = 'false',
          'another database: its transaction holds this database''s rows exactly when a standby''s slot carries its xid');
SELECT is((SELECT v FROM bc_cmd WHERE k = 'listed4') || ' ' || ((SELECT v FROM bc_cmd WHERE k = 'who4') LIKE '% in database bc_test_cmd_other, through a standby''s slot')::text,
          CASE (SELECT v FROM bc_cmd WHERE k = 'slot4') WHEN 'true' THEN '1 true' ELSE '0 false' END,
          'another database: it is listed as a holder only then, and its sentence names the database and the slot');
SELECT is((SELECT v FROM bc_cmd WHERE k = 'xmin6') || ' ' || (SELECT v FROM bc_cmd WHERE k = 'listed6'), 'true 0',
          'another database: a session holding only a snapshot there is never listed, standby or not');

-- ------------------------------------------------------------- 5. an idle lock holder
\o /dev/null
SELECT pg_temp.fixture('bc_test_cmd_lock');
-- The UPDATE runs in a connection of its own, which reports its counts when it closes. Run here, its
-- counts would wait for this session to go idle, and the wait below is one long statement.
SELECT dblink_exec(format('dbname=%s user=%s application_name=bc_test_cmd_upd', current_database(), current_user),
                   'UPDATE bc_test_cmd_lock SET filler = ''y''');
SELECT pg_temp.wait_until(
  'SELECT coalesce((SELECT n_dead_tup > 0 FROM pg_stat_user_tables WHERE relid = ''bc_test_cmd_lock''::regclass), false)',
  'the dead rows of bc_test_cmd_lock in the statistics');
INSERT INTO bc_cmd SELECT 'pid5', pg_temp.holder('h5')::text;
SELECT dblink_exec('h5', 'BEGIN');
SELECT dblink_exec('h5', 'LOCK TABLE bc_test_cmd_lock IN SHARE UPDATE EXCLUSIVE MODE');
INSERT INTO bc_cmd SELECT 'cause5', cause FROM pg_temp.cmd('bc_test_cmd_lock');
INSERT INTO bc_cmd SELECT 'cmd5', command FROM pg_temp.cmd('bc_test_cmd_lock');
SELECT command FROM pg_temp.cmd('bc_test_cmd_lock') \gexec
SELECT pg_temp.wait_gone((SELECT v::int FROM bc_cmd WHERE k = 'pid5'));
INSERT INTO bc_cmd SELECT 'locks5', count(*)::text FROM pg_locks
  WHERE relation = 'bc_test_cmd_lock'::regclass AND mode = 'ShareUpdateExclusiveLock';
SELECT dblink_disconnect('h5');
\o

SELECT is((SELECT v FROM bc_cmd WHERE k = 'cause5') || ': ' || (SELECT v FROM bc_cmd WHERE k = 'cmd5'),
          format('lock keeps vacuum off: SELECT pg_terminate_backend(%s);', (SELECT v FROM bc_cmd WHERE k = 'pid5')),
          'idle lock holder: the cause is the lock, and the command terminates the session');
SELECT is((SELECT v FROM bc_cmd WHERE k = 'locks5'), '0',
          'idle lock holder: running the printed command releases the lock vacuum needs');

SELECT * FROM finish();

\o /dev/null
DROP TABLE bc_test_cmd_idle, bc_test_cmd_active, bc_test_cmd_savepoint, bc_test_cmd_otherdb, bc_test_cmd_lock;
DROP TABLE bc_cmd;
\o
