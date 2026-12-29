-- test/12_search_path.sql: no caller's search_path chooses what an extension function runs.
--
-- Up to 0.7.2 the functions ran with the caller's search_path. A role that can create objects in a
-- schema the caller puts ahead of pg_catalog (or that a monitoring job's path names first) could
-- plant current_setting(), pg_notify(), an = operator or a pg_stat_activity view there and have it
-- run inside the extension, with the caller's privileges, often a superuser's. 0.8.0 pins every
-- function to search_path = pg_catalog, pg_temp, qualifies the extension's own objects with its
-- schema, and calls pgstattuple through the schema that extension was installed in.
-- No function has a SQL-standard body: test/13 covers why and what that protects against.
--
-- This file plants look-alikes of what the bodies use in a schema, puts that schema first, calls
-- every function and the view, and asserts that none of the look-alikes ran. Each look-alike writes
-- its name to a canary table when it runs, so a failure names what was reached. The plants are made
-- and rolled back inside one transaction; the fixture table is made before it, so its statistics
-- can be flushed (support/wait.sql).
\set ON_ERROR_STOP 1
\set QUIET 1
\o /dev/null
SET client_min_messages = warning;
\ir support/wait.sql
CREATE EXTENSION IF NOT EXISTS pgtap;
CREATE EXTENSION IF NOT EXISTS pg_bloat_cause;
CREATE EXTENSION IF NOT EXISTS pgstattuple;

-- A table with dead rows and autovacuum off, so the readers have a finding to build sentences for.
DROP TABLE IF EXISTS bc_sp;
CREATE TABLE bc_sp (id int PRIMARY KEY, v text) WITH (autovacuum_enabled = false);
INSERT INTO bc_sp SELECT g, 'new' FROM generate_series(1, 3000) g;
ANALYZE bc_sp;
UPDATE bc_sp SET v = 'paid' WHERE id % 2 = 0;
\o
-- Flush boundary (see support/wait.sql): the backend reports its own counts when this command ends.
SELECT pg_sleep(1.2);
SELECT pg_temp.wait_until(
  $cond$SELECT EXISTS (SELECT 1 FROM bloat_cause_findings() WHERE relname = 'bc_sp')$cond$,
  'bc_sp to appear in the findings');

\o /dev/null
BEGIN;

CREATE SCHEMA bc_sp_evil;
CREATE TABLE bc_sp_evil.canary (fn text);
CREATE FUNCTION bc_sp_evil.hit(fn text) RETURNS boolean
LANGUAGE plpgsql AS $hit$
BEGIN
  INSERT INTO bc_sp_evil.canary VALUES (fn);
  RETURN true;
END
$hit$;

-- Functions with the exact signatures of the pg_catalog ones the bodies call. With the planted
-- schema ahead of pg_catalog on the path, an exact match there wins.
CREATE FUNCTION bc_sp_evil.current_setting(text) RETURNS text LANGUAGE plpgsql AS
  $f$BEGIN PERFORM bc_sp_evil.hit('current_setting'); RETURN pg_catalog.current_setting($1); END$f$;
CREATE FUNCTION bc_sp_evil.statement_timestamp() RETURNS timestamptz LANGUAGE plpgsql AS
  $f$BEGIN PERFORM bc_sp_evil.hit('statement_timestamp'); RETURN pg_catalog.statement_timestamp(); END$f$;
CREATE FUNCTION bc_sp_evil.pg_is_in_recovery() RETURNS boolean LANGUAGE plpgsql AS
  $f$BEGIN PERFORM bc_sp_evil.hit('pg_is_in_recovery'); RETURN pg_catalog.pg_is_in_recovery(); END$f$;
CREATE FUNCTION bc_sp_evil.pg_notify(text, text) RETURNS void LANGUAGE plpgsql AS
  $f$BEGIN PERFORM bc_sp_evil.hit('pg_notify'); END$f$;
CREATE FUNCTION bc_sp_evil.lower(text) RETURNS text LANGUAGE plpgsql AS
  $f$BEGIN PERFORM bc_sp_evil.hit('lower'); RETURN pg_catalog.lower($1); END$f$;
CREATE FUNCTION bc_sp_evil.pg_relation_size(regclass) RETURNS bigint LANGUAGE plpgsql AS
  $f$BEGIN PERFORM bc_sp_evil.hit('pg_relation_size'); RETURN pg_catalog.pg_relation_size($1); END$f$;
CREATE FUNCTION bc_sp_evil.pg_total_relation_size(regclass) RETURNS bigint LANGUAGE plpgsql AS
  $f$BEGIN PERFORM bc_sp_evil.hit('pg_total_relation_size'); RETURN pg_catalog.pg_total_relation_size($1); END$f$;
CREATE FUNCTION bc_sp_evil.age(xid) RETURNS integer LANGUAGE plpgsql AS
  $f$BEGIN PERFORM bc_sp_evil.hit('age'); RETURN pg_catalog.age($1); END$f$;
CREATE FUNCTION bc_sp_evil.quote_ident(text) RETURNS text LANGUAGE plpgsql AS
  $f$BEGIN PERFORM bc_sp_evil.hit('quote_ident'); RETURN pg_catalog.quote_ident($1); END$f$;

-- Operators: = on name and on text, which every catalog join and filter uses.
CREATE FUNCTION bc_sp_evil.name_eq(name, name) RETURNS boolean LANGUAGE plpgsql AS
  $f$BEGIN PERFORM bc_sp_evil.hit('= (name)'); RETURN $1 OPERATOR(pg_catalog.=) $2; END$f$;
CREATE OPERATOR bc_sp_evil.= (LEFTARG = name, RIGHTARG = name, FUNCTION = bc_sp_evil.name_eq);
CREATE FUNCTION bc_sp_evil.text_eq(text, text) RETURNS boolean LANGUAGE plpgsql AS
  $f$BEGIN PERFORM bc_sp_evil.hit('= (text)'); RETURN $1 OPERATOR(pg_catalog.=) $2; END$f$;
CREATE OPERATOR bc_sp_evil.= (LEFTARG = text, RIGHTARG = text, FUNCTION = bc_sp_evil.text_eq);

-- Relations: views named like the catalogs and statistics views the bodies read. An unqualified
-- name in a body that runs on the caller's path finds these first.
CREATE VIEW bc_sp_evil.pg_class AS
  SELECT * FROM pg_catalog.pg_class WHERE bc_sp_evil.hit('pg_class');
CREATE VIEW bc_sp_evil.pg_namespace AS
  SELECT * FROM pg_catalog.pg_namespace WHERE bc_sp_evil.hit('pg_namespace');
CREATE VIEW bc_sp_evil.pg_stat_activity AS
  SELECT * FROM pg_catalog.pg_stat_activity WHERE bc_sp_evil.hit('pg_stat_activity');
CREATE VIEW bc_sp_evil.pg_stat_user_tables AS
  SELECT * FROM pg_catalog.pg_stat_user_tables WHERE bc_sp_evil.hit('pg_stat_user_tables');
CREATE VIEW bc_sp_evil.pg_stat_all_tables AS
  SELECT * FROM pg_catalog.pg_stat_all_tables WHERE bc_sp_evil.hit('pg_stat_all_tables');
CREATE VIEW bc_sp_evil.pg_extension AS
  SELECT * FROM pg_catalog.pg_extension WHERE bc_sp_evil.hit('pg_extension');

-- pgstattuple look-alikes: before 0.8.0 bloat_cause_measure() called these unqualified.
CREATE FUNCTION bc_sp_evil.pgstattuple(regclass)
RETURNS TABLE (tuple_count bigint, dead_tuple_count bigint, dead_tuple_len bigint)
LANGUAGE plpgsql AS
  $f$BEGIN PERFORM bc_sp_evil.hit('pgstattuple'); RETURN QUERY SELECT 0::bigint, 0::bigint, 0::bigint; END$f$;
CREATE FUNCTION bc_sp_evil.pgstattuple_approx(regclass)
RETURNS TABLE (approx_tuple_count bigint, dead_tuple_count bigint, dead_tuple_len bigint)
LANGUAGE plpgsql AS
  $f$BEGIN PERFORM bc_sp_evil.hit('pgstattuple_approx'); RETURN QUERY SELECT 0::bigint, 0::bigint, 0::bigint; END$f$;

-- And look-alikes of the extension's own objects, which its bodies must reach through its schema.
CREATE FUNCTION bc_sp_evil.bloat_cause_age(interval) RETURNS text LANGUAGE plpgsql AS
  $f$BEGIN PERFORM bc_sp_evil.hit('bloat_cause_age'); RETURN 'x'; END$f$;
CREATE FUNCTION bc_sp_evil.bloat_cause_findings(interval, bigint)
RETURNS SETOF public.bloat_cause LANGUAGE plpgsql AS
  $f$BEGIN PERFORM bc_sp_evil.hit('bloat_cause_findings'); END$f$;
CREATE TABLE bc_sp_evil.bloat_cause_history (LIKE public.bloat_cause_history);
CREATE FUNCTION bc_sp_evil.history_hit() RETURNS trigger LANGUAGE plpgsql AS
  $f$BEGIN PERFORM bc_sp_evil.hit('bloat_cause_history'); RETURN NULL; END$f$;
CREATE TRIGGER bc_sp_evil_history BEFORE INSERT OR DELETE ON bc_sp_evil.bloat_cause_history
  FOR EACH STATEMENT EXECUTE FUNCTION bc_sp_evil.history_hit();

-- Runs one statement with the planted schema first and returns the error, or NULL. Its own SET
-- clause is what puts the plants on the path; the statement inherits it, as a caller's would. It
-- uses no operator or function the plants shadow.
CREATE FUNCTION pg_temp.run_planted(q text) RETURNS text
LANGUAGE plpgsql
SET search_path = bc_sp_evil, pg_catalog, public
AS $run$
BEGIN
  EXECUTE q;
  RETURN NULL;
EXCEPTION WHEN OTHERS THEN
  RETURN SQLERRM;
END
$run$;

CREATE TEMP TABLE bc_sp_runs (q text, err text);
INSERT INTO bc_sp_runs
SELECT q, pg_temp.run_planted(q) FROM unnest(ARRAY[
  'SELECT count(*) FROM public.bloat_cause',
  'SELECT count(*) FROM public.bloat_cause_findings()',
  'SELECT count(*) FROM public.bloat_cause_text()',
  'SELECT count(*) FROM public.bloat_cause_holder()',
  'SELECT count(*) FROM public.bloat_cause_command()',
  'SELECT count(*) FROM public.bloat_cause_measure(''public'', ''bc_sp'')',
  'SELECT count(*) FROM public.bloat_cause_measure(''public'', ''bc_sp'', ''exact'')',
  'SELECT count(*) FROM public.bloat_cause_context(''public'', ''bc_sp'')',
  'SELECT count(*) FROM public.bloat_cause_reclaim(''public'', ''bc_sp'')',
  'SELECT count(*) FROM public.bloat_cause_toast(''public'', ''bc_sp'')',
  'SELECT count(*) FROM public.bloat_cause_sample(0, 0)',
  'SELECT public.bloat_cause_prune(interval ''0 seconds'')',
  'SELECT public.bloat_cause_notify(min_dead_pct => 0, min_dead_bytes => 1)',
  'SELECT public.bloat_cause_notify_resolved(min_dead_pct => 0, min_dead_bytes => 1)',
  'SELECT public.bloat_cause_age(interval ''90 minutes'')'
]) q;
\o

SELECT plan(5);

SELECT is(
    (SELECT string_agg(p.oid::regprocedure::text, ', ' ORDER BY p.oid::regprocedure::text)
       FROM pg_proc p
       JOIN pg_depend d ON d.objid = p.oid
                       AND d.classid = 'pg_proc'::regclass
                       AND d.refclassid = 'pg_extension'::regclass
                       AND d.deptype = 'e'
       JOIN pg_extension e ON e.oid = d.refobjid
      WHERE e.extname = 'pg_bloat_cause'
        AND p.prokind IN ('f', 'p', 'w')
        -- every language this extension writes functions in; C functions are not checked
        AND p.prolang IN (SELECT oid FROM pg_language WHERE lanname IN ('sql', 'plpgsql'))
        AND NOT EXISTS (
            SELECT 1 FROM unnest(p.proconfig) c
             WHERE c ~ '^search_path="?pg_catalog"?, ?"?pg_temp"?$'
        )),
    NULL,
    'every extension function pins search_path to pg_catalog, pg_temp');

SELECT is((SELECT count(*)::int FROM bc_sp_runs WHERE err IS NULL), 15,
          'every function and the view still run with the planted schema first on the path');

SELECT is((SELECT string_agg(q || ': ' || err, '; ') FROM bc_sp_runs WHERE err IS NOT NULL), NULL,
          'and none of them raised');

SELECT is((SELECT string_agg(DISTINCT fn, ', ' ORDER BY fn) FROM bc_sp_evil.canary), NULL,
          'no planted function, operator, view, pgstattuple or own-object look-alike ran');

SELECT is((SELECT string_agg(p.oid::regprocedure::text, ', ') FROM pg_proc p
             JOIN pg_depend d ON d.classid = 'pg_proc'::regclass AND d.objid = p.oid AND d.deptype = 'e'
             JOIN pg_extension e ON e.oid = d.refobjid AND e.extname = 'pg_bloat_cause'
            WHERE p.prosqlbody IS NOT NULL),
          NULL,
          'no function has a SQL-standard body, which would bind its operators in the installer''s path');

SELECT * FROM finish();
ROLLBACK;

\o /dev/null
DROP TABLE IF EXISTS bc_sp;
\o
