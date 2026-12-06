# Runbook GD4: the backup store disappears (and "pg_wal is filling up")

**Alerts.** DblPostgresWalArchivingFailing (page, fired after 262 s) and, later, DblPostgresBackupTooOld (ticket).

**Checks.**
1. `kubectl cnpg status dblcluster -n dbl-data`: the continuous backup section shows "Working WAL archiving", "WALs waiting to be archived" and the last failed WAL.
2. On the primary: the number of segments waiting is `select count(*) from pg_ls_archive_statusdir() where name like '%.ready'`; failed archives `select failed_count from pg_stat_archiver`.
3. Is the store reachable? `kubectl -n dbl-objstore get deploy,pods` and `./scripts/objstore-ls.sh dblcluster/`.
4. Other causes of a growing `pg_wal`: a replication slot holding WAL for a dead replica (`select slot_name, active, wal_status from pg_replication_slots`), a runaway job.

**Actions.** Bring the store back. The archive catches up by itself (143 s in the drill, 12 segments). Do **not** delete WAL files by hand. Watch the disk meanwhile; in this lab a safety stop returns the store when 60 segments are waiting or the host has less than 8 GB free.

**What GD4 measured.** 15 minutes without the store: 0 lost, no write errors (13191 acknowledgements), backlog 0 to 12 segments (0.79 per minute at a throttled 300 tps), alert visible after 262 s, catch-up 143 s after the store returned, alert gone 331 s after (the rule looks at 5 minutes of failures). The "WAL growth MB per minute" printed by the script is not a valid rate (F94).

**Not shown.** What Postgres does when the disk really fills (the volume's size is not enforced here, and it shares the host disk).

Script: `scripts/gd4.sh`. Prediction: `scenarios/GD4.md`. Evidence: `evidence/gd4/`.
