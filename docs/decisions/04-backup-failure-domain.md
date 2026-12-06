# Decision 04: failure domain of the backups

**The honest statement.** The object store runs in the same kind cluster as the database, on the same laptop and the same disk, as a single replica with a local-path volume, and is reached with its root credentials. This is **not** disaster recovery. It is enough to prove that backup, WAL archiving, point-in-time recovery and rebuild work.

**What it does survive.** GD8 deleted the database namespace; the store lives in its own namespace (`dbl-objstore`) and was untouched (8 base and 134 WAL objects before and after). It also survived 15 minutes of being stopped (GD4), with the archive catching up by itself.

**What it does not survive.** Loss of the laptop, its disk, the kind cluster, or an operator mistake in the store's namespace.

**What a real setup would change.**
- Put the store in another failure domain: another cloud account or provider and another region, not on the database's storage.
- Turn on object versioning and object lock (immutability) and a retention that the application's credentials cannot shorten.
- Use least-privilege credentials for the writer, separate from the administrator's, and rotate them; encrypt backups (a stretch goal here).
- Alert on the store itself and on the age of the last verified restore, not only on the age of the last backup.
- Run a scheduled restore test that reports pass or fail (a stretch goal here) and keep a copy in a second region.
- Demonstrate retention: it is configured (7 days) but its deletion was not shown in a lab that lives for days.

**What is given up here.** Credibility as DR, in exchange for a free and local lab.
