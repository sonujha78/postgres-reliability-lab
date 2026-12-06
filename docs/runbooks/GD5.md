# Runbook GD5: disk pressure on the primary

**Alert.** DblPostgresDiskUsageHigh (page). It is a proxy: (database size plus WAL directory size) divided by the volume request, because the kubelet exposes no volume statistics for these volumes (F20, F61). The WAL directory alone was about 650 MB of the 2 Gi request at rest (`max_wal_size` 1GB, `wal_keep_size` 512MB), so the ratio is high before any data is added and does not fall when data is dropped (F100).

**Checks, in this order.**
1. Which part grew: database size (`cnpg_pg_database_size_bytes`, or `pg_total_relation_size` per table) or the WAL directory (`select sum(size) from pg_ls_waldir()`).
2. Unarchived WAL: go to the GD4 runbook. Slots holding WAL: `pg_replication_slots`.
3. Junk or a runaway job: find the largest relations; `DROP` or `TRUNCATE` what is safe to remove (in the drill, a junk table; its removal brought the primary's ratio down from 0.67 to 0.49, not under the threshold).

**Resize.** Not possible on this storage class: the API refused a patch of the claim to 3 Gi ("only dynamically provisioned pvc can be resized and the storageclass that provisions the pvc must support resize"). Where the storage class allows expansion, expand; otherwise recover into a larger new cluster (decision 05). Never delete WAL files by hand.

**What GD5 measured.** The alert fired on the primary 147 s after the fill started (threshold lowered to 0.40 as a drill value, restored to 0.85 afterwards); WAL archiving also alerted briefly; the data cleanup worked, the alert's own clean-up was not proven; 0 lost acknowledged writes.

**Not shown.** What Postgres does with a really full volume. That is a documented limit, not a result.

Script: `scripts/gd5.sh`. Predictions: `scenarios/GD5.md`, `GD5-addendum.md`, `GD5-addendum2.md`. Evidence: `evidence/gd5/` (run 2) and `evidence/gd5-run1-invalid/`.
