-- test/08_update.sql: the update paths to 0.8.0 end with exactly a fresh 0.8.0 install.
--
-- 0.8.0 replaces bloat_cause_findings() in place and adds bloat_cause_reclaim(); 0.7.2 replaced
-- three functions in place (bloat_cause_findings, bloat_cause_holder, bloat_cause_command). A
-- database at 0.7.2, or at 0.6.0 going through 0.7.0, 0.7.1 and 0.7.2, must reach 0.8.0 and end
-- with the objects a fresh install has: same functions, same bodies, same comments, same view.
-- The comments are in the fingerprint from 0.7.2, because the update script copies them
-- and a comment left behind would describe the old behaviour.
\set ON_ERROR_STOP 1
\set QUIET 1
\o /dev/null
SET client_min_messages = warning;

CREATE EXTENSION IF NOT EXISTS pgtap;
DROP EXTENSION IF EXISTS pg_bloat_cause;
CREATE EXTENSION pg_bloat_cause;

-- One fingerprint for every object the extension owns: functions with their arguments, bodies
-- (string or SQL-standard), SET clauses and comments, and the view definition. The SET clauses are
-- in it because the update pins search_path with ALTER FUNCTION, which a body hash would not see.
CREATE TEMP TABLE bc_fp (label text, fp text);
CREATE FUNCTION pg_temp.bc_fingerprint() RETURNS text LANGUAGE sql AS $$
  SELECT md5(string_agg(x, E'\n' ORDER BY x)) FROM (
    SELECT p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')' || md5(p.prosrc)
           || md5(coalesce(pg_get_function_sqlbody(p.oid), ''))
           || md5(coalesce(array_to_string(p.proconfig, '|'), ''))
           || md5(coalesce(obj_description(p.oid, 'pg_proc'), '')) AS x
      FROM pg_proc p JOIN pg_depend d ON d.classid = 'pg_proc'::regclass AND d.objid = p.oid
      JOIN pg_extension e ON e.oid = d.refobjid AND e.extname = 'pg_bloat_cause' AND d.deptype = 'e'
    UNION ALL
    SELECT c.relname || md5(coalesce(pg_get_viewdef(c.oid), c.relkind::text))
      FROM pg_class c JOIN pg_depend d ON d.classid = 'pg_class'::regclass AND d.objid = c.oid
      JOIN pg_extension e ON e.oid = d.refobjid AND e.extname = 'pg_bloat_cause' AND d.deptype = 'e'
  ) s
$$;
INSERT INTO bc_fp SELECT 'fresh', pg_temp.bc_fingerprint();

DROP EXTENSION pg_bloat_cause;
CREATE EXTENSION pg_bloat_cause VERSION '0.7.2';
ALTER EXTENSION pg_bloat_cause UPDATE TO '0.8.0';
INSERT INTO bc_fp SELECT 'from 0.7.2', pg_temp.bc_fingerprint();
CREATE TEMP TABLE bc_ver AS SELECT extversion AS v FROM pg_extension WHERE extname = 'pg_bloat_cause';

DROP EXTENSION pg_bloat_cause;
CREATE EXTENSION pg_bloat_cause VERSION '0.6.0';
ALTER EXTENSION pg_bloat_cause UPDATE;
INSERT INTO bc_fp SELECT 'from 0.6.0', pg_temp.bc_fingerprint();
\o
\unset QUIET

SELECT plan(4);

SELECT is((SELECT v FROM bc_ver), '0.8.0', '0.7.2 updates to 0.8.0');
SELECT is((SELECT fp FROM bc_fp WHERE label = 'from 0.7.2'), (SELECT fp FROM bc_fp WHERE label = 'fresh'),
          'after 0.7.2 -> 0.8.0 every function, body, comment and view equals a fresh 0.8.0 install');
SELECT is((SELECT extversion FROM pg_extension WHERE extname = 'pg_bloat_cause'), '0.8.0',
          '0.6.0 updates to the default 0.8.0');
SELECT is((SELECT fp FROM bc_fp WHERE label = 'from 0.6.0'), (SELECT fp FROM bc_fp WHERE label = 'fresh'),
          'after 0.6.0 -> 0.7.0 -> 0.7.1 -> 0.7.2 -> 0.8.0 the objects equal a fresh 0.8.0 install');

SELECT * FROM finish();

\o /dev/null
DROP TABLE bc_fp;
DROP TABLE bc_ver;
\o
