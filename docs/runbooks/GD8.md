# Runbook GD8: total loss of the database namespace

**Situation.** The namespace `dbl-data` is gone, with the cluster, its volumes, the application credentials Secret, the pooler, the PodMonitor and the NodePort services. Still alive: the object store (`dbl-objstore`), the operator and the plugin (`dbl-cnpg-system`), cert-manager, monitoring and the alert rules (`dbl-monitoring`).

**First.** Wait for the namespace to be really gone (`kubectl get ns dbl-data`); deleting it took more than 5 minutes here (F112). Check that the object store is running and the old archive is there: `./scripts/objstore-ls.sh dblcluster/` (base objects under `base/`, WAL under `wals/`).

**Rebuild.** `./scripts/rebuild-from-backup.sh dblcluster dblcluster2`. It refuses if the new server name equals the old one, if the cluster still exists, if the credentials in `.dbl-state/` are missing, or if the store is down. It recreates, in order: the namespace, the LimitRange, the application Secret, the backup Secret, the ObjectStore, the Cluster as a recovery from server `dblcluster` that archives under `dblcluster2`, the pooler, the NodePort services (it waits for the operator to create the source services), and the PodMonitor. It then runs `./scripts/check-healthy.sh`; a first base backup of the new archive is taken from the ScheduledBackup.

**Anything that lived only in the deleted namespace must be recreatable by script.** Here that was only the generated credentials, and they are kept in `.dbl-state/` (outside the cluster, outside Git). Without that directory the rebuild refuses.

**What GD8 measured.** From the start of the rebuild: first acknowledged write after 76.1 s, 3 of 3 healthy after 138.4 s, first base backup of the new archive after 179.7 s; 0 lost acknowledged writes; the role settings (`lock_timeout`, `idle_in_transaction_session_timeout`) came back through WAL replay; the old archive was untouched (8 base and 134 WAL objects); every container had a memory limit again.

**Not shown.** The total from the delete command (not measurable as run, F112). The 0 lost writes come from a clean shutdown (the ledger was acknowledged for about 185 s after the delete); a crash that kills the pods before the last WAL is archived was not run.

Scripts: `scripts/gd8.sh` (fault), `scripts/gd8-recover.sh` (rebuild and measurement), `scripts/rebuild-from-backup.sh`. Predictions: `scenarios/GD8.md`, `GD8-addendum.md`, `GD8-recovery.md`. Evidence: `evidence/gd8/`.
