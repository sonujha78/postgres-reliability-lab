# Runbook GD1: the primary is down

**Alert.** DblPostgresInstanceDown (page), when fewer than 3 healthy instances are scraped for 1 minute. Note that a normal failover (about 37 s here) is shorter than that window and does not alert (F88).

**Order of checks: stop the bleeding before looking for the root cause.**
1. Cluster state and who is primary:
   `kubectl --context kind-dbl-cluster -n dbl-data get cluster dblcluster -o jsonpath='{.status.currentPrimary} {.status.targetPrimary} {.status.phase}'`
   and `kubectl cnpg status dblcluster -n dbl-data`. `targetPrimary` different from `currentPrimary` means a promotion is in progress.
2. Health gate: `./scripts/check-healthy.sh` (1 primary, 2 streaming replicas, all ready).
3. Where the application connects: `kubectl -n dbl-data get endpoints dblcluster-rw`, which must point to the new primary once the role label has moved.
4. Recent events: `kubectl -n dbl-data get events --sort-by=.lastTimestamp` (a standard command, not part of the drill).

**Actions.** None manual in the measured case: the operator promoted the most advanced replica and recreated the old primary as a replica. Do not delete pods or volumes by hand while a promotion is in progress. If the cluster stays unhealthy, read the operator log in `dbl-cnpg-system` before touching anything.

**What GD1 measured.** New primary dblcluster-2; the operator set `targetPrimary` 1.3 s after the fault and `currentPrimary` 37.1 s after it; write outage 36.922 s; healthy 3 of 3 after 82 s; 0 of 969 acknowledged writes lost (asynchronous replication, one run); the old primary rejoined as a replica with no manual work (timeline 1 to 2). Swap was full during this run (F87).

**Not shown.** A crash of the node itself; behaviour under synchronous replication; more than one run.

Script: `scripts/gd1.sh`. Prediction: `scenarios/GD1.md`. Evidence: `evidence/gd1/`.
