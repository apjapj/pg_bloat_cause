-- pg_bloat_cause 0.7.1 -> 0.7.2
--
-- bloat_cause_command() could hand out a statement that does nothing. For a session idle in
-- transaction it printed pg_cancel_backend(pid): that returns true and changes nothing, because a
-- cancel reaches only a running query, so the session kept holding the horizon and VACUUM kept
-- leaving the dead rows. From 0.7.2 a session is cancelled only while its state is 'active' and is
-- ended with pg_terminate_backend() in every other state. The printed command can now end a session.
--
-- Holders and lock blockers are also limited to the current database, unless a standby's slot
-- carries the holder's xid. A session or prepared transaction in another database does not hold
-- this database's tables back on its own, but up to 0.7.1 it was listed, could be named as the
-- oldest holder, and would then have been the session the command ended. And ROLLBACK PREPARED
-- quotes the gid with %L, so a gid containing a quote can no longer break the statement.
--
-- Three functions are replaced in place, with the same signatures, so grants and dependent objects
-- stay as they are: bloat_cause_findings() (the lock read), bloat_cause_holder() and
-- bloat_cause_command(). Two stale comments are refreshed at the end. The bodies and comments
-- below are copied from pg_bloat_cause--0.7.2.sql; test/08_update.sql checks that an updated
-- database equals a fresh 0.7.2 install.

\echo Use "ALTER EXTENSION pg_bloat_cause UPDATE TO '0.7.2'" to load this file. \quit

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
AS $fn$
DECLARE
  newpage text := CASE WHEN current_setting('server_version_num')::int >= 160000
                       THEN 's.n_tup_newpage_upd' ELSE 'NULL::bigint' END;
  toast_join text := 'LEFT JOIN LATERAL (SELECT * FROM @extschema@.bloat_cause_toast(d.schemaname, d.relname, (d.n_dead_tup * d.heap_bytes / nullif(d.n_live_tup + d.n_dead_tup, 0))::bigint)) toast ON true';
BEGIN
  RETURN QUERY EXECUTE format($q$
  WITH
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
                      current_setting('autovacuum_vacuum_insert_scale_factor')::float8) * greatest(t.reltuples, 0) AS own_insert_trigger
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
         coalesce(d.details[2:], '{}'::text[])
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
  $q$, newpage, toast_join) USING min_holder_age, min_standby_xid_gap;
END
$fn$;

COMMENT ON FUNCTION @extschema@.bloat_cause_findings(interval, bigint) IS
  'One row per table with dead rows and a finding: the primary cause (most upstream, docs/ranking.md), secondary causes in "then", and causes present but not established in "unknowns". Dead rows and bytes are ESTIMATED from the statistics and every row says so. Session and prepared-transaction holders younger than min_holder_age are ignored; a standby counts only when its slot''s xmin trails the primary''s horizon by at least min_standby_xid_gap xids, a heuristic because the primary cannot see when the standby''s query began. Read-only.';

CREATE OR REPLACE FUNCTION @extschema@.bloat_cause_holder(min_holder_age interval DEFAULT interval '1 minute',
                                               min_standby_xid_gap bigint DEFAULT 1000)
RETURNS TABLE (
  kind             text,
  pid              int,
  gid              text,
  slot_name        name,
  application_name text,
  state            text,
  who              text,
  since            timestamptz,
  xid_age          integer
)
LANGUAGE plpgsql STABLE
AS $fn$
BEGIN
  -- The two parameters ride in as EXECUTE placeholders, bound by the USING clause below, which
  -- is the mechanism bloat_cause_findings() uses. format() is what makes that necessary rather
  -- than optional: it substitutes percent specifiers only, so a template written with positional
  -- parameters and then passed to format() arrives at the engine with them still literal text and
  -- fails with "there is no parameter". Copying this function's shape from findings() without
  -- copying its USING clause is how the first version of this shipped broken.
  --
  -- A note for whoever edits the comments above, because it cost an afternoon: do not name the
  -- dollar-quote tags inside a dollar-quoted body. Writing a tag pair in a comment here closes a
  -- quote that was never opened, the parser ends the function body early, and the error you get
  -- is "mismatched parentheses" pointing at the USING clause several dozen lines away.
  RETURN QUERY EXECUTE format($q$
  SELECT 'session' AS kind,
         a.pid AS pid,
         NULL::text AS gid,
         NULL::name AS slot_name,
         coalesce(nullif(a.application_name, ''), 'no application_name') AS application_name,
         a.state AS state,
         -- The same three arguments as before, in the same order, so `who` is unchanged.
         format('session %%s (%%s, %%s)', a.pid,
                coalesce(nullif(a.application_name, ''), 'no application_name'), a.state)
         -- A session in another database holds rows here only through a standby (see below), and
         -- the sentence says so, because the reader would otherwise look for it in this database.
         || CASE WHEN a.datname IS DISTINCT FROM current_database()
                 THEN format(' in database %%s, through a standby''s slot', a.datname) ELSE '' END AS who,
         a.xact_start AS since,
         age(coalesce(a.backend_xid, a.backend_xmin)) AS xid_age
    FROM pg_stat_activity a
   WHERE a.pid <> pg_backend_pid()
     AND a.backend_type = 'client backend'
     -- This database, or another database through a standby, from 0.7.2. VACUUM of a table here
     -- ignores the xid and snapshot of a session connected to another database: the server keeps
     -- one horizon per database for ordinary tables, and only shared catalogs (never reported
     -- here, which reads pg_stat_user_tables) and replication are held cluster-wide. Measured on
     -- 14 and 19: a session idle in transaction in another database left the table here fully
     -- vacuumable, yet up to 0.7.1 it was listed, and as the oldest holder it could be named as the
     -- cause and handed to bloat_cause_command(), which would end a session that held nothing.
     --
     -- The exception is a hot standby with hot_standby_feedback. The standby sees every running
     -- xid of the primary, whatever its database, and reports the oldest as its xmin; the primary
     -- keeps that on the standby's physical slot, and the slot holds every database. So a session
     -- in another database that has an xid, and is the oldest, holds the rows here through the
     -- slot: measured in the CI pair on 14, where VACUUM here kept every row until it ended. Ending
     -- it is then the fix, not anything on the standby. The test is that a physical slot's xmin IS
     -- that session's xid. A snapshot alone (backend_xmin, no xid) is invisible to a standby, so
     -- it never holds another database this way.
     AND (a.datname = current_database()
          OR (a.backend_xid IS NOT NULL
              AND EXISTS (SELECT 1 FROM pg_replication_slots sl
                           WHERE sl.slot_type = 'physical' AND sl.xmin = a.backend_xid)))
     AND (a.backend_xid IS NOT NULL OR a.backend_xmin IS NOT NULL)
     AND a.xact_start < statement_timestamp() - $1
  UNION ALL
  SELECT 'prepared' AS kind,
         NULL::int AS pid,
         p.gid AS gid,
         NULL::name AS slot_name,
         NULL::text AS application_name,
         NULL::text AS state,
         format('prepared transaction %%L', p.gid)
         || CASE WHEN p.database IS DISTINCT FROM current_database()
                 THEN format(' in database %%s, through a standby''s slot', p.database) ELSE '' END AS who,
         p.prepared AS since,
         age(p.transaction) AS xid_age
    FROM pg_prepared_xacts p
   WHERE p.prepared < statement_timestamp() - $1
     -- This database, or another database through a standby, from 0.7.2, for the reasons given
     -- for sessions above. A prepared transaction always has an xid, so the slot test is the same.
     -- ROLLBACK PREPARED for one in another database must be run there ("prepared transaction
     -- belongs to another database"), and bloat_cause_command() says so in loses.
     AND (p.database = current_database()
          OR EXISTS (SELECT 1 FROM pg_replication_slots sl
                      WHERE sl.slot_type = 'physical' AND sl.xmin = p.transaction))
  UNION ALL
  -- A standby's feedback through its physical slot. The primary cannot see when the standby's
  -- query began, so "since" is NULL; s3 measured that the walsender's backend_xmin is NULL here
  -- and the slot's xmin is where the horizon is.
  SELECT 'standby' AS kind,
         NULL::int AS pid,
         NULL::text AS gid,
         sl.slot_name AS slot_name,
         coalesce(r.application_name, 'unknown') AS application_name,
         NULL::text AS state,
         format('standby %%s through slot %%s', coalesce(r.application_name, 'unknown'), sl.slot_name) AS who,
         NULL::timestamptz AS since,
         age(sl.xmin) AS xid_age
    FROM pg_replication_slots sl
    LEFT JOIN pg_stat_replication r ON r.pid = sl.active_pid
   WHERE sl.slot_type = 'physical' AND sl.xmin IS NOT NULL
     -- Only when the standby holds back further than anything on the primary itself, by at least
     -- min_standby_xid_gap xids. An idle standby's slot always has an xmin, and between its feedback
     -- messages (wal_receiver_status_interval, 10 s by default) that xmin LAGS the primary's own
     -- horizon by however many xids were assigned meanwhile. The primary cannot tell that lag from a
     -- query holding the standby's xmin still: it never sees when the standby's query began, and this
     -- extension keeps no history to see the xmin not moving. So the gap is a heuristic, in xids, and
     -- it is a parameter. Found by the scenario suite, where an idle standby's lag made every table in
     -- one s8 run report a standby as present.
     --
     -- The default of 1000 is a documented guess, not a tuned value, and it is too LOW for a busy
     -- primary: at a few hundred xids a second, one feedback interval (10 s) is several thousand xids
     -- of ordinary lag, so an idle standby on such a cluster can still trip it. Expect to raise it on
     -- busy primaries, to roughly the xids assigned in two or three feedback intervals. The scenario
     -- clusters are quiet, which is why 1000 held there.
     --
     -- The ::text::xid round trip is load-bearing: pg_snapshot_xmin() returns xid8 and age() takes
     -- xid, and there is no direct cast between the two. Through text keeps the low 32 bits, which is
     -- what age() needs.
     AND age(sl.xmin) - age(pg_snapshot_xmin(pg_current_snapshot())::text::xid) >= $2
  $q$) USING min_holder_age, min_standby_xid_gap;
END
$fn$;

COMMENT ON FUNCTION @extschema@.bloat_cause_holder(interval, bigint) IS
  'Every horizon holder for this database, structured: a client session or a prepared transaction, or a standby holding back through its physical slot, which holds every database. From 0.7.2 a session or prepared transaction in another database is listed only when a physical slot''s xmin is its xid, because only then, through a standby with hot_standby_feedback, does it hold this database''s tables back. One row per holder, oldest first when ordered by xid_age. bloat_cause_findings() reads this rather than keeping its own copy, and bloat_cause_command() needs it because a statement to run needs a pid or a gid rather than an English sentence. A logical replication slot is deliberately absent: it holds catalog_xmin, which protects catalog rows and is reported separately, never as a user-table holder. s2 asserts that.';

CREATE OR REPLACE FUNCTION @extschema@.bloat_cause_command(min_holder_age interval DEFAULT interval '1 minute',
                                                 min_standby_xid_gap bigint DEFAULT 1000)
RETURNS TABLE (
  schemaname name,
  relname    name,
  cause      text,
  command    text,
  -- What running it costs, in the same row, because the statement alone reads as harmless.
  loses      text
)
LANGUAGE sql STABLE
AS $$
  WITH f AS (
    SELECT * FROM @extschema@.bloat_cause_findings($1, $2)
  ),
  -- The oldest holder, the same one findings() joined ON true, so a table's command always names
  -- the holder its sentence names. Read once here rather than per table because the primary has
  -- exactly one oldest horizon.
  h AS (
    SELECT kind, pid, gid, slot_name, state, who, since
      FROM @extschema@.bloat_cause_holder($1, $2)
     ORDER BY xid_age DESC NULLS LAST
     LIMIT 1
  ),
  -- The blocker of a table that autovacuum cannot get past. findings() names it in the sentence;
  -- the statement needs the pid, so it is read here. A lock has no age, so unlike the horizon
  -- holder this is simply whichever session holds the blocking mode. Same database only, as in
  -- findings(), so the pid is the one its sentence names. Its state picks the statement.
  blk0 AS (
    SELECT l.relation, min(a.pid) AS pid
      FROM pg_locks l
      JOIN pg_stat_activity a ON a.pid = l.pid
     WHERE l.locktype = 'relation' AND l.granted AND a.pid <> pg_backend_pid()
       AND l.database = (SELECT oid FROM pg_database WHERE datname = current_database())
       AND a.backend_type = 'client backend'
       AND l.mode IN ('ShareUpdateExclusiveLock', 'ShareLock', 'ShareRowExclusiveLock',
                      'ExclusiveLock', 'AccessExclusiveLock')
     GROUP BY l.relation
  ),
  blk AS (
    SELECT b0.relation, b0.pid, a.state
      FROM blk0 b0
      LEFT JOIN pg_stat_activity a ON a.pid = b0.pid
  )
  SELECT f.schemaname, f.relname, f.cause,
         CASE f.cause
           -- The holder. A session running a query is cancelled; a session in any other state is
           -- terminated, because a cancel reaches only a running query (see the comment above the
           -- function). The prepared transaction has no backend at all, so it takes ROLLBACK
           -- PREPARED, which is the statement that ends it.
           WHEN 'horizon holder' THEN
             CASE h.kind
               WHEN 'session'  THEN
                 CASE WHEN h.state = 'active' THEN format('SELECT pg_cancel_backend(%s);', h.pid)
                      ELSE format('SELECT pg_terminate_backend(%s);', h.pid) END
               -- %L, not '%s' with quotes around it: up to 0.7.1 a gid containing a quote made a
               -- statement that did not parse, or ran a second statement spliced in after the
               -- quote. A gid is free text chosen by whoever prepared the transaction.
               WHEN 'prepared' THEN format('ROLLBACK PREPARED %L;', h.gid)
             END
           WHEN 'lock keeps vacuum off' THEN
             CASE WHEN b.state = 'active' THEN format('SELECT pg_cancel_backend(%s);', b.pid)
                  ELSE format('SELECT pg_terminate_backend(%s);', b.pid) END
           WHEN 'lock blocks anti-wraparound vacuum' THEN
             CASE WHEN b.state = 'active' THEN format('SELECT pg_cancel_backend(%s);', b.pid)
                  ELSE format('SELECT pg_terminate_backend(%s);', b.pid) END
           -- autovacuum disabled, thresholds not reached and behind all end with autovacuum not
           -- running, and none of them is cleared by a statement a reader should paste blind.
           -- ALTER TABLE ... RESET (autovacuum_enabled) looks like the fix and will not help if the
           -- threshold is simply never reached, which is why ranking.md rule 3 withholds it. What
           -- the reader gets instead is the statement that shows whether autovacuum is even trying.
           WHEN 'autovacuum disabled' THEN
             format($cmd$SELECT c.relname,
       current_setting('autovacuum') AS cluster_autovacuum,
       coalesce((SELECT option_value FROM pg_options_to_table(c.reloptions)
                 WHERE option_name = 'autovacuum_enabled'), '(unset, so on)') AS table_autovacuum_enabled
  FROM pg_class c WHERE c.oid = %L;$cmd$, f.relid)
           WHEN 'autovacuum thresholds not reached' THEN
             format('SELECT relname, reloptions FROM pg_class WHERE oid = %L;', f.relid)
           WHEN 'autovacuum behind' THEN
             format('VACUUM (VERBOSE) %I.%I;', f.schemaname, f.relname)
           -- Non-HOT updates are a property of the update pattern, not a setting, and no statement
           -- fixes it. The reader is shown the numbers so they can see the ratio themselves.
           WHEN 'updates not HOT' THEN
             format('SELECT relname, n_tup_upd, n_tup_hot_upd FROM pg_stat_user_tables WHERE relid = %L;', f.relid)
         END,
         CASE f.cause
           WHEN 'horizon holder' THEN
             CASE h.kind
               WHEN 'session'  THEN
                 CASE WHEN h.state = 'active' THEN
                   format('cancels the query running in session %s, which rolls back its transaction; the session stays connected. If the query ran inside a savepoint, or the session is no longer running it when you paste this, the transaction stays open and still holds the rows: run bloat_cause_command() again, and it then ends the session', h.pid)
                 ELSE
                   format('ends session %s (%s): its open transaction is rolled back and its client loses the connection. A cancel would return true and change nothing, because the session is not running a query', h.pid, coalesce(h.state, 'state not visible'))
                 END
               WHEN 'prepared' THEN
                 format('rolls back prepared transaction %s and releases everything it holds', h.gid)
                 || coalesce((SELECT format('. It was prepared in database %s, and ROLLBACK PREPARED works only there: connect to %s first', x.database, x.database)
                                FROM pg_prepared_xacts x
                               WHERE x.gid = h.gid AND x.database IS DISTINCT FROM current_database()), '')
               ELSE 'nothing to run: the query holding this is on the standby, and the fix is there'
             END
           WHEN 'lock keeps vacuum off' THEN
             CASE WHEN b.state = 'active' THEN
               format('cancels the query running in session %s, which holds the lock autovacuum needs; its transaction is rolled back and the lock released, unless the query ran inside a savepoint: then run bloat_cause_command() again', b.pid)
             ELSE
               format('ends session %s (%s), which holds the lock autovacuum needs: its open transaction is rolled back and its client loses the connection. A cancel would change nothing, because the session is not running a query', b.pid, coalesce(b.state, 'state not visible'))
             END
           WHEN 'lock blocks anti-wraparound vacuum' THEN
             CASE WHEN b.state = 'active' THEN
               format('cancels the query running in session %s, which is holding an anti-wraparound vacuum off; its transaction is rolled back, unless the query ran inside a savepoint: then run bloat_cause_command() again', b.pid)
             ELSE
               format('ends session %s (%s), which is holding an anti-wraparound vacuum off: its open transaction is rolled back and its client loses the connection. A cancel would change nothing, because the session is not running a query', b.pid, coalesce(b.state, 'state not visible'))
             END
           WHEN 'autovacuum disabled' THEN
             'reads the setting back; it changes nothing, and no statement is offered because turning autovacuum on is a decision about this table, not a paste'
           WHEN 'autovacuum thresholds not reached' THEN
             'reads the table options back; it changes nothing, because the threshold is a property of the update rate and lowering it is a tuning decision'
           WHEN 'autovacuum behind' THEN
             'this one does act: it vacuums the table now. It is safe, but it is work on a live table and it is offered because autovacuum simply has not got to it yet'
           WHEN 'updates not HOT' THEN
             'reads the update counters back; it changes nothing, because non-HOT updates come from the update pattern and only fewer updates or a fillfactor changes that'
         END
    FROM f
    LEFT JOIN h  ON true
    LEFT JOIN blk b ON b.relation = f.relid
   -- No row for a holder this side cannot act on, and never one for the reader's own session.
   WHERE f.cause IS DISTINCT FROM 'horizon holder'
      OR (h.kind IS DISTINCT FROM 'standby' AND h.pid IS DISTINCT FROM pg_backend_pid())
  ORDER BY f.dead_bytes DESC NULLS LAST, f.schemaname, f.relname
$$;

COMMENT ON FUNCTION @extschema@.bloat_cause_command(interval, bigint) IS
  'One statement per table, for the primary cause only, returned and never run: see docs/ranking.md rule 3 for why the secondary causes get no statement. Each row carries what running it loses. Destructive cases name a pid or a gid, never parsed out of a sentence: a session running a query is cancelled with pg_cancel_backend(), a session in any other state (idle in transaction above all) is ended with pg_terminate_backend() because a cancel cannot reach it, a prepared transaction is rolled back with ROLLBACK PREPARED, and a standby holder produces NO row because the query is on the other host and no statement on this side would help. Your own session is never returned. Read-only: intended for psql, SELECT * FROM bloat_cause_command();, or paste one row yourself. The autovacuum causes mostly return a read-back rather than an action, deliberately: turning autovacuum on or lowering a threshold is a tuning decision, and ranking.md rule 3 withholds it. Only ''autovacuum behind'' acts, with VACUUM (VERBOSE).';

-- Two comments the 0.6.0 -> 0.7.0 update never refreshed: a database that came up through 0.6.0
-- still carried the old text, without the note that min_dead_pct is a percentage. Found by
-- test/08, which compares comments from 0.7.2. Same text as a fresh install.
COMMENT ON FUNCTION @extschema@.bloat_cause_sample(numeric, bigint, timestamptz) IS
  'min_dead_pct is a percentage in 0..100, so 10 means ten percent. Append one sample of every table worth a row to bloat_cause_history: at or above both floors, or '
  'already in the series. Reads bloat_cause_findings() and never measures, so pgstattuple is never '
  'needed. Every figure it records is dead_rows_source = ''estimated''; a sample taken across a '
  'pg_stat_reset() or crash recovery writes a marker row with stats_reset = true and NULL figures, '
  'which re-baselines the series, and is reported in not_established. Runs with the caller''s rights '
  'and returns, per cause, how many it sampled, how many were below the floor, and how many were not '
  'established. holder_query is stored only when the session sets bloat_cause.holder_query on; it is '
  'the holder''s first statement, redacted and truncated and marked, and NULL otherwise. Schedule '
  'it; sampled_at is for fixtures.';
COMMENT ON FUNCTION @extschema@.bloat_cause_notify(text, numeric, bigint, interval) IS
  'min_dead_pct is a percentage in 0..100, so 10 means ten percent. Raise a NOTIFY on channel when a table is at least min_dead_pct dead AND at least min_dead_bytes '
  'of dead space, again on each ten-times rung above min_dead_bytes, and once per subject. The rung '
  'is compared against the highest already notified, never against the previous sample, so a table '
  'that sits still notifies once. The payload is the shared pg_incident_watch contract, carrying '
  'level and previous_level. Returns how many it raised, so zero is the normal result. Schedule it '
  'beside bloat_cause_sample().';
