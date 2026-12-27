-- test/08_update.sql: the 0.7.0 to 0.7.1 update path changes nothing but the version.
--
-- 0.7.1 ships no SQL. A database at 0.7.0, or at 0.6.0 going through 0.7.0, must reach 0.7.1 and
-- end with exactly the objects a fresh 0.7.1 install has: same functions, same bodies, same view.
\set ON_ERROR_STOP 1
\set QUIET 1
\o /dev/null
SET client_min_messages = warning;

CREATE EXTENSION IF NOT EXISTS pgtap;
DROP EXTENSION IF EXISTS pg_bloat_cause;
CREATE EXTENSION pg_bloat_cause;

-- One fingerprint for every object the extension owns: functions with their arguments and bodies,
-- and the view definition.
CREATE TEMP TABLE bc_fp (label text, fp text);
CREATE FUNCTION pg_temp.bc_fingerprint() RETURNS text LANGUAGE sql AS $$
  SELECT md5(string_agg(x, E'\n' ORDER BY x)) FROM (
    SELECT p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')' || md5(p.prosrc) AS x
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
CREATE EXTENSION pg_bloat_cause VERSION '0.7.0';
ALTER EXTENSION pg_bloat_cause UPDATE TO '0.7.1';
INSERT INTO bc_fp SELECT 'from 0.7.0', pg_temp.bc_fingerprint();
CREATE TEMP TABLE bc_ver AS SELECT extversion AS v FROM pg_extension WHERE extname = 'pg_bloat_cause';

DROP EXTENSION pg_bloat_cause;
CREATE EXTENSION pg_bloat_cause VERSION '0.6.0';
ALTER EXTENSION pg_bloat_cause UPDATE;
INSERT INTO bc_fp SELECT 'from 0.6.0', pg_temp.bc_fingerprint();
\o
\unset QUIET

SELECT plan(4);

SELECT is((SELECT v FROM bc_ver), '0.7.1', '0.7.0 updates to 0.7.1');
SELECT is((SELECT fp FROM bc_fp WHERE label = 'from 0.7.0'), (SELECT fp FROM bc_fp WHERE label = 'fresh'),
          'after 0.7.0 -> 0.7.1 every function, body and view equals a fresh 0.7.1 install');
SELECT is((SELECT extversion FROM pg_extension WHERE extname = 'pg_bloat_cause'), '0.7.1',
          '0.6.0 updates to the default 0.7.1');
SELECT is((SELECT fp FROM bc_fp WHERE label = 'from 0.6.0'), (SELECT fp FROM bc_fp WHERE label = 'fresh'),
          'after 0.6.0 -> 0.7.0 -> 0.7.1 the objects equal a fresh 0.7.1 install');

SELECT * FROM finish();

\o /dev/null
DROP TABLE bc_fp;
DROP TABLE bc_ver;
\o
