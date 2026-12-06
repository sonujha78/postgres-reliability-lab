# Decision 03: pooler mode

**Options.** Transaction pooling or session pooling in PgBouncer.

**Choice.** Transaction mode (`Pooler` `dblcluster-pooler-rw`, PgBouncer 1.26.1, 2 instances, `max_client_conn` 1000, `default_pool_size` 20).

**Reason.** The point of the pooler is to survive connection storms. In GD6, 400 clients straight at a database with `max_connections` 100 connected for only 95 of them (305 failed, `pgbench` aborted at startup), while the same 400 through the pooler all connected with 0 errors and 2080 tps. Session mode would hold one server connection per client and not absorb the storm.

**What breaks in transaction mode** (generally): anything that relies on one session across transactions, namely session settings (`SET`, `search_path` per connection), advisory locks held across transactions, `LISTEN/NOTIFY`, temporary tables, and some prepared-statement patterns. Two ways out: put such clients on a direct or session-mode connection, or make the state travel with the transaction or the role (for example `ALTER ROLE ... SET search_path`, schema-qualified names, `SET LOCAL`).

**What was observed here.** I predicted prepared-statement errors; the ledger through the pooler (psycopg, transaction mode, PgBouncer 1.26.1) had 0 errors with and without client-side prepared statements (finding F84), so that prediction was wrong, and I did not investigate whether this PgBouncer version tracks prepared statements. Session-state problems such as `search_path` were not tested.

**What is given up.** Session semantics, and a hop (the pooled p95 under the 400-client storm was 27.68 ms; the calm direct p95 was 2.72 ms, a different load).

**Revisit when.** An application needs session state or advisory locks across transactions: give it its own route.
