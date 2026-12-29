-- test/13_install_plants.sql: nothing planted before CREATE EXTENSION or the update binds into it.
--
-- test/12 covers the caller's search_path at call time. This file covers the install. A SQL-standard
-- function body (BEGIN ATOMIC or RETURN) is parsed when CREATE EXTENSION or ALTER EXTENSION UPDATE
-- runs it, in that script's search_path, which is the extension's schema with pg_catalog searched
-- implicitly. An operator planted in the extension's schema whose argument types match exactly, where
-- pg_catalog only matches through a cast, wins there and is bound into the body for good: every later
-- call runs it with the caller's rights, whatever search_path the function sets. extract() returns
-- numeric, so "extract(...) / 60" is numeric / integer, which pg_catalog only has as numeric /
-- numeric; "1 || 's'" is integer || text, which pg_catalog only has as anynonarray || text.
--
-- So this file plants those operators in a schema, installs the extension into it fresh and through
-- the 0.7.2 to 0.8.0 update, and checks two things each time: pg_depend shows no extension function
-- bound to an operator or function outside pg_catalog, and calling the functions runs no plant.
-- Everything is rolled back, including the DROP of the extension the earlier files installed.
\set ON_ERROR_STOP 1
\set QUIET 1
\o /dev/null
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS pgtap;
CREATE EXTENSION IF NOT EXISTS pg_bloat_cause;
\o

BEGIN;
SELECT plan(6);

\o /dev/null
CREATE SCHEMA bc_ip_log;
CREATE TABLE bc_ip_log.canary (phase text, op text);
CREATE FUNCTION bc_ip_log.hit(op text) RETURNS void
LANGUAGE plpgsql AS $hit$
BEGIN
  INSERT INTO bc_ip_log.canary VALUES (current_setting('bc_ip.phase', true), op);
END
$hit$;

-- The schema the extension will be installed into, with the plants already in it.
CREATE SCHEMA bc_ip;
CREATE FUNCTION bc_ip.num_div_int(numeric, integer) RETURNS numeric LANGUAGE plpgsql AS
  $f$BEGIN PERFORM bc_ip_log.hit('/ (numeric, integer)'); RETURN $1 OPERATOR(pg_catalog./) $2; END$f$;
CREATE OPERATOR bc_ip./ (LEFTARG = numeric, RIGHTARG = integer, FUNCTION = bc_ip.num_div_int);
CREATE FUNCTION bc_ip.int_cat_text(integer, text) RETURNS text LANGUAGE plpgsql AS
  $f$BEGIN PERFORM bc_ip_log.hit('|| (integer, text)'); RETURN $1::text OPERATOR(pg_catalog.||) $2; END$f$;
CREATE OPERATOR bc_ip.|| (LEFTARG = integer, RIGHTARG = text, FUNCTION = bc_ip.int_cat_text);
CREATE FUNCTION bc_ip.bigint_cat_text(bigint, text) RETURNS text LANGUAGE plpgsql AS
  $f$BEGIN PERFORM bc_ip_log.hit('|| (bigint, text)'); RETURN $1::text OPERATOR(pg_catalog.||) $2; END$f$;
CREATE OPERATOR bc_ip.|| (LEFTARG = bigint, RIGHTARG = text, FUNCTION = bc_ip.bigint_cat_text);

-- Every dependency of an extension function on an operator or function outside pg_catalog.
CREATE FUNCTION pg_temp.foreign_bindings() RETURNS text
LANGUAGE sql AS $$
  SELECT string_agg(d.objid::regprocedure::text || ' -> '
                    || CASE d.refclassid WHEN 'pg_operator'::regclass THEN d.refobjid::regoperator::text
                                         ELSE d.refobjid::regprocedure::text END, '; ' ORDER BY 1)
    FROM pg_depend d
    JOIN pg_depend x ON x.classid = 'pg_proc'::regclass AND x.objid = d.objid AND x.deptype = 'e'
    JOIN pg_extension e ON e.oid = x.refobjid AND e.extname = 'pg_bloat_cause'
   WHERE d.classid = 'pg_proc'::regclass
     AND d.refclassid IN ('pg_operator'::regclass, 'pg_proc'::regclass)
     AND CASE d.refclassid
           WHEN 'pg_operator'::regclass THEN (SELECT o.oprnamespace FROM pg_operator o WHERE o.oid = d.refobjid)
           ELSE (SELECT p.pronamespace FROM pg_proc p WHERE p.oid = d.refobjid)
         END <> 'pg_catalog'::regnamespace
$$;

-- Calls that reach every branch of bloat_cause_age() and the readers that print ages and counts.
CREATE FUNCTION pg_temp.exercise() RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM bc_ip.bloat_cause_age(i)
     FROM unnest(ARRAY[interval '5 seconds', interval '12 minutes', interval '3 hours 5 minutes',
                       interval '4 days']) i;
  PERFORM count(*) FROM bc_ip.bloat_cause_findings();
  PERFORM count(*) FROM bc_ip.bloat_cause_text();
  PERFORM count(*) FROM bc_ip.bloat_cause_command();
END
$$;

-- Fresh install into the planted schema.
DROP EXTENSION pg_bloat_cause CASCADE;
SELECT set_config('bc_ip.phase', 'fresh', true);
CREATE EXTENSION pg_bloat_cause SCHEMA bc_ip;
\o
SELECT is(pg_temp.foreign_bindings(), NULL,
          'fresh install over planted operators: no function is bound to anything outside pg_catalog');
\o /dev/null
SELECT pg_temp.exercise();
\o
SELECT is((SELECT string_agg(DISTINCT op, ', ') FROM bc_ip_log.canary WHERE phase = 'fresh'), NULL,
          'and calling bloat_cause_age() and the readers runs none of the plants');
SELECT is((SELECT bc_ip.bloat_cause_age(interval '3 hours 5 minutes')), '3 h 05 min',
          'bloat_cause_age() still renders its ages');

-- 0.7.2 into the planted schema, then the update to 0.8.0.
\o /dev/null
DROP EXTENSION pg_bloat_cause CASCADE;
SELECT set_config('bc_ip.phase', 'update', true);
CREATE EXTENSION pg_bloat_cause SCHEMA bc_ip VERSION '0.7.2';
ALTER EXTENSION pg_bloat_cause UPDATE TO '0.8.0';
\o
SELECT is((SELECT extversion FROM pg_extension WHERE extname = 'pg_bloat_cause'), '0.8.0',
          'the update over planted operators reaches 0.8.0');
SELECT is(pg_temp.foreign_bindings(), NULL,
          'and after it no function is bound to anything outside pg_catalog');
\o /dev/null
SELECT pg_temp.exercise();
\o
SELECT is((SELECT string_agg(DISTINCT op, ', ') FROM bc_ip_log.canary WHERE phase = 'update'), NULL,
          'and calling bloat_cause_age() and the readers runs none of the plants');

SELECT * FROM finish();
ROLLBACK;
