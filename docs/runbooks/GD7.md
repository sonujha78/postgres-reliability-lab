# Runbook GD7: the lock pile-up (latency up, CPU low)

**Symptom.** Latency rises for queries on a table although CPU is low: a migration (`ALTER TABLE`) waits for a lock held by a session that is idle in a transaction, and every query that arrives after the migration queues behind it.

**Find the root blocker.** `pg_stat_activity` with `pg_blocking_pids(pid)` and `pg_locks`:
the waiting `ALTER TABLE` has `wait_event_type = Lock`, `wait_event = relation` and `blocked_by` the idle session; the queued readers are blocked by the `ALTER`, not by the idle session. The root blocker is the session that is itself blocked by nobody, `state = idle in transaction`.

**End it safely.** `select pg_terminate_backend(PID)` only when there is exactly one root blocker, it is idle in a transaction, and it belongs to the application you expect (the drill script refuses otherwise; its safety check was tested with four wrong cases).

**Prevent a repeat.** `ALTER ROLE app SET lock_timeout = '3s'` and `ALTER ROLE app SET idle_in_transaction_session_timeout = '10s'` (the lab set them on the application role `dbl_app`). Migrations should also set a short `lock_timeout` themselves. Keep in mind these settings live in the database, not in Git.

**What GD7 measured.** Before: the migration waited 12.0 s until the blocker was ended and completed 0.01 s after; a reader of the migrated table hit the 8 s cap; probes of an unrelated table stayed at 2 ms; the ledger lost nothing. After: the migration failed after 3.01 s with "canceling statement due to lock timeout"; the server ended the idle blocker ("idle-in-transaction timeout"); the slowest reader waited 2509 ms.

**Caveat.** In the "before" window only 2 probes of the migrated table completed, so the claim that queries behind the migration slow down rests on one capped probe plus the activity view (F105).

Scripts: `scripts/gd7.sh`, `scripts/gd7.py`. Predictions: `scenarios/GD7.md`, `GD7-addendum.md`. Evidence: `evidence/gd7/`.
