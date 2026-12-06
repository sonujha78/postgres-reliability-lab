# Runbook GD3: "the data I wrote an hour ago is gone" (DROP TABLE)

**Fact to start from.** Replicas copy a logical mistake almost at once (the replicas showed the table gone after 0.2 s). Replication does not help; only point-in-time recovery does.

**Steps.**
1. Stop further damage if needed. Write down the exact UTC time of the mistake (database clock: `select clock_timestamp() at time zone 'UTC'`). Time zones are the classic cause of a wrong recovery: use UTC and an explicit `Z`.
2. Make sure the WAL that contains the mistake is archived (`kubectl cnpg status dblcluster -n dbl-data` shows the last archived WAL; a forced `pg_switch_wal()` on the primary helps).
3. Recover into a NEW cluster, never over the damaged one. Fields used (checked with `kubectl explain` first):
   `spec.bootstrap.recovery.source`, `database`, `owner`, `secret` (the application credentials Secret), `recoveryTarget.targetTime`; `spec.externalClusters[].plugin.name` and `parameters.barmanObjectName` and `serverName` (the archive's server name). Leave archiving off on the throwaway cluster, or give it a new `serverName`.
4. Verify against an independent record. In the lab: row count and md5 of the table against the ledger's acknowledgements up to the target (`scripts/gd3_verify.py`), plus a negative check that a fabricated acknowledgement fails.
5. Bring the data back selectively: `pg_dump -t orders` from the recovered cluster and load it into the live one; then delete the recovered cluster.

**What GD3 measured.** Target one second before the drop; recovery healthy in 99 s (single instance, 39 MB database), first query after 101 s; 189 rows, 0 lost, 0 holes, md5 match; the 10 rows acknowledged in the last second before the drop are excluded by the target, by design; data back in the live cluster in 2 s; cleanup 11 s; the live pods were untouched.

**Not shown.** Recovery time for a large database (the copy of a 500 GB base backup at 100 MB/s alone is about 83 minutes).

Script: `scripts/gd3.sh`. Prediction: `scenarios/GD3.md`. Evidence: `evidence/gd3/`.
