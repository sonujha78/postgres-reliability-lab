# Prediction: alert drills 1 and 2 (written before any fault)

## DblPostgresInstanceDown (severity page)
Fault: cordon the node of one replica, delete that replica pod, so it stays Pending.
- The alert fires 70 to 180 s after the fault (for: 60 s plus scrape and rule-evaluation delay).
- It is routed to receiver dbl-page.
- After uncordon the pod returns, the cluster is healthy again within 3 minutes, and the alert disappears within 2 more minutes.
- Would surprise me: no alert within 420 s, routing to dbl-ticket, or the database refusing writes (a replica loss must not stop writes).

## DblPostgresReplicationLag (severity ticket)
Fault: pause WAL replay on one replica while the primary takes writes.
- The lag metric of that replica climbs above 30 s within about 45 s of the pause. How CNPG computes this metric is not verified; the drill prints the value.
- The alert fires 100 to 200 s after the pause (the metric must pass 30 s, then for: 60 s, then evaluation delay).
- It is routed to receiver dbl-ticket.
- After resume the lag returns to 0 and the alert disappears within 2 minutes.
- Would surprise me: the lag metric staying at 0 while replay is paused (then the rule does not measure what I think).

The other four alerts are fired in the next step.
