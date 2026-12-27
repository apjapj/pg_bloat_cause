#!/usr/bin/env bash
# s6: autovacuum is on, but the table's own threshold is set so high that a hot table never reaches
# it. Distinct from s5 because the table looks enabled, and from a horizon holder because a manual
# VACUUM would clean it.
. "$(dirname "$0")/lib.sh"
setup_schema
# The insert threshold is raised too, and the first draft found out why the hard way: with only the
# vacuum threshold set, the 100,000-row load tripped the INSERT-based trigger (13 and later,
# autovacuum_vacuum_insert_threshold + insert_scale_factor x rows), autovacuum ran inside the wait, and
# it removed the update's dead rows along with everything else. So a "threshold too high" finding has
# to read both thresholds, because either one firing cleans the table.
make_table s6_orders 100000 "WITH (autovacuum_vacuum_threshold = 5000000, autovacuum_vacuum_scale_factor = 0.5, autovacuum_vacuum_insert_threshold = 5000000, autovacuum_vacuum_insert_scale_factor = 0.5)"
for round in 1 2 3; do
    psql_q -c "UPDATE $SCHEMA.s6_orders SET status = 'round $round' WHERE id % 3 <> 0"
    [ "$round" = 3 ] && last_write=$(val "SELECT clock_timestamp()")
    # Each round prunes the previous round's dead versions in place where the horizon allows, so a
    # standby's feedback lag between rounds changes how many are left (133,334 and 200,001 in two runs).
    wait_for_standby_feedback
done
# Wait for the condition the finding claims, not for a fixed time. Until 0.7.2 this slept four
# naptimes (40 s) and assumed autovacuum had looked at the table by then; on a busy CI host it once
# failed after that sleep. The 200,001 updates are far past the default analyze threshold, so
# autovacuum analyzes the table, and the worker that analyzes it decides about VACUUM in the same pass
# (relation_needs_vacanalyze). An autoanalyze finished after the last update, with no changes left
# unanalyzed, is therefore proof that autovacuum has seen every dead row and chose not to vacuum: a
# stronger claim than "time passed". Up to 300 s, and a failure rather than a guess if it never comes.
# The poll reads n_mod_since_analyze, a cumulative counter, so settle first (check-scenario-stats.sh).
settle_stats
note "waiting for autovacuum to analyze s6_orders after the last update (it decides about VACUUM in the same pass), up to 300 s"
seen=""
for i in $(seq 1 300); do
    [ "$(val "SELECT coalesce(last_autoanalyze > '$last_write' AND n_mod_since_analyze = 0, false)
                FROM pg_stat_user_tables WHERE schemaname = '$SCHEMA' AND relname = 's6_orders'")" = t ] && { seen=1; break; }
    sleep 1
done
[ -n "$seen" ] || note "FAIL  s6_orders: autovacuum did not analyze the table within 300 s of the last update, so nothing shows it declined to vacuum"

# The read below is of a cumulative statistic: settle it rather than assume the long sleep covered
# the stats collector's own cadence.
settle_stats
usual_query s6_orders
measured s6_orders
say "evidence: the table's threshold against its dead rows"
psql -X -P pager=off -c "
SELECT c.relname, c.reloptions, s.n_dead_tup, s.autovacuum_count,
       coalesce((SELECT option_value::int FROM pg_options_to_table(c.reloptions) WHERE option_name = 'autovacuum_vacuum_threshold'),
                current_setting('autovacuum_vacuum_threshold')::int)
       + coalesce((SELECT option_value::float8 FROM pg_options_to_table(c.reloptions) WHERE option_name = 'autovacuum_vacuum_scale_factor'),
                  current_setting('autovacuum_vacuum_scale_factor')::float8) * c.reltuples AS would_trigger_at
  FROM pg_class c JOIN pg_stat_user_tables s ON s.relid = c.oid
 WHERE s.schemaname = '$SCHEMA' AND c.relname = 's6_orders'"
finding s6_orders
assert_finding s6_orders 'autovacuum thresholds not reached' '' '' '%5050000 dead rows, 5050000 inserted rows%'
expected "autovacuum is enabled but s6_orders' own threshold (5,000,000 + 0.5 x rows) is far above
  its dead rows, so it never triggers. The fix is to reset or lower the per-table thresholds."
