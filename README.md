# pg_bloat_cause

[![CI](https://github.com/apjapj/pg_bloat_cause/actions/workflows/ci.yml/badge.svg)](https://github.com/apjapj/pg_bloat_cause/actions/workflows/ci.yml)
[![Licence: PostgreSQL](https://img.shields.io/badge/licence-PostgreSQL-blue.svg)](LICENSE)

**What is keeping dead rows from being cleaned up.** Bloat is a symptom; this tool names the cause.

![Terminal output of pg_bloat_cause on PostgreSQL 18: orders is 44% dead rows because an idle-in-transaction session holds the cleanup horizon; bloat_cause_command() prints pg_terminate_backend with what it loses, and after it VACUUM leaves 0 dead rows.](https://github.com/apjapj/pg_incident_watch/raw/main/images/pg_bloat_cause.png)

Part of [pg_incident_watch](https://github.com/apjapj/pg_incident_watch). Pure SQL, `CREATE EXTENSION pg_bloat_cause`, no
restart, no `shared_preload_libraries`. Status: **0.8.0**, built and tested on
PostgreSQL 14 to 19 (19.0). Install and grants:
[INSTALL.md](INSTALL.md). What changed in each release: [CHANGELOG.md](CHANGELOG.md). Changing
it or releasing it: [CONTRIBUTING.md](CONTRIBUTING.md).

## Quick start

```bash
pgxn install pg_bloat_cause           # from PGXN; or `sudo make install` from a clone or the PGXN zip
```

```sql
CREATE EXTENSION pg_bloat_cause;
SELECT * FROM bloat_cause_text();      -- each table's cause, worst first, as one sentence
SELECT * FROM bloat_cause_command();   -- the statement that removes each cause; returned, never run
SELECT * FROM bloat_cause_reclaim('public', 'orders');  -- then the rewrite that gives the space back
SELECT * FROM bloat_cause;             -- the same findings as columns
```

The monitoring role's grants and `pgstattuple` are in [INSTALL.md](INSTALL.md); history and alerts
(`bloat_cause_sample()`, `bloat_cause_notify()`) are in [docs/detect.md](docs/detect.md); every object is
in [docs/reference.md](docs/reference.md). How the extension was built, step by step, is in
[docs/how-it-was-built.md](docs/how-it-was-built.md).

## PostgreSQL 13 and older

PostgreSQL 13 and older are not supported. On PostgreSQL 13.23 (2026-10-29), `CREATE EXTENSION
pg_bloat_cause` fails with:

```text
PostgreSQL 13 and older: needs PostgreSQL 14 or later; this is 13.x
```

<!-- BEGIN family section: generated from scripts/family.toml by scripts/family-section.py; edit the list, not this text -->
## The family

pg_bloat_cause is one of a family of small, pure-SQL PostgreSQL extensions. Each one answers one question and installs on its own. Any combination can share a database. The family at the time of this release:

| Extension | Question it answers |
|---|---|
| [pg_lock_tree](https://github.com/apjapj/pg_lock_tree) | What is stuck right now? |
| **pg_bloat_cause** (this extension) | What is keeping dead rows from being cleaned up? |
| [pg_limit_runway](https://github.com/apjapj/pg_limit_runway) | Which hard limit will we hit next, and when? |
| [pg_migration_guard](https://github.com/apjapj/pg_migration_guard) | Will this change lock production? |
| [pg_config_risk](https://github.com/apjapj/pg_config_risk) | Which setting is putting my data at risk? |
| [pg_query_regress](https://github.com/apjapj/pg_query_regress) | What got slower since yesterday? |
| [pg_index_waste](https://github.com/apjapj/pg_index_waste) | Which indexes cost more than they give? |
| [pg_slow_cause](https://github.com/apjapj/pg_slow_cause) | What in this plan is making the query slow? |
| [pg_wal_pressure](https://github.com/apjapj/pg_wal_pressure) | Why is WAL piling up? |
| [pg_lag_cause](https://github.com/apjapj/pg_lag_cause) | Why is the standby behind? |

The current list, the shared alert format and the reference listener are in [pg_incident_watch](https://github.com/apjapj/pg_incident_watch). That repository also has the script that installs the extensions together in one database and runs their tests.
<!-- END family section -->

## Overview

Bloat tools report how big a table is and how much of it is dead. That is the symptom, and it leaves
the operator to work out why VACUUM is not keeping up. pg_bloat_cause answers the why, per table,
ranked worst first, in one sentence (an illustration of the format, not a measurement):

```
orders: 40% dead rows, held back by session 4127 (idle in transaction) for 3 days
```

An earlier version of this example blamed a logical replication slot. That was wrong, and
`scenarios/s2_logical_slot.sh` shows it: a logical slot holds back catalog rows (`catalog_xmin`), not
an ordinary table's. With an inactive slot in place, VACUUM removed all
[100,000](scenarios/evidence/s2_logical_slot.pg18.txt) dead rows of the user table and could not remove
[6,000](scenarios/evidence/s2_logical_slot.pg18.txt) in `pg_attribute`. The same run on 14:
[100000](scenarios/evidence/s2_logical_slot.pg14.txt) and [6000](scenarios/evidence/s2_logical_slot.pg14.txt).

### The causes it ranks

| Cause | What it means | Where the evidence is |
|---|---|---|
| **Something holding back VACUUM** | The xmin horizon is pinned, so dead rows cannot be removed however often VACUUM runs | `pg_stat_activity.backend_xmin` / `backend_xid` (long transaction), `pg_replication_slots.xmin` (a standby with `hot_standby_feedback` and a physical slot: measured in s3, its horizon shows HERE and `pg_stat_replication.backend_xmin` is NULL; a logical slot's `catalog_xmin` holds back catalog tables only), `pg_stat_replication.backend_xmin` (a standby with feedback and no slot; PostgreSQL's documented behaviour, not measured here: s3 uses a slot), `pg_prepared_xacts` (orphaned prepared transaction) |
| **Autovacuum falling behind or off** | VACUUM could clean up but is not running often enough, or at all, for this table | `pg_stat_user_tables` (`n_dead_tup`, `last_autovacuum`, `last_vacuum`, `n_ins_since_vacuum`), `reloptions` (`autovacuum_enabled=false`, per-table thresholds), BOTH computed trigger thresholds (dead-row and, since 13, insert-based: either one firing cleans the table) |
| **Autovacuum kept off the table by a lock** | An ordinary autovacuum does **not** wait for a lock: it skips the table and tries again next naptime, so nothing shows in `pg_stat_activity`. Only an anti-wraparound autovacuum waits, visibly | For the ordinary case: a stale `last_autovacuum` with dead rows over the threshold, and a session holding a conflicting lock in `pg_locks` (the server log says `skipping vacuum ... lock not available` when `log_autovacuum_min_duration >= 0`). For the anti-wraparound case: `backend_type = 'autovacuum worker'` with `wait_event_type = 'Lock'`. The holder is named from `pg_locks` joined to `pg_stat_activity`, with no dependency on `pg_lock_tree` |
| **Updates that cannot stay on the page** | Non-HOT updates, because an indexed column changes or the page has no room (`fillfactor`) | `n_tup_upd` vs `n_tup_hot_upd`; on PG 16+ `n_tup_newpage_upd` counts updates that moved to a new page, which is evidence for "no room" (see the scenarios for how cleanly); on 14 and 15 the finding says it cannot tell the two apart |

### What a finding looks like

Every finding carries the same parts, which is what makes it a family member:

- **Diagnose**: table, dead-row share and size, the cause, how long the cause has been in place, and
  a one-line sentence like the one above.
- **Act**: the least destructive statement that removes the cause, never the symptom. Cancel the
  long query if it is running, terminate the session if it is idle in transaction (a cancel cannot
  reach an idle session); `pg_drop_replication_slot()` for an abandoned slot, but only
  as a command to read, never as a default; `ROLLBACK PREPARED` for an orphan; an `ALTER TABLE ... SET
  (autovacuum_...)` or `fillfactor` change. `VACUUM` itself is offered only after the cause is gone,
  because before then it removes nothing. Getting the space back is a separate step,
  `bloat_cause_reclaim()`: on PostgreSQL 19 `REPACK (CONCURRENTLY)` where the table allows it, with
  its old-snapshot caveat (a transaction with an older snapshot sees the table as empty), and
  `VACUUM FULL` before 19. On 19 a finding also says whether autovacuum is on the table now, in
  which mode, or queued.
- **Detect**: `NOTIFY` on the `bloat_cause` channel, once at onset, again when materially worse, once
  when cleared, in the shared payload format.
- **Review**: sampled history of horizon holders and per-table dead-row counts, so "the table doubled
  last week" can be traced to the slot that was there at the time.

### Measuring bloat

Exact measurement uses `pgstattuple` when it is installed; otherwise an estimate from `pg_class`
and `pg_stats`. `pgstattuple()` reads the whole table, so it must never run implicitly across a
database. `pgstattuple_approx()` reads only the pages the visibility map does not cover and is the
better default when exact is asked for on a large table.
