# GD2 prediction: planned maintenance
Fault: drain the node hosting the primary, then a controlled switchover.
- Planned move is faster and cleaner than the crash: write gap 2 to 8 s, zero lost acknowledged writes.
- PodDisruptionBudget: I expect it to block eviction of the primary pod until a switchover moves the primary. Hypothesis only; I will read the real PDBs with kubectl before the drill.
- Would surprise me: any lost acknowledged write, or a gap longer than GD1.
