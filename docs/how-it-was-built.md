# How it was built

The plan pg_bloat_cause was built from, in order, with what each step changed. It used to be the
second half of the README; it lives here so the README can stay about using the extension. What
changed in each release is in [CHANGELOG.md](../CHANGELOG.md).

## The build plan, step by step

In order. Steps 1 to 3 settle what the tool says; 4 onwards build it.

### 1. Wait for, or write, the shared contract

Payload keys, `event` vocabulary, channel naming, version floor and naming conventions are decided
once in [pg_incident_watch](https://github.com/apjapj/pg_incident_watch#next-steps). Do not invent local
versions. The floor is **PostgreSQL 14 and later**. PostgreSQL 14 reached upstream end of life on 2026-11-12; the floor stays at 14. Features newer
than 14 are per-feature checks with a stated degradation, never a floor: on 14 and 15 there is no
`n_tup_newpage_upd`, so the HOT-update finding reports what it cannot tell apart instead of guessing.

### 2. Build the scenario fixtures first

As pg_lock_tree did with `scenarios/`: one script per cause that builds real bloat and leaves it
there, so every later step has something to be right about. At least:

1. long `idle in transaction` session holding the horizon
2. inactive logical replication slot
3. physical standby with `hot_standby_feedback = on` and a long query on the standby
4. orphaned prepared transaction (needs `max_prepared_transactions > 0`, skip where absent)
5. `autovacuum_enabled = false` on one table
6. autovacuum thresholds too high for a hot table (both the dead-row and the insert threshold)
7. autovacuum kept off a table by a lock held by an open `LOCK TABLE`: skipped when ordinary,
   waiting when anti-wraparound
8. non-HOT updates from an indexed column, and separately from `fillfactor = 100` on a wide row
9. two causes at once, to pin down ranking

Each scenario should also print what the usual hand-written query reports, so the README can show
the difference rather than claim it.

**Done, in [`scenarios/`](../scenarios/README.md).** All nine run on PostgreSQL 14 to 19, plus s10 and
s11 for the never-vacuumed case in [docs/ranking.md](ranking.md); s3 needs a
primary/standby pair, which `scenarios/standby.sh` builds. Four of them corrected this document: the
logical-slot example above, the lock row in the causes table, the threshold row, and where a
standby's horizon shows (on its slot, not its walsender).

### 3. ~~Define the ranking~~ **Done: [docs/ranking.md](ranking.md)**

Settled before any SQL. Per table, the primary finding is the most upstream cause present, and every
other cause is a secondary line under it; s9 is the worked case. One part is still open there: when a
horizon holder exists but is not the reason a table's rows stay.

What follows is the proposal it started from. The overview promises "ranks why dead rows aren't being cleaned up". Write down the rule before the
code. Proposed: a horizon holder outranks everything, because nothing else is fixable while it is
there; then a lock wait; then autovacuum off or behind; then HOT efficiency, which is a tuning
finding rather than an incident. Within a cause, rank by estimated dead heap bytes, not dead-row
share, so a small table at 90% does not outrank a large one at 40%.

### 4. ~~The first version: diagnose only~~ **Done: 0.1, tagged `v0.1.0`, [INSTALL.md](../INSTALL.md)**

`pg_bloat_cause--0.1.sql`: the view `bloat_cause`, `bloat_cause_findings()` behind it, and
`bloat_cause_text()`. Every scenario asserts the finding this view gives for its table, on PostgreSQL 14
and 18, and all pass; [docs/design.md](design.md) records the decisions and what the scenarios
and the grant test changed. [INSTALL.md](../INSTALL.md) has the grants.

The original plan for it: `bloat_cause` (view, one row per table with a cause) and `bloat_cause_text()` (the sentence form).
No history, no alerting. This is the part that has to be right, and it is useful mid-incident on its
own.

Specific things to get right:

- **Attributing a horizon to a table.** A pinned horizon affects every table, so the finding has to
  say "this is why `orders` cannot be cleaned" and name the one holder, not list every table.
  Catalog-only horizons (`catalog_xmin` of a logical slot) affect catalog tables, not user tables;
  report them separately.
- **Age of the cause**, from `xact_start`, slot state, or `pg_prepared_xacts.prepared`, because
  "for 3 days" is the half of the sentence that drives action.
- **Standbys.** A primary cannot see what a standby's long query is. With a physical slot it sees the
  standby's horizon on the slot's `xmin`, not on `pg_stat_replication.backend_xmin`, which is NULL
  ([s3](../scenarios/evidence/s3_standby_feedback.pg18.txt)). Say "held back by standby
  `<application_name>`", and say the fix is on the standby.
- **Not a cause**: a table that is bloated from one past event and is now being vacuumed normally.
  Dead space that VACUUM has already reclaimed into the free space map is not "dead rows". Do not
  raise it.
- **Lock chains**: if `pg_lock_tree` is installed, find its schema via `pg_extension` and call it;
  if not, report the direct blocker pids from `pg_blocking_pids()`. Test both.
- **Waits that are not locks**: an autovacuum worker waiting on a buffer pin (`BufferPin`) is not in
  the lock graph; say so rather than reporting nothing.

### 5. ~~Act: `bloat_cause_command()`~~ **Done: 0.2**

One statement per cause, returned and never run, as `lock_tree_command()` does. Destructive steps
(dropping a slot, terminating a session) must say what they lose in the same row, since dropping a
logical slot loses that consumer's position.

Shipped as `bloat_cause_command()`: one row per table, the primary cause only, with `loses` beside
the statement. `pg_cancel_backend()` for a session running a query, `pg_terminate_backend()` for a
session in any other state (0.7.2: up to 0.7.1 an idle-in-transaction holder got a cancel, which
does nothing to it), `ROLLBACK PREPARED` for a prepared transaction, no row at all for a standby
holder. See [docs/ranking.md](ranking.md) rule 3.

### 6. ~~Review and detect~~ **Done: 0.4.0, [docs/detect.md](detect.md)**

`bloat_cause_sample()`, `bloat_cause_history`, `bloat_cause_prune()`, `bloat_cause_notify()`,
`bloat_cause_notify_resolved()` and `bloat_cause_alert`, following the shared contract. It reuses
pg_lock_tree's lessons from its own docs: compare escalation against the last notification rather
than the last sample, keep samples as separate statements, and never store query text that would
have to be redacted on every sample. The contract is settled in
[docs/detect.md](detect.md), written before the SQL the way `docs/measure.md` was. 0.5.0 adds
the opt-in that does store it, `bloat_cause.holder_query`, with its redaction and truncation in
[docs/holder-query.md](holder-query.md); the column is NULL in 0.4.x and until a session turns
the setting on.

### 7. Docs, grants and the matrix

`INSTALL.md` with the exact grants (`pg_read_all_stats` plus `SELECT` on the views, and what
`pgstattuple` additionally needs: it is granted to `pg_stat_scan_tables`), a reference page, and the
shared PG matrix. Tests run with and without pgstattuple and pg_lock_tree.

Done: [INSTALL.md](../INSTALL.md), [docs/reference.md](reference.md), and the PG matrix, which **runs
14 to 19** on every push. 19 runs as the `19.0` image tag and uses the `include` form and a
separate apt major, as pg_lock_tree's workflow does.

The with-and-without-`pgstattuple` matrix leg was the gap here, and step 6 closed it: `ci/job.sh`
removes `pgstattuple` from both servers after the first scenario pass and runs the scenarios again,
so the estimate path is exercised on a cluster that never had it. The sampler never measures and
never needs it.

The `pg_lock_tree` interaction was written up here as a real gap, and checking it showed the gap is
not coverage at all. This extension never references `pg_lock_tree`: no `pg_extension` lookup, no
call into it. The lock holder is named from `pg_locks` joined to `pg_stat_activity`, so it works
whether or not `pg_lock_tree` is installed, and there is no branch that could differ. What was
actually wrong was three prose claims saying otherwise, corrected in 0.2. Deeper integration, naming
a whole lock chain through `pg_lock_tree`, is not built.

## Questions that were open during the build

- **Index bloat: decided, out of scope.** B-tree bloat has different causes, a different fix
  (`REINDEX CONCURRENTLY`), a different measurement and different permissions. If pursued it is a
  separate tool, not a later release of this one; the reasoning is in
  [docs/index-and-toast.md](index-and-toast.md).
- **TOAST: decided, folded into the parent.** It is the parent's storage, vacuumed with it and
  subject to the same horizon/autovacuum/lock causes. It will appear as a secondary measured line on
  the parent, never as a row for `pg_toast.pg_toast_<oid>`, and never as the primary cause. The
  fixture and threshold are in [docs/index-and-toast.md](index-and-toast.md).
- `n_dead_tup` is an estimate that resets on a stats reset and after crash recovery, on every
  version (PG 15 moved the statistics into shared memory but still discards them on recovery). How much of
  the "40%" can rest on it when pgstattuple is absent? **Answered, and the answer is that it is never
  presented as a measurement.** Every row says `dead_rows_source = 'estimated'`, a sample taken across
  a reset writes a marker row rather than reading as a table that cleared, and the measured figure is
  a separate opt-in function rather than a value in the same column. What the estimate cannot do is
  size a reclaim, and that is what [docs/detect.md](detect.md) settles.
- ~~Should the estimate path be visibly marked (`measured` vs `estimated`) in every row?~~ **Done.**
  `dead_rows_source` is a column on every row of `bloat_cause` and of `bloat_cause_history`, and it
  says `estimated` on every row the extension writes.
