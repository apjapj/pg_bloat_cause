#!/usr/bin/env bash
# s7: autovacuum and a lock. The README expected an autovacuum worker WAITING on the lock. That is
# only half true, and this scenario shows both halves:
#
#   part 1, an ordinary autovacuum: it does not wait. It asks for the lock without waiting and, if it
#     cannot have it, skips the table and tries again next naptime. Nothing appears in pg_stat_activity;
#     the evidence is a stale last_autovacuum and, with log_autovacuum_min_duration >= 0, a
#     "skipping vacuum ... lock not available" line in the server log.
#   part 2, an anti-wraparound autovacuum: it does wait, visibly, with wait_event_type = Lock. Forced
#     here with a per-table autovacuum_freeze_max_age of 100,000 and 110,000 burned xids.
#
# The lock holder takes SHARE UPDATE EXCLUSIVE and no xid, so it holds no horizon: the only thing
# stopping cleanup is the lock.
. "$(dirname "$0")/lib.sh"
SINCE=$(date -u +%Y-%m-%dT%H:%M:%SZ)
# Byte offset into the server log, taken before anything is created, for the case where there is no
# BC_CONTAINER to `docker logs`. `docker logs --since` filters by time, which needs no offset, but a
# log FILE has to be cut somewhere and a line count would include every skip this container ever
# logged, including those of an earlier scenario. A byte offset is exact and needs no clock
# comparison. Empty when there is no readable file, and then the count below is empty too.
LOGFILE=$(psql -X -At -c "SHOW log_destination" >/dev/null 2>&1 && \
          ls -1 /var/log/postgresql/postgresql-*-main.log 2>/dev/null | head -1)
[ -n "${LOGFILE:-}" ] && LOGOFF=$(wc -c < "$LOGFILE") || LOGOFF=""
setup_schema
# autovacuum_freeze_max_age is set here, at creation, and not in part 2: changing a reloption takes the
# same SHARE UPDATE EXCLUSIVE lock the holder has, so the first draft blocked on its own holder.
# 100,000 is the lowest value allowed, and on a fresh table age(relfrozenxid) is far below it, so part 1
# is still an ordinary autovacuum.
make_table s7_orders 100000 "WITH (autovacuum_enabled = false, autovacuum_vacuum_threshold = 50, autovacuum_vacuum_scale_factor = 0.01, autovacuum_freeze_max_age = 100000)"
# Autovacuum must be on for the scenario, but nothing may be left for it to do before the holder takes
# the lock. The 100,000 inserts are past the insert threshold (1000 + 20% of the rows), and a worker that
# reached the table in that window vacuumed it: on a busy host last_autovacuum then had a value in the
# baseline query and the stale-statistics clause a different age (seen on 16, 17 and 18). So the table
# is created with autovacuum off, VACUUM (ANALYZE) clears both counts, and only then is autovacuum
# switched back on, before the holder exists (the reloption change needs the lock the holder takes).
# With nothing counted, autovacuum has no reason to visit the table until the UPDATE under the lock.
# last_vacuum is therefore always set in the evidence, masked, and last_autovacuum never is.
psql_q -c "VACUUM (ANALYZE) $SCHEMA.s7_orders"
psql_q -c "ALTER TABLE $SCHEMA.s7_orders RESET (autovacuum_enabled)"
start_holder s7 "LOCK TABLE $SCHEMA.s7_orders IN SHARE UPDATE EXCLUSIVE MODE;"
psql_q -c "UPDATE $SCHEMA.s7_orders SET status = 'paid'"
naptime=$(val "SELECT setting::int FROM pg_settings WHERE name = 'autovacuum_naptime'")
note "part 1: waiting $((naptime * 4)) s for an ordinary autovacuum to try the table"
sleep $((naptime * 4))

# The read below is of a cumulative statistic (usual_query reads pg_stat_user_tables): settle it
# rather than assume the long sleep covered the stats collector's own cadence.
settle_stats
usual_query s7_orders
say "evidence, part 1: autovacuum workers on this table right now (expected: none)"
# Filtered to the worker on THIS table, for the same reason part 2 is: the bare
# backend_type = 'autovacuum worker' selected every worker in the cluster, so a transient worker on
# an unrelated table added a row and failed the strict evidence comparison once in CI before passing
# identically on a rerun. The fact this part asserts is that an ordinary autovacuum skips s7_orders,
# so a worker anywhere else is noise; filtering it out keeps the assertion and makes the capture
# deterministic.
psql -X -P pager=off -c "
SELECT pid, backend_type, wait_event_type, wait_event, left(query, 70) AS query
  FROM pg_stat_activity
 WHERE backend_type = 'autovacuum worker'
   AND query LIKE '%s7_orders%'"
say "evidence, part 1: the server log, if this is one of the scenario containers"
# Two ways to reach it, because the two CI platforms hold the log in different places. BC_CONTAINER
# names the scenario container and `docker logs --since` reads it, which is how ci/job.sh runs it. On
# the Forgejo runner there is no container to name and the server is a local Debian cluster whose log
# is a file, so the file is read from the byte offset taken above. Both must print the SAME line, or
# the one committed evidence file per version cannot match on both platforms.
if [ -n "${BC_CONTAINER:-}" ]; then
    # The exact count depends on where the 40 s wait falls against the naptime (4 in one run, 5 in the
    # next), so the evidence records the fact that cannot move: at least three skips.
    skips=$(docker logs --since "$SINCE" "$BC_CONTAINER" 2>&1 | grep -c 'skipping vacuum of "s7_orders" --- lock not available')
elif [ -n "${LOGOFF:-}" ]; then
    skips=$(tail -c "+$((LOGOFF + 1))" "$LOGFILE" | grep -c 'skipping vacuum of "s7_orders" --- lock not available')
else
    skips=0
fi
if [ -n "${BC_CONTAINER:-}" ] || [ -n "${LOGOFF:-}" ]; then
    note "autovacuum logged \"skipping vacuum of s7_orders --- lock not available\" at least 3 times in 40 s: $([ "$skips" -ge 3 ] && echo true || echo "false ($skips)")"
else
    note "BC_CONTAINER not set and no readable server log, log not read"
fi

finding s7_orders
assert_finding s7_orders 'lock keeps vacuum off' '' '' '%bloat_scen_s7%ShareUpdateExclusiveLock%autovacuum skips the table'
say "part 2: forcing an anti-wraparound autovacuum"
psql_q -c "CREATE OR REPLACE PROCEDURE $SCHEMA.burn_xids(n int) LANGUAGE plpgsql AS \$\$
BEGIN FOR i IN 1..n LOOP PERFORM txid_current(); COMMIT; END LOOP; END \$\$" -c "CALL $SCHEMA.burn_xids(110000)"
# The fact that matters, not the raw age: the raw value moved by one xid between two runs (110,005 and
# 110,006), which made the evidence differ for no reason anyone cares about.
note "age(relfrozenxid) is at least 110,000 xids, over the table's autovacuum_freeze_max_age of 100,000: $(val "SELECT age(relfrozenxid) >= 110000 FROM pg_class WHERE oid = '$SCHEMA.s7_orders'::regclass")"
sleep $((naptime * 3))
say "evidence, part 2: autovacuum workers now"
# Filtered to the worker acting on THIS table, and that filter is load-bearing. The bare
# backend_type = 'autovacuum worker' returned every worker in the cluster, so any other one existing
# at that moment added a row to the evidence and failed the job. It did, in CI: a second row appeared
# as "613 | | |", with a raw pid and no wait event, and the run went red while the assertion it exists
# to make was passing. A scenario about one table's lock should show the worker on that table.
psql -X -P pager=off -c "
SELECT pid, wait_event_type, wait_event, left(query, 80) AS query
  FROM pg_stat_activity
 WHERE backend_type = 'autovacuum worker'
   AND query LIKE '%s7_orders%'"
finding s7_orders
assert_finding s7_orders 'lock blocks anti-wraparound vacuum' '' '' '%anti-wraparound autovacuum is waiting%bloat_scen_s7%'
expected "part 1: autovacuum skipped s7_orders because session bloat_scen_s7 holds a conflicting
  lock; invisible except as a stale last_autovacuum and a log line. Part 2: an anti-wraparound
  autovacuum waits on the same lock, visibly. Either way the fix is to end the lock holder."
