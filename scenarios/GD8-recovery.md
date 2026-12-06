# GD8 part 2: prediction for the rebuild (written before it runs)
Context: GD8 part 1 delivered the fault (delete of dbl-data at 2026-12-06T04:26:56Z) but the script stopped waiting after 300 s; the namespace needed more than 5 minutes to disappear
and the rebuild started much later, after my investigation. The pre-registered total from the delete command (360 to 720 s, target 900 s) is therefore NOT measurable as written.
Part 2 measures from the START OF THE REBUILD SCRIPT. The rebuild script has never run for real before; a failure of it is a result too.
- The script exits 0 with no manual step (recreates the namespace, LimitRange, secrets, ObjectStore, the Cluster as a recovery from server dblcluster archiving under dblcluster2, the pooler, NodePort services, PodMonitor).
- First acknowledged write by the ledger (which is started before the rebuild and retries): 300 to 540 s after the start of the rebuild.
- Cluster healthy with 3 of 3 instances and 2 streaming: 420 to 780 s (the first 3-instance cluster took 383 s; a single-instance recovery took 99 s).
- A first base backup of the new archive exists within 300 s after the cluster is healthy.
- Lost acknowledged writes: between 0 and 50. I do not know whether the instance manager archives the last WAL on a clean shutdown; the candidates are the rows after the forced switch (04:26:53Z), which are the ones acknowledged between 04:26:53Z and 04:30:01Z.
- Every lost row is a contiguous tail of the ledger and later than the forced switch.
- The role settings (lock_timeout 3s, idle_in_transaction_session_timeout 10s) come back through WAL replay.
- The old archive (8 base, 134 WAL objects) is untouched. Every container has a memory limit again (the LimitRange is applied first). The new namespace is a new object (created after the fault).
- DblPostgresInstanceDown stays active during the rebuild and resolves after the PodMonitor and the cluster are back.
