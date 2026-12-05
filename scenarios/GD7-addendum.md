# GD7 addendum: numbers for the parts I added (written before the drill; scenarios/GD7.md stays valid)
Setup: table gd7_orders (1000 rows) and an unrelated table gd7_other. One session updates a row and then sits idle in its transaction (application dbl-gd7-blocker).
A second session runs ALTER TABLE gd7_orders ADD COLUMN. Two probe sessions query gd7_orders and gd7_other every 0.5 s with an 8 s statement timeout, so a blocked
probe shows up capped at about 8000 ms in the numbers. The ledger writes to its own table the whole time.
Phase "before": the role has lock_timeout 0 and idle_in_transaction_session_timeout 0. After about 12 s the root blocker is ended with pg_terminate_backend, but only
when the activity view identified it (idle in transaction, application dbl-gd7-blocker, blocking others, not blocked itself); otherwise the script refuses.
Phase "after": the role gets lock_timeout 3s and idle_in_transaction_session_timeout 10s (ALTER ROLE ... SET); nobody kills anything.
- Before: probes of gd7_orders block until the cap (max about 8000 ms, at least one statement timeout); probes of gd7_other stay under 250 ms. The brief says
  "unrelated queries": I expect queries unrelated to the migration but on the SAME table to pile up, and queries on other tables not to.
- Before: the migration waits about 12 s (until the blocker is ended) and completes within 2 s after that.
- The ledger is not affected: 0 lost acknowledged writes, no gap above 1 s.
- After: a new session sees lock_timeout 3s and idle_in_transaction_session_timeout 10s; the migration fails after 2.5 to 4.5 s with "canceling statement due to lock timeout";
  the server ends the blocker at about 10 s with an idle-in-transaction message; probes of gd7_orders never wait more than 4500 ms and none reaches the 8 s cap;
  probes of gd7_other stay under 250 ms.
- Would surprise me: unrelated-table probes slowed, the ledger stalling, the root-blocker check refusing the real situation, or the role settings not visible to a new session.
