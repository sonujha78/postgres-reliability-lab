# Decision 01: synchronous or asynchronous replication

**Options.** (a) Asynchronous streaming replication (the CloudNativePG default). (b) Synchronous replication with `minSyncReplicas` / `maxSyncReplicas` (the CRD text: undefined or 0 disables it; `minSyncReplicas` is the minimum number of standbys that must confirm, 0 lets writes complete when no standby is available). The cluster spec also has a `postgresql.synchronous` object, which was not explored.

**Choice.** Asynchronous. The measurement sheet allows "a stated number" of lost writes for asynchronous replication, and the lab measures that number instead of assuming zero.

**Reason.** A replica loss or a slow replica must not stop writes on a three-node laptop cluster, and the lab's goal is to measure, not to hide, the loss window.

**What was measured.** In GD1 (primary killed under the ledger and a write load) 0 of 969 acknowledged writes were lost, the replicas' lag at rest was 0 s, and the outage was 36.922 s. One run with zero lost rows does not prove that asynchronous replication never loses writes: after a crash, rows that had not yet reached a replica are the exposure. The metric `cnpg_pg_replication_lag` is only meaningful on replicas (finding F65).

**What is given up.** A guarantee. With asynchronous replication an acknowledged write can be lost if the primary dies before a replica has it.

**Not measured.** The write-latency cost of synchronous replication (it was not run). This is the first thing to test before changing the choice.

**Revisit when.** The business answer to "how many seconds of acknowledged writes may we lose" becomes zero.
