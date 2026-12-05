# GD6 addendum: predictions for the parts I added (written before the fault; scenarios/GD6.md stays valid)
Tools: pgbench -S -c 400 as the brief says, plus scripts/storm.py (400 threads, same code direct and pooled, prepared statements off, think time 0.2 s)
because I remember pgbench aborting on the first failed initial connection (from its source, not verified here). max_connections is 100.
- pgbench direct with 400 clients: aborts at startup with a connection error and exit status 1, no tps line. pgbench pooled: runs, no failed clients.
- storm.py direct: between 85 and 97 clients connect, at least 300 of 400 fail, and most failures say "too many clients already".
- storm.py pooled: 400 of 400 connect, 0 errors (the measurement-sheet target); its p95 query latency is higher than the calm direct run's p95.
- Fresh-connection canary on the DIRECT endpoint: during the direct storm at most 20 percent of its attempts succeed; during the pooled storm at least 95 percent.
- The postgres container restart counters do not change (97 backends in a 512Mi limit is a risk I cannot size).
- DblPostgresConnectionsNearLimit (severity ticket, threshold 0.8 unchanged, for: 2m): 85 idle connections held for up to 7 minutes make it visible 150 to 300 s
  after they are open, routed to dbl-ticket, gone within 300 s after they are closed.
