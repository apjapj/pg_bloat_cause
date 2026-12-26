-- pg_bloat_cause 0.7.0 -> 0.7.1
--
-- 0.7.1 changes no SQL. It is the first release published on PGXN: the tests wait for exact
-- statistics states, a partitioned-table test and an uninstall check were added, PostgreSQL 19.0
-- joined the CI matrix, and the PGXN archive lists only user documentation. A database already at
-- 0.7.0 has nothing to change; this file exists so the version can be bumped.
--
-- Nothing below but the guard.

\echo Use "ALTER EXTENSION pg_bloat_cause UPDATE TO '0.7.1'" to load this file. \quit
