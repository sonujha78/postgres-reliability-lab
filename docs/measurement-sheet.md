# Measurement sheet

Targets were written before the first game day (`scenarios/measurement-targets.md`) and are kept even where they were missed. Every number below comes from a file under `evidence/` produced by a real run. All runs are single runs on a laptop; GD1 and GD2 ran while swap was full (finding F87).

## The eight required metrics

| Metric | How it is measured | Target | Measured | Verdict | Evidence |
|---|---|---|---|---|---|
| Unplanned failover, writes stop to writes resume | ledger timestamps, GD1 | 30 s or less | 36.922 s | MISS | `evidence/gd1/analysis.json`, `evidence/gd1/result.json` |
| Planned switchover write gap | ledger timestamps, GD2 | 10 s or less | 28.568 s | MISS | `evidence/gd2/result.json` |
| Lost acknowledged writes | ledger versus table, GD1 | 0 if synchronous, a stated number if asynchronous | 0 of 969 (asynchronous) | within the stated number; one run, not a guarantee | `evidence/gd1/ledger-compare.json` |
| Point-in-time recovery time, lab dataset | wall clock, GD3 | 10 min or less | 99 s (apply to a healthy single-instance cluster; first query 101 s) | HIT | `evidence/gd3/result.json` |
| Total-loss rebuild time | wall clock, GD8 | 15 min or less | NOT MEASURED AS WRITTEN (see below) | NOT MEASURED AS WRITTEN | `evidence/gd8/` |
| Time for the WAL alert to fire after the store goes down | Alertmanager, GD4 | 5 min or less | 262 s | HIT | `evidence/gd4/result.json` |
| Errors at 400 clients, direct versus pooled | `pgbench` and `scripts/storm.py`, GD6 | pooled: 0 errors | pooled 400 of 400 connected, 0 errors; direct 95 of 400 connected, 305 failed | HIT | `evidence/gd6/result.json` |
| Age of last successful backup | metric, alert threshold | alert above 26 h for a daily backup | rule threshold 93600 s. Natural firing: pending 2026-12-03T12:32:47Z, firing 12:37:47Z, last firing sample 2026-12-04T05:35:47Z. Drill with a 600 s threshold fired after 349 s | HIT, with caveats | `evidence/phase-4/schedule-outcome.json`, `evidence/phase-4/drill-DblPostgresBackupTooOld.json` |

## Why the total-loss rebuild has no single number

The pre-registered clock ran from the delete command to the first acknowledged write. Deleting the namespace needed more than five minutes (the first drill script gave up waiting after 300 s and did not start the rebuild), and the rebuild was started later, after an investigation. The delete-to-first-write figure that can be computed (1429 s) is mostly waiting and is NOT an RTO. What was measured, from the start of the rebuild script:

| Step | Seconds | Prediction |
|---|---|---|
| rebuild script finished applying | 5.4 | |
| first acknowledged write after the loss | 76.1 | 300 to 540 (MISS, faster) |
| 3 of 3 instances healthy, 2 streaming | 138.4 | 420 to 780 (MISS, faster) |
| first base backup of the new archive completed | 179.7 | within 300 s of healthy (HIT, 41 s) |

The ledger was acknowledged until about 185 s after the delete command (consistent with the 180 s default `smartShutdownTimeout`), and 0 acknowledged writes were lost: a clean-shutdown result. A crash variant was not run.

## Other measurements

| What | Value | Where |
|---|---|---|
| First 3-instance cluster, create to healthy | 6 min 23 s | `evidence/phase-2/create-db.txt` |
| Replica killed under the ledger: noticed by the health gate / back and streaming | 2 s / 15 s, 0 lost, no gap | `evidence/phase-2/gate-test.txt` |
| Rolling update that added the backup plugin | 444 s, write gap 76.869 s, 0 lost | `evidence/phase-3/ledger-enable-backups.json` |
| Restore of the latest backup into a throwaway single instance | 52 s, ledger fingerprint identical | `evidence/phase-3/restore-dblrestore-result.json` |
| In-place rolling restart (`kubectl cnpg restart`) | about 248 s, write gap 13.885 s, 0 lost | `evidence/phase-5/ledger-limits-restart.json` |
| GD1 healthy again (3 of 3, 2 streaming) after the fault | 82 s | `evidence/gd1/result.json` |
| GD1 operator timing | `targetPrimary` changed 1.3 s, `currentPrimary` 37.1 s after the fault | `evidence/gd1/analysis.json` |
| GD3 replicas saw the drop | after 0.2 s | `evidence/gd3/result.json` |
| GD4 unarchived WAL backlog | 0 to 12 segments, 0.79 per minute at a throttled 300 tps; archive caught up 143 s after the store returned | `evidence/gd4/result.json` |
| GD6 pooled run | 2080 tps, p95 27.68 ms, p99 82.47 ms (400 clients) | `evidence/gd6/storm-pooled.json` |
| GD6 calm direct run, 20 clients | p95 2.72 ms | `evidence/gd6/calm-direct.json` |
| GD6 direct storm | p95 94.09 ms, only for the 95 clients that connected | `evidence/gd6/storm-direct.json` |
| GD7 before the timeouts | migration waited 12.0 s; probe of the migrated table capped at 8002 ms; unrelated table 2 ms | `evidence/gd7/result.json` |
| GD7 after the timeouts | migration failed after 3.01 s; slowest probe 2509 ms | `evidence/gd7/result.json` |

## Alerts, each fired once on purpose

| Alert | Time to fire | Routed to | Evidence |
|---|---|---|---|
| DblPostgresInstanceDown | 133 s | dbl-page | `evidence/phase-4/drill-DblPostgresInstanceDown.json` |
| DblPostgresReplicationLag | 174 s | dbl-ticket | `evidence/phase-4/drill-DblPostgresReplicationLag.json` |
| DblPostgresWalArchivingFailing | 262 s (GD4) | dbl-page (the rule is severity page) | `evidence/gd4/` |
| DblPostgresBackupTooOld | 349 s with a 600 s drill threshold | dbl-ticket | `evidence/phase-4/drill-DblPostgresBackupTooOld.json` |
| DblPostgresConnectionsNearLimit | 171 s (GD6) | dbl-ticket | `evidence/gd6/` |
| DblPostgresDiskUsageHigh | 147 s on the primary with a 0.40 drill threshold (GD5); proxy metric; the alert's clean-up was not proven | dbl-page | `evidence/gd5/` |
