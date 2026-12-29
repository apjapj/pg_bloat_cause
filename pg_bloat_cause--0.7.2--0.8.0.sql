-- pg_bloat_cause 0.7.2 -> 0.8.0
--
-- Two PostgreSQL 19 features, and on every version a line for stale statistics.
--
-- bloat_cause_findings() adds one "then" line on 19 saying what autovacuum is doing about the table
-- now: vacuuming it (and in which mode: aggressive and failsafe are named), a manual VACUUM running on
-- it, or queued, with its place among the tables autovacuum has due in this database. It reads
-- pg_stat_autovacuum_scores and the mode and started_by columns of pg_stat_progress_vacuum, both new in
-- 19. Replaced in place with the same signature, so grants and the bloat_cause view stay as they are.
--
-- bloat_cause_findings() also adds, on every version, a "then" line when the table's statistics are
-- stale (rows changed since the last ANALYZE past the analyze threshold) or were never gathered. A
-- fact, never a cause.
--
-- bloat_cause_reclaim(schema, table) is new: the statement that gives one table's space back, returned
-- and never run. REPACK (CONCURRENTLY, VERBOSE) on 19 where the table allows it, with the documented
-- old-snapshot caveat; REPACK (VERBOSE) and the reason otherwise; VACUUM (FULL, VERBOSE) before 19.
--
-- Every function now pins search_path = pg_catalog, pg_temp, so neither the caller's search_path
-- nor a schema other roles can create objects in chooses the functions, operators or relations its
-- body reaches. Functions whose bodies do not otherwise change are pinned with ALTER FUNCTION ... SET.
-- bloat_cause_age() gets a SET clause like the others, not a SQL-standard body, which would bind its
-- operators in the path of whoever runs this script; bloat_cause_measure() calls pgstattuple
-- through the schema it is installed in.
--
-- The bodies and comments below are copied from pg_bloat_cause--0.8.0.sql; test/08_update.sql checks
-- that an updated database equals a fresh 0.8.0 install.

\echo Use "ALTER EXTENSION pg_bloat_cause UPDATE TO '0.8.0'" to load this file. \quit

CREATE OR REPLACE FUNCTION @extschema@.bloat_cause_age(i interval)
RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
  SELECT CASE
    WHEN i IS NULL THEN NULL
    WHEN i < interval '1 minute' THEN extract(epoch FROM i)::int || 's'
    WHEN i < interval '1 hour'   THEN floor(extract(epoch FROM i) / 60)::int || ' min'
    WHEN i < interval '2 days'   THEN floor(extract(epoch FROM i) / 3600)::int || ' h '
                                      || lpad((floor(extract(epoch FROM i) / 60)::int % 60)::text, 2, '0') || ' min'
    ELSE floor(extract(epoch FROM i) / 86400)::int || ' days'
  END
$$;

CREATE OR REPLACE FUNCTION @extschema@.bloat_cause_findings(min_holder_age interval DEFAULT interval '1 minute',
                                                 min_standby_xid_gap bigint DEFAULT 1000)
RETURNS TABLE (
  schemaname        name,
  relname           name,
  relid             oid,
  dead_rows         bigint,
  dead_pct          numeric,
  dead_bytes        bigint,
  dead_rows_source  text,
  cause             text,
  cause_detail      text,
  cause_since       timestamptz,
  "then"            text[],
  unknowns          text[]
)
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
  newpage text := CASE WHEN current_setting('server_version_num')::int >= 160000
                       THEN 's.n_tup_newpage_upd' ELSE 'NULL::bigint' END;
  toast_join text := 'LEFT JOIN LATERAL (SELECT * FROM @extschema@.bloat_cause_toast(d.schemaname, d.relname, (d.n_dead_tup * d.heap_bytes / nullif(d.n_live_tup + d.n_dead_tup, 0))::bigint)) toast ON true';
  -- PostgreSQL 19: what autovacuum is doing about the table right now, as a "then" line. Two reads,
  -- both new in 19 or new in shape there: pg_stat_autovacuum_scores (the server's own priority score
  -- and whether autovacuum would vacuum the table) and the mode and started_by columns of
  -- pg_stat_progress_vacuum (normal, aggressive or failsafe; manual, autovacuum or wraparound). On 14
  -- to 18 both pieces are empty strings, so none of this reaches them.
  -- cause_detail is not touched: it travels in the NOTIFY payload, and a line that changes every
  -- sample would not belong there.
  av_cte text := CASE WHEN current_setting('server_version_num')::int >= 190000 THEN $c$
  avq AS (
    SELECT s.relid, s.score, s.do_vacuum, s.for_wraparound,
           row_number() OVER (ORDER BY s.score DESC, s.relid) AS pos,
           count(*) OVER () AS due
      FROM pg_stat_autovacuum_scores s
     WHERE s.do_vacuum OR s.do_analyze
  ),
  avrun AS (
    SELECT p.relid, p.phase, p.mode, p.started_by, a.xact_start
      FROM pg_stat_progress_vacuum p
      LEFT JOIN pg_stat_activity a ON a.pid = p.pid
     WHERE p.datid = (SELECT oid FROM pg_database WHERE datname = current_database())
  ),$c$ ELSE '' END;
  av_line text := CASE WHEN current_setting('server_version_num')::int >= 190000 THEN $l$
         || coalesce(
              (SELECT ARRAY[format('%s%s%s (%s)%s',
                        CASE r.started_by WHEN 'manual' THEN 'a manual VACUUM is running on it now'
                                          WHEN 'autovacuum' THEN 'autovacuum is vacuuming it now'
                                          WHEN 'autovacuum_wraparound' THEN 'autovacuum is vacuuming it now to prevent wraparound'
                                          ELSE 'a vacuum is running on it now' END,
                        CASE r.mode WHEN 'aggressive' THEN ', in aggressive mode'
                                    WHEN 'failsafe' THEN ', in failsafe mode (wraparound is near: no cost delay, no index cleanup)'
                                    ELSE '' END,
                        coalesce(', for ' || @extschema@.bloat_cause_age(statement_timestamp() - r.xact_start), ''),
                        r.phase,
                        CASE WHEN d.found[1] = 'horizon holder'
                             THEN '; it cannot remove these rows while the holder stays' ELSE '' END)]
                 FROM avrun r WHERE r.relid = d.relid LIMIT 1),
              -- Without pg_read_all_stats the progress view hides which table another user's
              -- vacuum is on (measured: relid, mode and started_by come back NULL), so for such a
              -- role a table being vacuumed and a table waiting look the same, and the line says so.
              (SELECT ARRAY[format('%s, %s of %s tables due in this database (score %s)%s',
                        CASE WHEN q.for_wraparound THEN 'queued for autovacuum to prevent wraparound'
                             ELSE 'queued for autovacuum' END,
                        q.pos, q.due, round(q.score::numeric, 2),
                        CASE WHEN NOT (pg_has_role(current_user, 'pg_read_all_stats', 'USAGE')
                                       OR (SELECT rolsuper FROM pg_roles WHERE rolname = current_user))
                             THEN '; this role cannot see whether a worker has already started on it'
                             ELSE '' END)]
                 FROM avq q WHERE q.relid = d.relid AND q.do_vacuum),
              '{}'::text[])$l$ ELSE '' END;
BEGIN
  RETURN QUERY EXECUTE format($q$
  WITH%s
  -- Every horizon holder in the cluster, with the time it started where that is visible.
  -- The horizon holder, by asking bloat_cause_holder() rather than repeating the query. 0.1 through
  -- 0.2 kept this inline, and two copies of "what is holding the horizon back" is how they drift
  -- apart: one gets a fix and the other does not, and the sentences and the command disagree about
  -- which process is the blocker. bloat_cause_holder() is the single answer, and this is its first
  -- reader, so from 0.2 the holder is defined once and used everywhere.
  --
  -- Only the three columns the sentences use are taken: kind, who, since. The function returns more
  -- (pid, gid, slot_name, xid_age) because bloat_cause_command() needs the ones a statement needs,
  -- and none of those change what a sentence says, which is why every evidence file in this
  -- repository is byte-identical across this change. xid_age is still needed, to order.
  oldest AS (
    SELECT kind, who, since
      FROM @extschema@.bloat_cause_holder($1, $2)
     ORDER BY xid_age DESC NULLS LAST
     LIMIT 1
  ),
  t AS (
    SELECT s.schemaname, s.relname, s.relid, s.n_dead_tup, s.n_live_tup, s.n_ins_since_vacuum,
           s.n_tup_upd, s.n_tup_hot_upd, %s AS n_tup_newpage_upd,
           greatest(s.last_vacuum, s.last_autovacuum) AS last_clean,
           s.n_mod_since_analyze, greatest(s.last_analyze, s.last_autoanalyze) AS last_stats,
           c.reltuples, c.reloptions,
           pg_relation_size(s.relid) AS heap_bytes
      FROM pg_stat_user_tables s
      JOIN pg_class c ON c.oid = s.relid
     WHERE s.n_dead_tup > 0
  ),
  opt AS (
    SELECT t.*,
           coalesce((SELECT option_value::bool FROM pg_options_to_table(t.reloptions) WHERE option_name = 'autovacuum_enabled'), true)
             AND current_setting('autovacuum')::bool AS av_on,
           coalesce((SELECT option_value::bigint FROM pg_options_to_table(t.reloptions) WHERE option_name = 'autovacuum_vacuum_threshold'),
                    current_setting('autovacuum_vacuum_threshold')::bigint)
           + coalesce((SELECT option_value::float8 FROM pg_options_to_table(t.reloptions) WHERE option_name = 'autovacuum_vacuum_scale_factor'),
                      current_setting('autovacuum_vacuum_scale_factor')::float8) * greatest(t.reltuples, 0) AS own_trigger,
           current_setting('autovacuum_vacuum_threshold')::bigint
           + current_setting('autovacuum_vacuum_scale_factor')::float8 * greatest(t.reltuples, 0) AS default_trigger,
           coalesce((SELECT option_value::bigint FROM pg_options_to_table(t.reloptions) WHERE option_name = 'autovacuum_vacuum_insert_threshold'),
                    current_setting('autovacuum_vacuum_insert_threshold')::bigint)
           + coalesce((SELECT option_value::float8 FROM pg_options_to_table(t.reloptions) WHERE option_name = 'autovacuum_vacuum_insert_scale_factor'),
                      current_setting('autovacuum_vacuum_insert_scale_factor')::float8) * greatest(t.reltuples, 0) AS own_insert_trigger,
           -- The analyze trigger, resolved the same way. Past it, the statistics are stale (0.8.0).
           coalesce((SELECT option_value::bigint FROM pg_options_to_table(t.reloptions) WHERE option_name = 'autovacuum_analyze_threshold'),
                    current_setting('autovacuum_analyze_threshold')::bigint)
           + coalesce((SELECT option_value::float8 FROM pg_options_to_table(t.reloptions) WHERE option_name = 'autovacuum_analyze_scale_factor'),
                      current_setting('autovacuum_analyze_scale_factor')::float8) * greatest(t.reltuples, 0) AS own_analyze_trigger
      FROM t
  ),
  -- A granted lock on the table, held by a client, in a mode that conflicts with the SHARE UPDATE
  -- EXCLUSIVE a vacuum needs. s7 measured that an ordinary autovacuum skips such a table rather than
  -- wait, so the lock is the evidence, not a waiting worker.
  locks AS (
    SELECT l.relation, min(a.pid) AS pid, string_agg(DISTINCT l.mode, ', ') AS modes, min(a.xact_start) AS since,
           min(coalesce(nullif(a.application_name, ''), 'no application_name')) AS app
      FROM pg_locks l
      JOIN pg_stat_activity a ON a.pid = l.pid
     WHERE l.locktype = 'relation' AND l.granted AND a.pid <> pg_backend_pid()
       -- This database only. A relation oid is unique within one database, not across them: a
       -- database made from a template that had tables carries the same oids, so a lock in the
       -- other database would be pinned on a table here. Added in 0.7.2.
       AND l.database = (SELECT oid FROM pg_database WHERE datname = current_database())
       AND a.backend_type = 'client backend'
       AND l.mode IN ('ShareUpdateExclusiveLock', 'ShareLock', 'ShareRowExclusiveLock', 'ExclusiveLock', 'AccessExclusiveLock')
     GROUP BY l.relation
  ),
  -- An anti-wraparound autovacuum waiting on a table. Unlike an ordinary one it does wait, visibly.
  wrap AS (
    SELECT l.relation, a.pid
      FROM pg_stat_activity a
      JOIN pg_locks l ON l.pid = a.pid AND NOT l.granted AND l.locktype = 'relation'
     WHERE a.backend_type = 'autovacuum worker' AND a.query LIKE '%%(to prevent wraparound)%%'
  ),
  judged AS (
    SELECT o.*,
           h.kind AS h_kind, h.who AS h_who, h.since AS h_since,
           -- Binding: a vacuum finished after the holder started and dead rows remain. For a standby
           -- the start is not visible, so a vacuum having run while its slot holds the oldest horizon
           -- is the test. With no vacuum at all, nothing is decided here: see unknowns.
           (h.kind IS NOT NULL AND o.last_clean IS NOT NULL
            AND (h.since IS NULL OR o.last_clean > h.since)) AS h_binds,
           -- Present but not established: no vacuum at all, or none since the holder started. Either
           -- way the dead rows may or may not be older than the holder, and only a VACUUM can tell.
           (h.kind IS NOT NULL AND NOT (o.last_clean IS NOT NULL AND (h.since IS NULL OR o.last_clean > h.since))) AS h_unknown,
           lk.pid AS lock_pid, lk.modes AS lock_modes, lk.since AS lock_since, lk.app AS lock_app,
           w.pid AS wrap_pid
      FROM opt o
      LEFT JOIN oldest h ON true
      LEFT JOIN locks lk ON lk.relation = o.relid
      LEFT JOIN wrap w ON w.relation = o.relid
  ),
  causes AS (
    SELECT j.*,
      array_remove(ARRAY[
        CASE WHEN j.h_binds THEN 'horizon holder' END,
        CASE WHEN j.wrap_pid IS NOT NULL THEN 'lock blocks anti-wraparound vacuum'
             WHEN j.lock_pid IS NOT NULL THEN 'lock keeps vacuum off' END,
        CASE WHEN NOT j.av_on THEN 'autovacuum disabled'
             WHEN j.n_dead_tup > j.default_trigger AND j.n_dead_tup <= j.own_trigger
                  AND coalesce(j.n_ins_since_vacuum, 0) <= j.own_insert_trigger THEN 'autovacuum thresholds not reached'
             WHEN j.n_dead_tup > j.own_trigger AND j.lock_pid IS NULL AND NOT coalesce(j.h_binds, false)
                  THEN 'autovacuum behind' END,
        CASE WHEN j.n_tup_upd > 0 AND j.n_tup_hot_upd::numeric / j.n_tup_upd < 0.5 THEN 'updates not HOT' END
      ], NULL) AS found
      FROM judged j
  ),
  described AS (
    SELECT c.*,
      ARRAY(SELECT CASE f
        WHEN 'horizon holder' THEN
          format('held back by %%s%%s%%s', c.h_who,
                 coalesce(' for ' || @extschema@.bloat_cause_age(statement_timestamp() - c.h_since), ''),
                 CASE WHEN c.h_kind = 'standby'
                      THEN '; the query holding it is on the standby, and the fix is there'
                      ELSE '' END)
        WHEN 'lock blocks anti-wraparound vacuum' THEN
          format('an anti-wraparound autovacuum is waiting on a lock that session %%s (%%s) has held for %%s (%%s)',
                 c.lock_pid, c.lock_app, @extschema@.bloat_cause_age(statement_timestamp() - c.lock_since), c.lock_modes)
        WHEN 'lock keeps vacuum off' THEN
          format('session %%s (%%s) has held %%s on it for %%s, which vacuum needs, so autovacuum skips the table',
                 c.lock_pid, c.lock_app, c.lock_modes, @extschema@.bloat_cause_age(statement_timestamp() - c.lock_since))
        WHEN 'autovacuum disabled' THEN
          format('autovacuum is disabled on this table (%%s dead rows against a threshold of %%s)', c.n_dead_tup, round(c.own_trigger))
        WHEN 'autovacuum thresholds not reached' THEN
          format('its own autovacuum thresholds (%%s dead rows, %%s inserted rows) are never reached', round(c.own_trigger), round(c.own_insert_trigger))
        WHEN 'autovacuum behind' THEN
          format('past its autovacuum threshold of %%s and not yet vacuumed', round(c.own_trigger))
        WHEN 'updates not HOT' THEN
          format('%%s of %%s updates were not HOT%%s', c.n_tup_upd - c.n_tup_hot_upd, c.n_tup_upd,
                 CASE WHEN c.n_tup_newpage_upd IS NULL
                      THEN '; on this version an indexed-column update cannot be told from a full page'
                      WHEN c.n_tup_upd - c.n_tup_hot_upd - c.n_tup_newpage_upd > 0
                      THEN format('; at least %%s because an indexed column changed', c.n_tup_upd - c.n_tup_hot_upd - c.n_tup_newpage_upd)
                      ELSE '; how many of them because an indexed column changed cannot be told' END)
        END FROM unnest(c.found) WITH ORDINALITY AS u(f, n) ORDER BY n) AS details
      FROM causes c
  )
  SELECT d.schemaname, d.relname, d.relid, d.n_dead_tup,
         round(100.0 * d.n_dead_tup / nullif(d.n_live_tup + d.n_dead_tup, 0), 1),
         (d.n_dead_tup * d.heap_bytes / nullif(d.n_live_tup + d.n_dead_tup, 0))::bigint,
         'estimated'::text,
         d.found[1],
         d.details[1],
         CASE d.found[1] WHEN 'horizon holder' THEN d.h_since
                         WHEN 'lock keeps vacuum off' THEN d.lock_since
                         WHEN 'lock blocks anti-wraparound vacuum' THEN d.lock_since END,
         coalesce(d.details[2:], '{}'::text[])%s
         -- Stale statistics (0.8.0), a fact and never a cause: VACUUM updates reltuples too, so old
         -- statistics do not keep dead rows from being removed. They do make the autovacuum
         -- thresholds above (computed from reltuples) and the planner's row counts old, and ANALYZE
         -- is the cheap fix. reltuples < 0 is "never vacuumed or analyzed" on 14 and later.
         || CASE WHEN d.reltuples < 0
                 THEN ARRAY[format('its statistics have never been gathered, so the autovacuum thresholds here start from a row count of 0; ANALYZE %%I.%%I gathers them', d.schemaname, d.relname)]
                 WHEN d.n_mod_since_analyze > d.own_analyze_trigger
                 THEN ARRAY[format('its statistics are stale: %%s rows changed since the last ANALYZE%%s, past its analyze threshold of %%s, so the autovacuum thresholds here use an old row count; ANALYZE %%I.%%I refreshes them',
                                   d.n_mod_since_analyze,
                                   coalesce(' (' || @extschema@.bloat_cause_age(statement_timestamp() - d.last_stats) || ' ago)', ', which has never run'),
                                   round(d.own_analyze_trigger), d.schemaname, d.relname)]
                 ELSE '{}'::text[] END
         || CASE WHEN toast.status IN ('estimated', 'empty') AND toast.line IS NOT NULL
                 THEN ARRAY[toast.line] ELSE '{}'::text[] END,
         -- A role without pg_read_all_stats sees other users' sessions with backend_xmin and xact_start
         -- hidden, so a session holding the horizon is simply absent from "holders" and the table's
         -- finding drops to the next cause down without a word. Found by testing the grants: the same
         -- table read "held back by session ..." with the role and "autovacuum is disabled" without it.
         -- Unknown must not be flattened into absent, so every row says what this role cannot see.
         CASE WHEN NOT (pg_has_role(current_user, 'pg_read_all_stats', 'USAGE')
                        OR (SELECT rolsuper FROM pg_roles WHERE rolname = current_user))
              THEN ARRAY['this role cannot see other users'' sessions (it lacks pg_read_all_stats), so a session holding these rows back would not appear here']
              ELSE '{}'::text[] END
         ||
         CASE WHEN d.h_unknown
              THEN ARRAY[format('%%s is present, but whether it holds these rows back is not established: %%s. Run VACUUM (VERBOSE) on it; "dead but not yet removable" above zero means it does',
                                d.h_who,
                                CASE WHEN d.last_clean IS NULL THEN 'this table has never been vacuumed'
                                     ELSE 'this table has not been vacuumed since it began' END)]
              ELSE '{}'::text[] END
         || CASE WHEN toast.status = 'not_established'
                 THEN ARRAY[toast.line] ELSE '{}'::text[] END
    FROM described d
%s
   WHERE cardinality(d.found) > 0 OR d.h_unknown
   ORDER BY 6 DESC NULLS LAST
  $q$, av_cte, newpage, av_line, toast_join) USING min_holder_age, min_standby_xid_gap;
END
$fn$;

CREATE OR REPLACE FUNCTION @extschema@.bloat_cause_measure(schema name, table_name name, mode text DEFAULT 'approx')
RETURNS TABLE (
  schemaname       name,
  relname          name,
  relid            oid,
  dead_rows        bigint,
  live_rows        bigint,
  dead_bytes       bigint,
  dead_pct         numeric,
  dead_rows_source text
)
LANGUAGE plpgsql STABLE
SET lock_timeout = '1s'
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
  v_relid oid;
  v_live  bigint;
  v_dead  bigint;
  v_dlen  bigint;
  v_pst   name;
BEGIN
  IF mode NOT IN ('approx', 'exact') THEN
    RAISE EXCEPTION 'mode must be approx or exact, not %', mode
      USING ERRCODE = '22023',
            HINT = 'approx reads only the pages the visibility map does not cover; exact reads the whole table';
  END IF;

  SELECT c.oid INTO v_relid
    FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
   WHERE n.nspname = schema AND c.relname = table_name AND c.relkind IN ('r', 'm');
  IF v_relid IS NULL THEN
    RAISE EXCEPTION 'no ordinary table named %.%', schema, table_name USING ERRCODE = '42P01';
  END IF;

  -- Checked before the read, so the error is about the extension rather than about a name the
  -- planner could not resolve. search_path is pinned to pg_catalog, pg_temp, so pgstattuple is
  -- called through the schema its extension was installed in, read from the catalog here, and is
  -- never found by name on a path.
  SELECT n.nspname INTO v_pst
    FROM pg_extension e JOIN pg_namespace n ON n.oid = e.extnamespace
   WHERE e.extname = 'pgstattuple';
  IF v_pst IS NULL THEN
    RAISE EXCEPTION 'pgstattuple is not installed, and bloat_cause_measure() reads the table rather than the statistics'
      USING ERRCODE = '0A000',
            HINT = 'CREATE EXTENSION pgstattuple; and call it again';
  END IF;

  -- pgstattuple() and pgstattuple_approx() name the live count differently: tuple_count against
  -- approx_tuple_count. The dead counts share a name. Reading it through EXECUTE is what lets the
  -- three columns be selected per mode.
  IF mode = 'exact' THEN
    -- %s::regclass, NOT %L. %L quotes the oid, so pgstattuple received the string '19223' and looked
    -- up a RELATION NAMED 19223, which does not exist: 'relation "19223" does not exist'. Casting the
    -- oid avoids a name lookup entirely, which is both correct and safer, because resolving a name
    -- is what checks the caller's schema privileges.
    EXECUTE format('SELECT tuple_count, dead_tuple_count, dead_tuple_len FROM %I.pgstattuple(%s::regclass)', v_pst, v_relid)
       INTO v_live, v_dead, v_dlen;
  ELSE
    EXECUTE format('SELECT approx_tuple_count, dead_tuple_count, dead_tuple_len FROM %I.pgstattuple_approx(%s::regclass)', v_pst, v_relid)
       INTO v_live, v_dead, v_dlen;
  END IF;

  RETURN QUERY SELECT schema, table_name, v_relid,
                      v_dead,
                      v_live,
                      v_dlen,
                      round(100.0 * v_dead / nullif(v_live + v_dead, 0), 1),
                      'measured'::text;
END
$fn$;

CREATE FUNCTION @extschema@.bloat_cause_reclaim(p_schema name, p_table name,
                                                 min_holder_age interval DEFAULT interval '1 minute',
                                                 min_standby_xid_gap bigint DEFAULT 1000)
RETURNS TABLE (
  schemaname name,
  relname    name,
  command    text,
  -- What running it costs, as in bloat_cause_command(): the statement alone reads as harmless.
  loses      text
)
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
  c           record;
  f           record;
  blocker     text;
  bad_indexes text;
  rewrite_costs CONSTANT text := 'It needs free disk for a full copy of the table and its indexes, and while it runs it holds back the cleanup horizon for every other table, like any long transaction';
BEGIN
  SELECT cl.oid, n.nspname, cl.relname, cl.relkind, cl.relpersistence, cl.relreplident, cl.reloptions,
         am.amname
    INTO c
    FROM pg_class cl
    JOIN pg_namespace n ON n.oid = cl.relnamespace
    LEFT JOIN pg_am am ON am.oid = cl.relam
   WHERE n.nspname = p_schema AND cl.relname = p_table
     AND cl.relkind IN ('r', 'm', 'p');

  IF NOT FOUND THEN
    RAISE EXCEPTION 'no table named %.%', p_schema, p_table USING ERRCODE = '42P01';
  END IF;

  schemaname := c.nspname;
  relname    := c.relname;

  -- The cause first. Only the causes that stop a rewrite from helping withhold the statement.
  SELECT x.cause, x.cause_detail INTO f
    FROM @extschema@.bloat_cause_findings(min_holder_age, min_standby_xid_gap) x
   WHERE x.relid = c.oid;

  IF f.cause = 'horizon holder' THEN
    command := NULL;
    loses   := format('nothing to run yet: the table is %s. A rewrite now either keeps every dead row the holder may still see (REPACK, VACUUM FULL) or, with REPACK (CONCURRENTLY), removes them under the holder, which then sees rows missing. End the holder first: bloat_cause_command() has the statement', f.cause_detail);
    RETURN NEXT;
    RETURN;
  ELSIF f.cause IN ('lock keeps vacuum off', 'lock blocks anti-wraparound vacuum') THEN
    command := NULL;
    loses   := format('nothing to run yet: %s. A rewrite needs a lock that conflicts with it, so it would wait, and every query on the table would queue behind it. Clear the lock first: bloat_cause_command() has the statement', f.cause_detail);
    RETURN NEXT;
    RETURN;
  END IF;

  IF c.relkind = 'p' THEN
    command := NULL;
    loses   := format('nothing to run on %I.%I itself: a partitioned table keeps no rows of its own. Ask for each partition that bloated: SELECT * FROM bloat_cause_reclaim(schema, partition)', c.nspname, c.relname);
    RETURN NEXT;
    RETURN;
  END IF;

  IF current_setting('server_version_num')::int < 190000 THEN
    command := format('VACUUM (FULL, VERBOSE) %I.%I;', c.nspname, c.relname);
    loses   := 'rewrites the table without its dead rows and gives the space back to the operating system, holding ACCESS EXCLUSIVE for the whole rewrite: every read and write of the table waits until it ends. '
               || rewrite_costs
               || '. From PostgreSQL 19, REPACK (CONCURRENTLY) does the same while reads and writes go on';
    RETURN NEXT;
    RETURN;
  END IF;

  -- PostgreSQL 19. REPACK in either form refuses a table with an index left invalid or not ready by
  -- a failed CREATE INDEX CONCURRENTLY (measured: "An invalid index cannot be processed correctly").
  SELECT string_agg(format('%I', i.relname), ', ' ORDER BY i.relname) INTO bad_indexes
    FROM pg_index x
    JOIN pg_class i ON i.oid = x.indexrelid
   WHERE x.indrelid = c.oid AND NOT (x.indisvalid AND x.indisready);

  IF bad_indexes IS NOT NULL THEN
    command := NULL;
    loses   := format('nothing to run yet: REPACK refuses a table with an invalid index (%s), left by a failed CREATE INDEX CONCURRENTLY. Drop it or REINDEX it, then ask again', bad_indexes);
    RETURN NEXT;
    RETURN;
  END IF;

  -- The first reason CONCURRENTLY would be refused, in the order the server checks them.
  blocker := CASE
    WHEN current_setting('wal_level') = 'minimal'
      THEN 'wal_level is minimal, and it needs replica or higher'
    WHEN coalesce(current_setting('max_repack_replication_slots', true), '1')::int = 0
      THEN 'max_repack_replication_slots is 0 on this server'
    WHEN c.amname IS DISTINCT FROM 'heap'
      THEN format('the table uses the %s access method, and it supports heap only', c.amname)
    WHEN coalesce((SELECT option_value::bool FROM pg_options_to_table(c.reloptions)
                    WHERE option_name = 'user_catalog_table'), false)
      THEN 'the table is a user catalog table'
    WHEN c.relpersistence <> 'p'
      THEN 'the table is not permanent (unlogged or temporary)'
    WHEN c.relkind = 'm'
      THEN 'it is a materialized view'
    WHEN c.relreplident = 'n'
      THEN 'its replica identity is NOTHING'
    WHEN c.relreplident = 'f'
      THEN 'its replica identity is FULL'
    -- The identity index: the primary key under REPLICA IDENTITY DEFAULT, if it is not deferrable;
    -- the index marked for REPLICA IDENTITY USING INDEX otherwise.
    WHEN c.relreplident = 'd' AND NOT EXISTS (SELECT 1 FROM pg_index x
                                              WHERE x.indrelid = c.oid AND x.indisprimary AND x.indimmediate)
      THEN CASE WHEN EXISTS (SELECT 1 FROM pg_index x WHERE x.indrelid = c.oid AND x.indisprimary)
                THEN 'its primary key is deferrable; ALTER TABLE ... REPLICA IDENTITY USING INDEX can name another unique index'
                ELSE 'it has no primary key or replica identity index' END
    WHEN c.relreplident = 'i' AND NOT EXISTS (SELECT 1 FROM pg_index x
                                              WHERE x.indrelid = c.oid AND x.indisreplident)
      THEN 'it has no replica identity index'
  END;

  IF blocker IS NULL THEN
    command := format('REPACK (CONCURRENTLY, VERBOSE) %I.%I;', c.nspname, c.relname);
    loses   := 'rewrites the table without its dead rows while reads and writes go on, and gives the space back. It is NOT MVCC-safe: after it commits, a transaction whose snapshot was taken before that, including one taken while it ran, sees the table as EMPTY. Run it when no long REPEATABLE READ or SERIALIZABLE transaction, pg_dump or long report may read this table. Other VACUUM, ANALYZE and DDL on the table wait while it copies, the table is locked ACCESS EXCLUSIVE briefly to swap the files, DDL on the table meanwhile makes it fail, and it takes one of max_repack_replication_slots. '
               || rewrite_costs
               || '. It cannot run inside a transaction block';
  ELSE
    command := format('REPACK (VERBOSE) %I.%I;', c.nspname, c.relname);
    loses   := format('CONCURRENTLY is not possible here: %s. Without it, REPACK rewrites the table and gives the space back holding ACCESS EXCLUSIVE for the whole rewrite: every read and write of the table waits until it ends. ', blocker)
               || rewrite_costs;
  END IF;
  RETURN NEXT;
END
$fn$;

COMMENT ON FUNCTION @extschema@.bloat_cause_reclaim(name, name, interval, bigint) IS
  'The statement that gives ONE table''s space back to the operating system, returned and never run, '
  'with what running it costs. On PostgreSQL 19, REPACK (CONCURRENTLY, VERBOSE) when the table allows '
  'it, carrying the documented old-snapshot caveat (a transaction with an older snapshot sees the table '
  'as empty); otherwise REPACK (VERBOSE) and the reason CONCURRENTLY is refused. Before 19, VACUUM '
  '(FULL, VERBOSE). No statement (command NULL, the reason in loses) while a horizon holder or a lock is '
  'the table''s primary cause, for a partitioned parent, and on 19 for a table with an invalid index. '
  'min_holder_age and min_standby_xid_gap are passed to bloat_cause_findings() to decide the cause.';

-- Closed like the other readers. It calls bloat_cause_findings(), so a role needs EXECUTE on both.
REVOKE EXECUTE ON FUNCTION @extschema@.bloat_cause_reclaim(name, name, interval, bigint) FROM PUBLIC;

-- The functions whose bodies 0.8.0 does not change: pinned in place.
ALTER FUNCTION @extschema@.bloat_cause_text(interval, bigint) SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION @extschema@.bloat_cause_holder(interval, bigint) SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION @extschema@.bloat_cause_command(interval, bigint) SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION @extschema@.bloat_cause_context(name, name) SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION @extschema@.bloat_cause_toast(name, name, bigint) SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION @extschema@.bloat_cause_sample(numeric, bigint, timestamptz) SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION @extschema@.bloat_cause_prune(interval) SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION @extschema@.bloat_cause_notify(text, numeric, bigint, interval) SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION @extschema@.bloat_cause_notify_resolved(text, numeric, bigint, interval) SET search_path = pg_catalog, pg_temp;
