# Runbook GD2: planned maintenance of the primary's node

**Goal.** Move the primary off a node before draining it, instead of letting the node's loss do it.

**Steps (as run).**
1. `./scripts/check-healthy.sh`. Note the PDBs: `kubectl -n dbl-data get pdb`; `dblcluster-primary` allows 0 disruptions, which is what stops the eviction of the primary.
2. Drain only the database pods, so the monitoring pods are not evicted:
   `kubectl drain NODE --ignore-daemonsets --delete-emptydir-data --pod-selector=cnpg.io/cluster=dblcluster --timeout=300s`
   The eviction of the primary is refused by the PDB, the drain waits.
3. Controlled switchover while the drain waits:
   `kubectl cnpg promote dblcluster dblcluster-N -n dbl-data` (the replica to become primary).
4. The drain then finishes. While the node is cordoned the drained replica stays Pending (required anti-affinity, decision 07). Uncordon: `kubectl uncordon NODE`, and wait for `./scripts/check-healthy.sh`.

**What GD2 measured.** The PDB did block the eviction of the primary; switchover took about 28 s from the command to a new primary; write gap 28.568 s (predicted 2 to 8 s, target 10 s: both missed), still shorter than the crash in GD1 (36.9 s); 0 of 695 acknowledged writes lost. Another planned operation, an in-place rolling restart with `kubectl cnpg restart`, had a 13.885 s gap.

**Never** drain without `--pod-selector` on this cluster while experimenting: the drain output shows that pooler pods are matched by the same label and are evicted too.

Script: `scripts/gd2.sh`. Prediction: `scenarios/GD2.md`. Evidence: `evidence/gd2/`.
