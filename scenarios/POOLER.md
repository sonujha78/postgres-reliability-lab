# Prediction: ledger through the PgBouncer pooler in transaction mode (written before the run)
Setup: Pooler dblcluster-pooler-rw, type rw, pool mode transaction, 2 instances, host port 25012.
The ledger runs 20 s per run, writes through the pooler, then is compared with the table read directly from the primary.
- Run A, ledger unchanged: psycopg prepares a statement server-side after the 5th execution of the same query.
  In transaction mode the next transaction can land on another server connection. Expectation: errors in err.log from a few seconds in
  ("prepared statement ... does not exist" or similar), stage insert, and fewer acks than the roughly 200 a calm 20 s run gives.
  I do not know the PgBouncer version or whether it supports protocol-level prepared statements; if Run A shows 0 errors,
  this prediction is falsified and that version handles them.
- Run B, ledger with prepared statements switched off (DBL_NO_PREPARE=1): 0 errors, 0 lost acknowledged writes, about 200 acks.
- A wrong password through the pooler must be refused.
- In both runs: 0 lost acknowledged writes (errors lose nothing, they only cost throughput).
