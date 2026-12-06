# Decision 07: anti-affinity

**Options.** `podAntiAffinityType` required or preferred, topology key `kubernetes.io/hostname`.

**Choice.** Required, with a toleration for the control-plane taint (`enablePodAntiAffinity: true`, `podAntiAffinityType: required`).

**Reason.** The three instances must be on three different nodes, otherwise a node loss can take two copies at once and the lab's failover tests mean nothing. With only two untainted workers, three required instances need the control-plane node, hence the toleration (finding F19); as a result one database instance (dblcluster-3 in the first placement) runs on the control-plane node.

**What happens when a node is lost.** With required anti-affinity there is no fourth node, so the replica of that node cannot be scheduled elsewhere and stays Pending until the node returns. Seen twice: in the InstanceDown drill (node cordoned and the pod deleted: the pod stayed Pending, the alert fired after 133 s) and in GD2 (the drained replica was Pending while the node was cordoned). I did not read the scheduler's message in those runs; the explanation (no other node satisfies the rule) is consistent with them, not proven by them. If the lost node held the primary, a replica is promoted (GD1: 36.9 s outage).

**What is given up.** Capacity: during a node loss the cluster runs with two instances and no spare. With `preferred` the pod would be rescheduled onto a node that already hosts an instance, restoring the instance count but putting two copies in one failure domain; it would also let the scheduler pile instances onto one node at start-up.

**Also noted.** The PodDisruptionBudgets: `dblcluster-primary` (0 disruptions allowed) blocked the eviction of the primary during a drain, and `dblcluster` allows 1 (GD2).

**Revisit when.** A fourth worker exists (then required anti-affinity can reschedule), or the cluster moves to real zones.
