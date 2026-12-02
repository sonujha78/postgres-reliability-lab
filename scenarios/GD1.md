# GD1 prediction: the primary dies mid-write
Fault: delete the primary pod with grace period 0 while the ledger and a pgbench write load run.
- New primary: the replica with the most advanced received LSN. My guess is dblcluster-2.
- Write gap (ledger timestamps): 10 to 25 s. Target 30 s or less.
- Lost acknowledged writes: asynchronous replication, so a small non-zero number is possible. Guess 0 to 20 rows at about 10 inserts per second.
- Old primary: rejoins as a replica with no manual action (pg_rewind or re-clone by the operator), within about 2 minutes.
- Would surprise me: a gap above 60 s, or the old primary needing manual repair.
