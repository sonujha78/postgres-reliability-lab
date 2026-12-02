# GD3 prediction: the fat-finger DROP TABLE
Fault: note the UTC time, then DROP TABLE orders.
- Replicas replay the drop within seconds. Replication does not help. Only point-in-time recovery does.
- Recovery into a NEW cluster at one second before the drop. Damaged cluster is never overwritten.
- Recovery duration for the small lab dataset: 2 to 5 min. Target 10 min or less.
- Row count and checksum of orders match the ledger up to the recovery target.
- Would surprise me: a time zone mismatch (UTC only), or recovery stopping before the target for lack of archived WAL.
