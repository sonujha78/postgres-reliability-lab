# GD5 addendum prediction (written before the fault; scenarios/GD5.md stays valid)
Context: kubelet reports no volume stats here (F20), and the local-path volume does not enforce its 2Gi request. The disk alert is a proxy:
(database sizes + WAL size) / PVC request. Filling the primary to 90 percent of 2Gi would also fill the replicas and the archive on a host disk
shared with other things, so this drill lowers the rule's threshold from 0.85 to 0.40 as a DRILL value (same expression, same routing, announced by
apply-rules.sh) and fills with a junk table in batches of about 42 MB.
- Starting proxy ratio 0.12 to 0.20 (read from Prometheus).
- DblPostgresDiskUsageHigh becomes visible 360 to 660 s after the fill starts (crossing 0.40 takes about 5 minutes of batches, then for: 2m, scrape and evaluation delay).
- It is the first alert to fire. DblPostgresWalArchivingFailing may fire as a side effect (its "more than 2 segments waiting" branch) if the archiver lags behind the junk WAL; I do not know whether it will.
- Ledger: 0 lost acknowledged writes and no gap above 3 s.
- Resize: a patch of the claim to 3Gi is refused by the API (storage class allowVolumeExpansion is unset) and the claim stays 2Gi.
- Cleanup: after DROP TABLE the proxy ratio is under 0.40 within 180 s, and the alert is gone within 420 s of the drop.
- Host disk use during the drill stays under 5 GB.
- Cannot be shown: what Postgres does when a volume is really full. The claim is not a real limit here and the host disk is shared, so this is documented as a limit and not tested.
