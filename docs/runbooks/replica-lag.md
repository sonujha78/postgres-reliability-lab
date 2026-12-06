# Runbook: replication lag

**Alert.** DblPostgresReplicationLag (ticket): a replica more than 30 s behind for 1 minute. The metric `cnpg_pg_replication_lag` is 0 on the primary as well, so the rule selects replicas with `cnpg_pg_replication_in_recovery == 1` (F65).

**Checks.** `kubectl cnpg status dblcluster -n dbl-data` (the streaming replication table: sent, write, flush and replay LSNs and lags per replica); on the replica `select pg_is_wal_replay_paused()`, `select pg_last_wal_replay_lsn()`; load on the node; a long-running query on the replica.

**What the drill showed.** Pausing WAL replay on one replica (`pg_wal_replay_pause()`) while the primary took writes made the metric read 0 for about the first minute, then 57.95 s and 117.92 s (it moves in steps of about 60 s; whether that is the scrape interval or the exporter's cache was not checked, F73); the alert fired after 174 s, was routed to `dbl-ticket`, and resolved 60 s after `pg_wal_replay_resume()`.

**Action.** Resume replay or fix the cause on the replica; do not promote a lagging replica. Reads from replicas must tolerate this lag (a read-your-writes policy is a stretch goal here).

Script: `scripts/drill-replication-lag.sh`. Prediction: `scenarios/ALERTS.md`. Evidence: `evidence/phase-4/drill-DblPostgresReplicationLag.json`.
