# GD5 addendum 2: prediction for run 2 (written before the fault)
Run 1 (evidence/gd5-run1-invalid) was invalid: my safety cap ended the fill before the alert's 2 minutes could pass. This prediction USES what run 1 showed
(the proxy starts near 0.34 because pg_wal is about 650 MB of the 2Gi request), so it is not a blind prediction. The run-1 predictions in
scenarios/GD5-addendum.md stay as they are and their misses stay in the log.
Drill threshold: 0.40 instead of 0.85 (same expression, same routing, announced by apply-rules.sh). Fill: 100000 rows of junk every 10 to 14 s.
Change in the script: at the ratio cap (0.60) the fill PAUSES and the script keeps watching for up to 480 s.
- Starting proxy ratio 0.30 to 0.38.
- The ratio crosses 0.40 within about 60 s of the fill (run 1 showed about 42 to 70 s, with scrape delay).
- DblPostgresDiskUsageHigh becomes visible 180 to 330 s after the fill starts (crossing, then for: 2m, then scrape and evaluation delay).
- It is the first alert; DblPostgresWalArchivingFailing does not fire (the object store is up).
- Ledger: 0 lost acknowledged writes, no gap above 3 s.
- After DROP TABLE the ratio is under 0.40 within 180 s and the alert is gone within 420 s of the drop.
- Resize is refused again and the claim stays 2Gi. Host disk use stays under 5 GB.
- Not shown: what Postgres does on a really full volume. The claim is not a limit here and the host disk is shared, documented as a limit.
