# GD6 prediction: the connection storm
Fault: pgbench with 400 clients against max_connections of 100.
- Direct: many clients fail with "too many clients already". About 300 or more of 400 fail to connect.
- Pooled (transaction mode): 0 errors. p95 latency is higher than a calm direct run because clients queue in the pooler.
- Would surprise me: pooled errors above 0, or the pooler itself becoming the bottleneck.
