# Measurement targets (written before any game day, kept even if missed)

| Metric | Measured by | Target |
|---|---|---|
| Unplanned failover (writes stop to writes resume) | ledger timestamps, GD1 | 30 s or less |
| Planned switchover write gap | ledger timestamps, GD2 | 10 s or less |
| Lost acknowledged writes | ledger vs table, GD1 | stated number (asynchronous replication) |
| Point-in-time recovery time, lab dataset | wall clock, GD3 | 10 min or less |
| Total loss rebuild time | wall clock, GD8 | 15 min or less |
| WAL alert fires after store goes down | Alertmanager, GD4 | 5 min or less |
| Errors at 400 clients, direct vs pooled | pgbench, GD6 | pooled: 0 errors |
| Age of last successful backup | metric, alert threshold | alert above 26 h for a daily backup |

Replication mode for the lab: asynchronous (CNPG default). The lost-write number is stated
and measured, not assumed zero. See the decision record on sync vs async when it is written.
