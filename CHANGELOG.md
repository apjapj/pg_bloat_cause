# pg_bloat_cause changelog

## 0.8.0 (2026-12-29)

Two PostgreSQL 19 features, on every version a line saying when a table's statistics are stale, and
every function pinned to `search_path = pg_catalog, pg_temp`.

**`bloat_cause_reclaim(schema, table)`: the statement that gives a table's space back.** `VACUUM`
removes dead rows but keeps the pages. Once the cause is gone, this returns the rewrite that hands the
space back, with what it costs in a `loses` column, returned and never run:

- PostgreSQL 19: `REPACK (CONCURRENTLY, VERBOSE)` where the table allows it. Reads and writes go on.
  It is not MVCC-safe, and `loses` says so first: after it commits, a transaction whose snapshot is
  older sees the table as **empty**. Measured on 19.0: 0 rows of 25,000 for a `REPEATABLE READ`
  snapshot taken before the repack.
- PostgreSQL 19, where `CONCURRENTLY` is refused: `REPACK (VERBOSE)`, and `loses` names why (no
  primary key or replica identity index, deferrable primary key, replica identity FULL or NOTHING,
  unlogged, materialized view, user catalog table, non-heap access method, `wal_level = minimal`,
  `max_repack_replication_slots = 0`). Each reason is the server's own check, and each was measured.
- PostgreSQL 14 to 18: `VACUUM (FULL, VERBOSE)`.
- No statement while a horizon holder or a lock is the table's primary cause, for a partitioned
  parent, or on 19 for a table with an invalid index (`REPACK` refuses it; `VACUUM FULL` does not).
  With a holder in place, `REPACK` kept all 50,000 dead rows in the lab and `REPACK (CONCURRENTLY)`
  removed them from under the holder, so neither is the next step.

**On PostgreSQL 19 a finding says what autovacuum is doing about the table.** One more line in
`then`, from `pg_stat_progress_vacuum` (its new `mode` and `started_by` columns) and the new
`pg_stat_autovacuum_scores`: autovacuum vacuuming it now (for wraparound, aggressively or in
failsafe mode when it is), a manual `VACUUM` running on it, or queued, with its place among the
tables due in this database. `cause` and `cause_detail` are not changed by it, so history and the
NOTIFY payload stay as they were. Measured on 19.0: the progress view named an aggressive
autovacuum and a manual `VACUUM (FREEZE)`, and the scores view showed a table queued behind a busy
worker. A role without `pg_read_all_stats` cannot see which table another user's vacuum is on, and
the queued line says so.

**A finding says when the table's statistics are stale.** One more line in `then`, on every
supported version: "its statistics are stale" when the rows changed since the last `ANALYZE` are past
the table's analyze threshold (per-table reloptions honoured), with how long ago it ran, or "its
statistics have never been gathered" for a table never vacuumed or analyzed. Each names the `ANALYZE`
to run. It is a fact, not a cause: `VACUUM` updates the row count too, so old statistics do not keep
dead rows from being removed, but the autovacuum thresholds the sentence quotes are computed from that
row count. `cause` and `cause_detail` are unchanged. This line changes the committed scenario evidence
on every major, because several scenarios update tables with autovacuum off and never analyze them.

**Every function pins `search_path = pg_catalog, pg_temp`.** Up to 0.7.2 the functions ran with the
caller's `search_path`. A caller whose path put a schema other roles can create objects in ahead of
`pg_catalog` let those roles choose what `current_setting()`, `pg_notify()`, `=` or
`pg_stat_activity` meant inside the extension, run with the caller's privileges. Now each function
sets the path itself, and the extension's own objects are reached through its schema, as they already
were. No function has a SQL-standard body (`BEGIN ATOMIC` or `RETURN`): such a body binds its
operators, functions and casts when it is created, in the path of whoever runs `CREATE EXTENSION` or
the update, so a role able to create objects in the extension's schema beforehand could plant `/` or
`||` there and have every later call run it. `bloat_cause_measure()` calls `pgstattuple` through the schema that extension is installed in. The update script pins the
functions whose bodies do not otherwise change with `ALTER FUNCTION ... SET`. Measured on 19.0 and 14
with `scripts/bench-overhead.sh` (50 tables, median of 30 calls, before and after alternated twice in
one server): no difference in `bloat_cause_text()` or `bloat_cause_findings()` larger than the
difference between two rounds of the same build. The pin costs no inlining: the only scalar SQL
function, `bloat_cause_age()`, was never inlined (it is declared `IMMUTABLE` and its body is `STABLE`).

Also in 0.8.0:

- `test/10_reclaim_and_vacuum_state.sql` runs the printed rewrite and checks the table shrinks and
  keeps its live rows, and holds a slowed `VACUUM` open while it reads the findings. On 14 to 18 it
  checks that the same running `VACUUM` leaves the sentence unchanged.
- `test/11_stale_statistics.sql` covers a never-analyzed table, a stale one, a fresh one and a
  per-table analyze threshold.
- `test/08_update.sql` now proves the 0.7.2 to 0.8.0 path and the 0.6.0 path through it, and its
  fingerprint includes each function's SET clauses and SQL-standard body, if any.
- `test/13_install_plants.sql` plants `/`, `||`, `<`, `%` and `=` look-alikes in the extension's
  schema before a fresh install and before the 0.7.2 to 0.8.0 update, then checks in `pg_depend` that
  no extension function is bound to an operator or function outside `pg_catalog`, and that calling
  them runs none of the plants.
- `test/12_search_path.sql` plants look-alike functions, operators, catalog and statistics views,
  `pgstattuple` and the extension's own names in a schema first on the path, calls every function and
  the view, and requires that all of them run and none of the look-alikes does. It also checks the
  catalog: every function pinned. `defects/search-path-unpinned` drops the
  pin from `bloat_cause_findings()` alone and is caught.
- `scenarios/s7_autovacuum_vs_lock.sh` creates its table with autovacuum off, runs `VACUUM (ANALYZE)`
  and only then switches autovacuum back on, before its holder takes the lock. An insert-triggered
  autovacuum could reach the table in that window on a busy host, and now and then set
  `last_autovacuum` in the baseline query and moved the stale-statistics age. `last_vacuum` is now
  always set in that evidence.
- INSTALL.md says why `bloat_cause_age()`, `bloat_cause_holder()`, `bloat_cause_command()` and
  `bloat_cause_toast()` stay executable by PUBLIC, and how to close them.
- `test/03_detect.sql` reads the NOTIFY payloads from a second session that LISTENs (dblink) instead of
  a `pg_notify` planted first on the path, which the pin now stops.

## 0.7.2 (2026-12-27)

**The statement `bloat_cause_command()` prints can now end a session.** For a holder or lock blocker
that is not running a query, it prints `pg_terminate_backend(pid)`, which closes that session's
connection and rolls back its open transaction. Read the `loses` column before you run it.

The fix: up to 0.7.1 every session holder got `pg_cancel_backend(pid)`. A cancel reaches only a
running query, so for a session idle in transaction it returned `true` and did nothing. The session
kept its transaction open, the horizon stayed held, and `VACUUM` still left every dead row. This was
measured on PostgreSQL 14.25 and 19.0 against the released 0.7.1. The statement now depends on the
session's state:

- `active` (running a query): `pg_cancel_backend()`, as before. The query stops and its transaction
  is rolled back, and the session stays connected. If the query ran inside a savepoint, only the
  savepoint is rolled back and the transaction still holds the rows. `loses` says to run the
  function again in that case, and the second run names `pg_terminate_backend()`.
- Any other state (idle in transaction, idle in transaction (aborted), `disabled`):
  `pg_terminate_backend()`.

The `lock keeps vacuum off` and `lock blocks anti-wraparound vacuum` rows follow the same rule, and
their `loses` text no longer claims that a cancelled query "still finishes".

Also in 0.7.2:

- Holders and lock blockers are limited to the current database, with one exception. The server
  keeps a separate horizon per database for ordinary tables, so a session or prepared transaction
  in another database does not hold this database's tables back on its own. Up to 0.7.1 one could
  still be named as the oldest holder, and its pid or gid was what the command printed. The
  exception is a hot standby with `hot_standby_feedback`: it reports the oldest running xid of any
  database, its physical slot keeps that, and the slot holds every database. So a session in
  another database whose xid is on a physical slot is still listed, and its sentence says "in
  database X, through a standby's slot". For a prepared transaction there, `loses` says to run
  `ROLLBACK PREPARED` in that database.
- `ROLLBACK PREPARED` quotes the gid with `%L`. Up to 0.7.1 a gid containing a quote produced a
  statement that did not parse, or one with a second statement spliced in after the quote.
- `test/09_command_frees_horizon.sql` runs each printed statement and then checks that `VACUUM`
  removes the rows. It covers idle in transaction, a running query, a running query inside a
  savepoint, a holder in another database, and an idle lock holder. Scenario s12 now judges the
  statement by its effect too.
- Two new recorded defects (`defects/`) put each bug back and require test 09 to fail.
- Test 47 in `test/01_bloat_cause.sql` ("balanced single quotes") was missing brackets, so `%` bound
  before `-` and the assertion failed whenever a command row was returned. It is fixed.
- A database updated through 0.6.0 kept stale comments on `bloat_cause_sample()` and
  `bloat_cause_notify()`. The update script refreshes them, and `test/08_update.sql` now compares
  comments as well as bodies.
- PGXN lists only user documentation. The six design notes in `docs/` stay in the archive but are
  no longer on the list.
- The release kit is re-vendored to the current family version, which has the stricter public-tree
  scan.

## 0.7.1 (2026-12-26)

The first release on PGXN. No SQL changes from 0.7.0: the update script `0.7.0--0.7.1` only moves
the version, and a new test proves that an updated database has exactly the objects of a fresh
install.

What changed around the SQL since 0.7.0:

- The tests wait for the exact statistics state they assert instead of sleeping, which removes the
  PostgreSQL 14 flakes, and a new test covers partitioned tables (findings name the leaves).
- `scripts/check-uninstall.sh` checks that `DROP EXTENSION` leaves nothing behind.
- PostgreSQL 19.0 replaces the 19 release candidate in the CI matrix.
- The PGXN archive lists only user documentation: tests, scenario evidence, CI files and internal
  records are hidden or left out, and the metadata carries tags and a stated release status.
- `scripts/release.sh` and `docs/release.md` add the family's release route.
- Internal names are gone from scripts and comments: the vendored harness files, the scenario
  image default (now `bc-ci:<version>`, which `ci/job.sh` builds), and the uninstall check, which
  takes the snapshot kit's extension name from `SNAPSHOT_KIT_EXT`. `scripts/check-internal-refs.sh`
  rejects them, so they cannot return.

## 0.7.0 (2026-10-21)

The TOAST line is now real, and it is estimated from the TOAST table's own statistics rather than
read with `pgstattuple`. The experiment in `scripts/toast-estimate.sh` measured the estimate 7 to 9
percent above `pgstattuple_approx()` in dead bytes and exact in dead percentage on PostgreSQL 14.24
and 18.6, so the line says "estimated"; `pgstattuple` remains the opt-in exact read.

The line appears in `then[]` on the parent only when the estimate is at least 10 percent dead and at
least 100 MB, the same pair the heap notify rule uses. It never becomes a row of its own and never the
primary cause. A TOAST relation's own `toast.autovacuum_enabled` setting is named separately, because
the parent's setting does not cover it. When the TOAST statistics are absent, the line moves to
`unknowns` and says "not established".

This release also corrects `min_dead_pct`'s default from **0.1 to 10**. The parameter is a percentage
in 0..100, so the old default meant one tenth of one percent and contradicted the documented 10
percent; the tests always passed 0.1 explicitly, so nothing caught it.

**Behaviour change:** the default threshold is now **10 percent**; it was **0.1 percent**. A caller
that omits `min_dead_pct` will receive fewer alerts from `bloat_cause_notify()` and sample fewer
tables from `bloat_cause_sample()` after the upgrade. Pass the old value explicitly if that was the
intent.

Additive apart from the default correction: a new helper and its comment, and the findings body. No
return type or grant changes. Update path from 0.6.0.

Versions are listed newest first. Released tags are never edited: a change that needs
a new entry gets a new version.

## 0.6.0 (2026-10-21)

`bloat_cause_context(schema, table)` reports the autovacuum context for one table: live and dead
row estimates, insert/update/HOT counts, the last manual and automatic vacuum and analyze times and
counts, heap size, whether autovacuum is enabled, and the resolved vacuum, insert and analyze
thresholds and scale factors. It answers the question after the finding: has autovacuum even tried?

Additive: one `CREATE FUNCTION` and its `COMMENT`, with an update path from 0.5.0. It reads
`pg_stat_user_tables` and `pg_class` only; `pgstattuple` is not needed. `n_tup_newpage_upd` is NULL
on PostgreSQL 14 and 15, where the statistic does not exist. No existing row type, signature or grant
changes.

## 0.5.0 (2026-10-20)

The `holder_query` opt-in, from [docs/holder-query.md](docs/holder-query.md). A new release script,
`pg_bloat_cause--0.5.0.sql`, and an update path from 0.4.1.

- `bloat_cause_history.holder_query` stops being permanently NULL. When a session sets the boolean
  `bloat_cause.holder_query` on, an ordinary sample stores the horizon holder's **first statement**,
  redacted and marked, instead of NULL. Off is the default and an off sample stores NULL on every
  row, exactly as 0.4.x did.
- The redaction is **best-effort**: it strips the literal after `PASSWORD` in `CREATE ROLE`,
  `CREATE USER`, `ALTER ROLE` and `ALTER USER` (so `ENCRYPTED PASSWORD` too), and `password=` in the
  connection strings of `CREATE SUBSCRIPTION ... CONNECTION` and `dblink_connect`. It does not touch
  an ordinary `UPDATE ... password =`. The opt-in is the real control: the column can still contain
  secrets, and the documented cleanup is `UPDATE bloat_cause_history SET holder_query = NULL`.
- The stored text is marked `[truncated]` when it reaches the server's `track_activity_query_size`
  limit (read at sample time) or the sampler's own 1024 bytes, because `pg_stat_activity` cannot say
  whether it cut the text.
- Nothing else changes: the update replaces `bloat_cause_sample()` only. The history table and the
  `holder_query` column already exist, so no rewrite, and rows sampled before the opt-in stay NULL.
  `bloat_cause_findings()`, `bloat_cause_text()`, `bloat_cause_holder()`, `bloat_cause_command()` and
  `bloat_cause_measure()` keep their shapes.

## 0.4.1 (2026-10-19)

A patch release with no SQL change, fixing the update path from 0.3 and earlier.

The 0.3 to 0.3.1 script used `CREATE FUNCTION` for `bloat_cause_measure`, although its own comment
says "CREATE OR REPLACE, not DROP" and the signature is unchanged. A database at 0.3, or at 0.1 or
0.2 which reach 0.3.1 through it, therefore failed with "function bloat_cause_measure already
exists with same argument types" and could not update. The script is corrected to `CREATE OR
REPLACE`; the `v0.3.1` tag is unchanged, and this release ships the corrected script.

Nothing else changes: 0.4.1's SQL is 0.4.0's, and the 0.4.0 to 0.4.1 update is a version bump.

## 0.4.0 (2026-10-18)

Step 6: the sampler, the history, the pruner and the two senders of the shared `pg_incident_watch`
alert contract, settled in [docs/detect.md](docs/detect.md) before the SQL.

- `bloat_cause_history` is the sampled series: one row per table per sample with the estimated dead
  figures, the source label, the `stats_reset` marker, and the horizon holder's context. It is
  registered with `pg_extension_config_dump`, because the series is the user's data and is what makes
  a trend readable after the fact.
- `bloat_cause_sample(pct, bytes, at)` appends one sample of every table worth a row: at or above
  both floors, or already in the series so a series that starts does not silently stop. It reads
  `bloat_cause_findings()` and never measures, so `pgstattuple` stays optional and is never touched.
  Every figure it records is `dead_rows_source = 'estimated'`; a sample taken across a
  `pg_stat_reset()` or crash recovery writes a marker row with `stats_reset = true` and NULL figures,
  which re-baselines the series, and is counted in `not_established`, so a reset cannot read as a
  table that cleared, `'unknown'` is not a value the column takes, and the table is not left
  unsampled until the pre-reset row is pruned. A role granted the sampler samples only the tables it
  can read, because PostgreSQL's statistics views are not filtered by privilege the way
  `pg_stat_activity` is.
- `bloat_cause_prune(older_than)` drops samples older than an age, default 35 days.
- `bloat_cause_notify(channel, pct, bytes, age)` raises one `NOTIFY` per onset and per escalation on
  the `bloat_cause` channel. A table is notable when it is BOTH at least `min_dead_pct` dead AND at
  least `min_dead_bytes` of dead space; the first rung IS `min_dead_bytes` (100 MB by default) and
  each rung above is ten times the one below with **no fixed top**. The rung is compared against the
  highest already notified, never against the previous sample, so a table that sits still notifies
  once. `bloat_cause_alert` is that high-water state, one row per subject per channel. A statistics
  reset does not suppress an alert: a table over the threshold after a reset still alerts, and a
  higher rung after a reset still escalates.
- `bloat_cause_notify_resolved(...)` raises one `cleared` `NOTIFY` when a watched table is below the
  alert threshold and clears its state. A table that has left `bloat_cause_findings()` is not
  watched and is not cleared, and a subject whose most recent sample is a `stats_reset` marker or is
  older than the current statistics reset time is unknown and is not cleared either.
- The payloads carry the five required keys of the shared contract (`tool`, `subject`, `sampled_at`,
  `event`, `channel`) plus `level` and `previous_level`, with the same shape `pg_lock_tree` 1.2.0
  ships. `subject` is the schema-qualified relation name, `format('%I.%I', schemaname, relname)`.
  `level` is the notification count read after the increment (1 at onset, the prior count plus one at
  each escalation); `previous_level` is that minus one, null at onset; `cleared` carries the last
  level with `previous_level` absent.
- `holder_query` is always NULL in 0.4.0. Storing query text needs an explicit opt-in, this release
  ships none, and these extensions have no configuration of their own, so no GUC was invented.
- Nothing existing changes: `bloat_cause_findings()`, `bloat_cause_text()`, `bloat_cause_holder()`,
  `bloat_cause_command()` and `bloat_cause_measure()` keep their shapes and their output.
- New tests: `test/02_history.sql` for the sampler, the history and the pruner; `test/03_detect.sql`
  for the ladder, the payload shape and the cleared payload.

## 0.3.1 (2026-10-15)

**0.3.0's `bloat_cause_measure()` never worked.** It built the heap read with `format('%L', oid)`,
which quotes the oid, so `pgstattuple` received the string `'19223'` and looked up a relation
named `19223`:

    ERROR: relation "19223" does not exist

The cast is now `%s::regclass`, which is the oid itself and means no name lookup happens at all.
That is also the safer form, because resolving a name is the step that checks the caller's
privileges, and that class of defect has been found twice already in this family.

- A scenario now asserts the **figure**, not only the label: `dead_rows > 0` and both modes
  agreeing within 5 percent on an idle table, and landing within a factor of two of the estimate
  the findings report for the same table. The 0.3.0 pgTAP assertions asserted
  `dead_rows_source = 'measured'`, which the broken function satisfied.

## 0.3 (2026-10-15)

The explicit measurement, for one table, when a caller asks for it.

- `bloat_cause_measure(schema, table, mode)` reads the heap through `pgstattuple` and returns
  measured dead rows, live rows, bytes and percentage with `dead_rows_source = 'measured'`, so
  the row can be put beside the estimate for the same table.
- `mode` is `approx` (default, `pgstattuple_approx()`, reading only the pages the visibility map
  does not cover) or `exact` (`pgstattuple()`, the whole table). The choice is the caller's,
  because `pgstattuple()` reads everything and that must never happen implicitly.
- The function is always present and raises when `pgstattuple` is not installed, naming the
  extension and the statement that installs it, rather than being absent and leaving the caller
  with "function does not exist" and no next step.
- Nothing existing changes: the view, the sentences, the holders and the command all stay on the
  estimate. The exact read happens only where a caller asks for it, which is the contract in
  README's "Measuring bloat" and [docs/measure.md](docs/measure.md).

## 0.2 (2026-10-14)

**Correction to 0.1, which is not edited because a released entry is not rewritten.** The 0.1
entry below says "Where `pg_lock_tree` is installed, a cause that is a lock names the holder".
That is wrong about the dependency. This extension never references `pg_lock_tree`: no
`pg_extension` lookup, no call into it, no branch that reads it. A cause that is a lock names
the holder from `pg_locks` joined to `pg_stat_activity`, so it does so whether or not
`pg_lock_tree` is installed. The sentence read as though the holder were named only when
`pg_lock_tree` is present, and the effect is the opposite: nothing needs it for this.


The holder, in structured form. No existing output changes: every sentence and every
evidence file is byte-identical to 0.1, and the scenario suite fails if one moves.

- `bloat_cause_holder(age, gap)` returns every horizon holder as a row: `kind`, `pid`,
  `gid`, `slot_name`, `application_name`, `state`, `who`, `since`, `xid_age`. It exists
  for `bloat_cause_command()`, which has to emit a statement naming a pid or a gid. In
  0.1 the holder was named only in `cause_detail`, which is prose, and a caller cannot
  get a pid out of an English sentence without parsing it.
- A logical replication slot is deliberately absent: it holds `catalog_xmin`, which
  protects catalog rows rather than user tables, and `s2` asserts that.
- `bloat_cause_findings()` now reads `bloat_cause_holder()` instead of keeping its own
  copy of the holder logic, so the holder is defined once and used everywhere. No
  sentence and no evidence file changes: the three columns the sentences use are
  selected from the shared function, and the scenario suite fails if one moves.
- `bloat_cause_holder()` is executable by `PUBLIC`, which is a change of mind from
  the first draft of this release. `bloat_cause_findings()` is SECURITY INVOKER, so
  revoking the holder from `PUBLIC` would break the two-line grant in
  [INSTALL.md](INSTALL.md) for any role following it. `EXECUTE` is not visibility: a
  role without `pg_read_all_stats` still cannot read the sessions the holder reports.
- `bloat_cause_command(age, gap)` returns one statement per table for the primary
  cause only, returned and never run, with what running it loses in the same row. A
  session holder is cancelled with `pg_cancel_backend()` rather than terminated; a
  prepared transaction takes `ROLLBACK PREPARED`. `pg_terminate_backend()` is never
  offered, and a standby holder produces no row at all because the query is on the
  other host.
- Three autovacuum causes return a read-back rather than an action, because
  `ALTER TABLE ... RESET (autovacuum_enabled)` would read as the fix and would not
  help when the threshold is simply never reached. Only `autovacuum behind` acts,
  with `VACUUM (VERBOSE)`.
- Graded the way the other two functions are: not executable by `PUBLIC`.

## 0.1 (2026-10-12)

The first release. Current state only: it reads the live catalogs, keeps no history,
and projects no dates.

- One row per bloated table, ordered by reclaimable space held, each carrying the
  evidence that names the blocker and the statement that clears it.
- Four cause families: something holding back VACUUM, autovacuum falling behind or off,
  autovacuum kept off the table by a lock, and updates that cannot stay on the page.
- `bloat_cause_findings()` and `bloat_cause_text()` read on the caller's rights and
  never wait: a table that cannot be locked in time is reported "not established"
  rather than stalling the caller.
- Closed by default. Every object is revoked from `PUBLIC`, and what a monitoring role
  loses without each grant is listed in [INSTALL.md](INSTALL.md).
- Where `pg_lock_tree` is installed, a cause that is a lock names the holder.
- PostgreSQL 14 and later, pure SQL, no `shared_preload_libraries` and no restart.

Later versions: none. The design questions and the evidence for the ranking rule are in
[docs/design.md](docs/design.md) and [docs/ranking.md](docs/ranking.md); the measured
figures behind them are in [scenarios/README.md](scenarios/README.md).