# Runbook GD6: the connection storm ("too many clients")

**Alert.** DblPostgresConnectionsNearLimit (ticket): backends above 80 percent of `max_connections` for 2 minutes. The metric lags the real event by about 40 to 50 s.

**What it looks like.** New connections are refused with `FATAL: remaining connection slots are reserved for roles with the SUPERUSER attribute` (3 slots are reserved, so the application effectively has 97 of 100); "too many clients already" appears once the reserved slots are also taken. Existing sessions keep working; every new client, including a health probe, fails.

**Checks.** `select count(*) from pg_stat_activity where backend_type = 'client backend'` against `show max_connections`; who holds them (`group by application_name, state`); idle connections held by application pools (40 pods with a pool of 10 are 400 connections for a limit of 100).

**Fixes.** Put the application behind the pooler (the lab's PgBouncer in transaction mode, host port 25012) and cut the application pools; do not just raise `max_connections` (the primary's container peaked at 443 MiB of its 512 MiB limit during the storm).

**What GD6 measured.** 400 clients, direct: 95 connected, 305 failed (6 "too many clients", 182 connect timeouts, 117 FATAL), `pgbench` exits 1; through the pooler: 400 connected, 0 errors, `pgbench` 2080 tps; a fresh-connection canary on the direct endpoint succeeded 4 times and failed 40 times during the direct storm, and 74 and 0 during the pooled one; the near-limit alert fired after 171 s; the database did not restart.

**Not shown.** Session-state problems behind a transaction-mode pooler (decision 03).

Scripts: `scripts/gd6.sh`, `scripts/storm.py`, `scripts/hold_conns.py`. Predictions: `scenarios/GD6.md`, `GD6-addendum.md`. Evidence: `evidence/gd6/`.
