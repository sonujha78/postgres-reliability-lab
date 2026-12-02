# GD4 prediction: the backup store disappears
Fault: stop the object store for 15 minutes while writes continue.
- The database keeps serving. No write errors.
- Unarchived WAL piles up on the primary disk. Growth depends on write rate; guess a few segments per minute under pgbench load.
- The WAL archiving alert fires within 5 min of the outage.
- After the store returns, the archive catches up by itself within a few minutes.
- Would surprise me: writes blocking, or the archive not recovering without manual action.
