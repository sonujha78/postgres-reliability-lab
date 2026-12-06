# Decision 06: alert routing

**Choice.** Two receivers in Alertmanager, `dbl-page` and `dbl-ticket` (empty receivers in this lab; a real setup would put a pager and a ticket queue behind them).

| Alert | Severity | Why |
|---|---|---|
| DblPostgresInstanceDown | page | redundancy is gone or going; at night someone must look |
| DblPostgresWalArchivingFailing | page | the recovery point is moving away; a full disk follows |
| DblPostgresDiskUsageHigh | page | risk of an outage, but see below |
| DblPostgresReplicationLag | ticket | redundancy is degraded, not lost |
| DblPostgresBackupTooOld | ticket | needs action within a day, 26 h threshold |
| DblPostgresConnectionsNearLimit | ticket | needs action, but a pager at 03:00 will not fix an application's pool |

**What the game days say about this choice.**
- The failover and switchover outages (36.9 s and 28.6 s) were shorter than the 1 m `for:` of the InstanceDown rule, so alerting never saw them (F88). A short `for:` avoids paging on a normal failover and at the same time makes a normal failover invisible; failover time must be measured by other means (the ledger).
- DblPostgresWalArchivingFailing paged for about 40 s during a heavy write burst with the object store up (F104); which branch of the rule fired is not known. A page for a short archive lag is a candidate for demotion to a ticket or a longer `for:`.
- DblPostgresDiskUsageHigh is a proxy (database size plus WAL directory, divided by the volume request) because the kubelet has no volume statistics here, and it is dominated by the WAL directory, so it can stay above its threshold after the data is cleaned (F100). Paging on it deserves a second look.
- The backup-age alert fired naturally for about 17 hours while the host was suspended, with no routing configured at that time, so delivery of that firing was not captured.

**What is given up.** Nothing is delivered to a person in this lab; the routing was verified by reading the receiver back from the Alertmanager API for each fired alert.
