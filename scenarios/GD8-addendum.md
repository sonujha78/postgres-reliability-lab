# GD8 addendum: how I will count (written before the drill; scenarios/GD8.md stays valid)
Fault: delete the namespace dbl-data. It holds the cluster, its volumes, the app credentials secret, the pooler, the PodMonitor and the NodePort services.
The object store lives in dbl-objstore, monitoring and the alert rules in dbl-monitoring, the operator in dbl-cnpg-system, so those survive.
Clock: starts when the delete command is typed ("it is gone") and stops when the first acknowledged write after the rebuild is confirmed through the read-write endpoint (host port 25010).
"Gone" means the namespace object no longer exists. The rebuild recreates only what scripts already know (no step done by hand): namespace, app credentials from .dbl-state/app.env,
the ObjectStore resource, the Cluster recovery from the backup with archiving ON under a NEW server name, the NodePort services, the PodMonitor.
- Total time from "it is gone" to "writes accepted again": 6 to 12 minutes (measurement-sheet target 15 minutes or less). The 3 instance cluster took 6m23s to build the first time and a single recovered instance 99 s;
  I do not know whether the rebuild brings 3 instances before accepting writes: it accepts writes as soon as the first instance is healthy, the replicas follow.
- Data: everything acknowledged before the delete AND archived is recovered. Acknowledged writes that were only in the last, not yet archived, WAL segment are lost; the ledger counts them.
  I expect between 0 and about 300 lost acknowledged writes (a ledger at about 10 rows per second and a segment switch at least every checkpoint/archive_timeout; I do not know this cluster's archive_timeout).
  Before the delete the script forces a WAL switch and waits for the archive, only to make the run measurable; the lost-write count then is expected to be 0. A second, harsher variant (no switch) is not run.
- The ledger table and the orders-like data come back with the same fingerprint as the ledger file says up to the last archived row; the check is the same verify as GD3 (every acknowledged row present, no row that was never acknowledged, no holes).
- What may NOT come back: the role settings lock_timeout 3s and idle_in_transaction_session_timeout 10s set by ALTER ROLE in GD7 were made after the last base backup, but they are changes in the WAL after it, so I expect them to come back through WAL replay. Not sure; the script prints them.
- The alert rules and the dashboard survive (other namespaces); the PodMonitor does not and is re-applied, so the instance-down alert may fire during the rebuild.
- The new cluster archives under server name dblcluster2; the old archive dblcluster stays untouched as evidence. Backups of the new server do not exist until the first base backup, which the rebuild takes (one on demand) and waits for.
