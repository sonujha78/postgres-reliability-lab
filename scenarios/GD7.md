# GD7 prediction: the lock pile-up
Fault: one session sits idle in transaction holding a lock, a migration waits, queries behind it wait.
- Latency climbs for queries on the same table, not only the migrated statement, because the waiting ALTER queues ahead of later readers.
- The blocker is found with pg_stat_activity and pg_locks (pg_blocking_pids).
- After setting lock_timeout and idle_in_transaction_session_timeout, the second run fails fast (migration cancelled by lock timeout, idle session terminated) instead of piling up.
- Would surprise me: unrelated tables being affected.
