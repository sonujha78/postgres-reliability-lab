# Postgres Reliability Lab

**Backups, failover and recovery you can prove: PostgreSQL on Kubernetes (kind + CloudNativePG) on one laptop, with a budget of zero.**

> Rule of the lab: no claim without evidence. "Failover works" is not a result. A timestamped file in `evidence/` that shows the number is a result.

Role: Platform / SRE engineer. Machine: one Ubuntu laptop (14 GB RAM, about 7 to 8 GB free while the lab runs). Everything is free and local. Licence: MIT.

## Contents

1. [Why this project exists](#1-why-this-project-exists)
2. [Results at a glance](#2-results-at-a-glance)
3. [Architecture](#3-architecture)
4. [The stack and its versions](#4-the-stack-and-its-versions)
5. [Conventions: naming, ports, time, secrets](#5-conventions-naming-ports-time-secrets)
6. [The canary ledger](#6-the-canary-ledger)
7. [Build log, step by step](#7-build-log-step-by-step)
8. [The eight game days](#8-the-eight-game-days)
9. [The six alerts](#9-the-six-alerts)
10. [Guards and gates, and how each was proven](#10-guards-and-gates-and-how-each-was-proven)
11. [Findings: bugs, surprises and wrong predictions](#11-findings-bugs-surprises-and-wrong-predictions)
12. [Known gaps](#12-known-gaps)
13. [Decision records](#13-decision-records)
14. [Interview map](#14-interview-map)
15. [Repository layout and how to reproduce](#15-repository-layout-and-how-to-reproduce)
16. [Stretch goals not done](#16-stretch-goals-not-done)
17. [Cleanup](#17-cleanup)

## 1. Why this project exists

The brief behind this lab is a story. At 02:07 the pager rings: the orders database primary is down. A replica exists, so it should take over. Nobody has ever tested that. At 14:07 the next day a developer runs `DROP TABLE orders` in the wrong terminal. Someone asks: "When was the last good backup, and have we ever restored one?"

Three questions that nobody on that team can answer today:

1. How many seconds does a failover really take, and how many writes are lost?
2. Can we recover to one minute before a human mistake, and how long does it take?
3. Which alert would have told us that the backups had silently stopped last week?

**Purpose.** This repository answers those questions with measurements instead of opinions. It runs PostgreSQL on Kubernetes the way production teams do (an operator, replicas, continuous WAL archiving, a connection pooler, monitoring and alerts) and then breaks it eight different ways, measuring failover time, data lost and restore time.

**Why it was built.** It is a DevOps / SRE interview and portfolio project. A Helm chart that installs a database proves very little. What is worth showing is practised operations: a written prediction before every fault, a measurement after it, a scorecard that keeps the misses, and runbooks that come from what actually happened.

**How it works (the method).**

1. Write a prediction for a game day and commit and push it (`scenarios/`, one file per prediction). A script refuses to run the drill until that commit exists.
2. Run the fault against the real cluster. Dry runs are never accepted as proof.
3. Measure with the canary ledger (section 6) and with Prometheus and Alertmanager.
4. Print a scorecard (HIT or MISS for every sentence of the prediction) and save the evidence under `evidence/`.
5. Every gate or check is also shown failing once on purpose, otherwise it is not trusted.
6. Whatever goes wrong (a bug, a surprise, a result different from the prediction) is written to `docs/build-log.md` as a finding, not hidden.

**What this is not.** It is not production disaster recovery: the object store runs on the same laptop as the database (decision record 04). Numbers are from single runs on a loaded laptop, not benchmarks.

## 2. Results at a glance

The full sheet with caveats is in [docs/measurement-sheet.md](docs/measurement-sheet.md). Targets were written before the first game day (`scenarios/measurement-targets.md`) and are kept even where they were missed.

| Metric | Target | Measured | Verdict |
|---|---|---|---|
| Unplanned failover, writes stop to writes resume (GD1) | 30 s or less | **36.922 s** (one run) | **MISS** |
| Planned switchover write gap (GD2) | 10 s or less | **28.568 s** (one run) | **MISS** |
| Lost acknowledged writes, primary killed (GD1) | 0 if synchronous, a stated number if asynchronous | **0 of 969** acknowledged rows (asynchronous replication, one run) | within the stated number, not a guarantee |
| Point-in-time recovery time, lab dataset (GD3) | 10 min or less | **99 s** (single-instance recovery, 39 MB database) | HIT |
| Total-loss rebuild time (GD8) | 15 min or less | **not measured as written**. Measured parts: rebuild start to first acknowledged write 76.1 s, to 3 of 3 healthy 138.4 s, to first base backup 179.7 s. Deleting the namespace itself took more than 5 minutes | **NOT MEASURED AS WRITTEN** |
| WAL alert fires after the store goes down (GD4) | 5 min or less | **262 s** | HIT |
| Errors at 400 clients, direct versus pooled (GD6) | pooled: 0 errors | pooled **400 of 400 connected, 0 errors**; direct **95 of 400 connected, 305 failed** | HIT |
| Age of the last successful backup | alert above 26 h for a daily backup | rule threshold 93600 s; natural firing observed (pending 2026-12-03T12:32:47Z, firing 12:37:47Z); a drill with a 600 s threshold fired after 349 s | HIT, with caveats |

Also measured: first 3-instance cluster created in 6 min 23 s; restore of the latest backup into a throwaway single instance 52 s; adding the backup plugin rolled the cluster in 444 s with a 76.869 s write gap; an in-place rolling restart (`kubectl cnpg restart`) took about 248 s with a 13.885 s write gap. Every run had 0 lost acknowledged writes except where stated otherwise.

**How to read the verdicts.** HIT or MISS is a comparison with a prediction or a target that was written before the run. A MISS is kept. Three results deserve extra care: the failover and switchover gaps were measured while the host was swapping (finding F87), and the GD8 total could not be taken from the delete command (finding F112).

## 3. Architecture

### 3.1 Components and namespaces

```mermaid
flowchart LR
  subgraph HOST["Ubuntu laptop (host)"]
    LED["canary ledger (Python)"]
    PGB["pgbench and storm.py"]
    SCR["scripts: context guard, gates, drills"]
  end
  subgraph KIND["kind cluster dbl-cluster: 1 control plane and 2 workers"]
    subgraph DATA["namespace dbl-data"]
      P["dblcluster-1 primary"]
      R2["dblcluster-2 replica"]
      R3["dblcluster-3 replica"]
      POOL["Pooler dblcluster-pooler-rw: PgBouncer 1.26.1, transaction mode, 2 pods"]
      PM["PodMonitor dbl-cnpg"]
      NP["NodePort services rw, ro, pooler"]
    end
    subgraph OBJ["namespace dbl-objstore"]
      S3["pgsty/silo S3 API, bucket dblbackups"]
    end
    subgraph OP["namespace dbl-cnpg-system"]
      OPR["CloudNativePG operator 1.30.2"]
      BPL["Barman Cloud plugin v0.16.0"]
    end
    subgraph CM["namespace dbl-cert-manager"]
      CMG["cert-manager v1.21.3"]
    end
    subgraph MON["namespace dbl-monitoring"]
      PRO["Prometheus"]
      RUL["PrometheusRule: 6 alerts"]
      AM["Alertmanager: page and ticket receivers"]
      GRA["Grafana dashboard"]
    end
  end
  LED -->|"host port 25010 rw"| NP
  PGB -->|"25010 direct or 25012 pooled"| NP
  NP --> P
  POOL --> P
  P -->|"streaming replication"| R2
  P -->|"streaming replication"| R3
  P -->|"WAL archive and base backup via plugin sidecar"| S3
  OPR -->|"manages"| P
  OPR <-->|"mTLS"| BPL
  CMG -.->|"certificates"| BPL
  PRO -->|"scrape port 9187 via PodMonitor"| P
  PRO --> RUL
  RUL --> AM
  GRA --> PRO
  SCR -->|"kubectl, always with the lab context"| KIND
```

The object store, the monitoring stack, the alert rules and the operator are deliberately **not** in `dbl-data`, so that deleting the database namespace (GD8) leaves them alive.

### 3.2 Backup and point-in-time recovery

```mermaid
flowchart TB
  W["writes: ledger and pgbench"] --> PRI["primary: WAL"]
  PRI -->|"archive via plugin sidecar"| WAL["bucket dblbackups: dblcluster/wals/"]
  SB["ScheduledBackup dbl-daily, 02:00 UTC"] --> BK["Backup, method plugin"]
  BK --> BASE["bucket dblbackups: dblcluster/base/"]
  subgraph RESTORE["recovery always goes into a NEW cluster"]
    REC["bootstrap.recovery with externalClusters.plugin, serverName dblcluster, optional targetTime"]
  end
  BASE --> REC
  WAL --> REC
  REC --> NEW["new cluster: archiving OFF, or a new serverName such as dblcluster2"]
```

### 3.3 What happens when the primary pod is killed (as measured in GD1)

```mermaid
sequenceDiagram
  participant L as Ledger on the host
  participant O as CNPG operator
  participant P1 as dblcluster-1 primary
  participant P2 as dblcluster-2 replica
  participant S as Service dblcluster-rw
  L->>P1: INSERT and COMMIT, acknowledged after the commit
  Note over P1: pod force-deleted with grace period 0
  O->>O: targetPrimary changes, 1.3 s after the fault
  O->>P2: promote
  P2-->>O: now primary, currentPrimary changes 37.1 s after the fault
  O->>S: role label cnpg.io/instanceRole=primary moves to dblcluster-2
  L->>S: reconnect succeeds, first acknowledgement after a 36.9 s gap
  O->>P1: pod recreated, rejoins as a replica, timeline 1 to 2
```

### 3.4 How every game day is gated

```mermaid
flowchart LR
  A["write the prediction in scenarios/"] --> B["commit and push"]
  B --> C{"require-prediction.sh"}
  C -->|"not committed or not pushed"| X["REFUSE"]
  C -->|"committed and pushed"| D["preflight: right kube context, cluster healthy, 6 rules loaded and inactive, no active alert, sleep inhibitor held"]
  D --> E["fault"]
  E --> F["measure: ledger, Prometheus, Alertmanager, suspend counter"]
  F --> G["scorecard HIT or MISS and evidence under evidence/"]
```

## 4. The stack and its versions

| Piece | What it does | Version used |
|---|---|---|
| kind | local Kubernetes, 1 control plane and 2 workers (3 nodes so a drain or a kill moves the primary) | kind 0.30.0, node image kindest/node v1.34.0 |
| CloudNativePG (CNPG) | operator: replication, failover, backups, recovery | operator 1.30.2 (Helm chart 0.29.2), `kubectl-cnpg` 1.30.2 |
| PostgreSQL cluster | 3 instances, 1 primary and 2 streaming replicas, asynchronous | PostgreSQL 18.7 (image `ghcr.io/cloudnative-pg/postgresql:18.7-system-trixie`) |
| Object store | S3-compatible store for base backups and WAL (replaces MinIO, see decision 00) | `pgsty/silo` RELEASE.2026-11-12T00-00-00Z, pinned by digest `sha256:c20d112390b9a9ce8c11b8af95ad35bcaa62f4759663c09c936cd8d2b511f329` |
| Barman Cloud plugin | continuous archiving and PITR for CNPG | chart 0.9.0, app v0.16.0 |
| cert-manager | certificates for the plugin (mTLS) | v1.21.3 |
| Pooler | PgBouncer in front of the primary | PgBouncer 1.26.1, transaction mode |
| kube-prometheus-stack | Prometheus, Alertmanager, Grafana | chart 94.4.0 (operator v0.95.2), Grafana 13.3.2 |
| Canary ledger | writer that turns "no data lost" into a number | Python 3.14.4, psycopg 3.3.9 |
| pgbench | load generator | 18.6 |
| Host tools | Docker 29.1.3, kubectl client v1.35.11, helm v4.3.2, jq 1.8.1 | |

Every container, including init containers injected by operators, has a memory limit (see finding F80 and the inventory gate in section 10).

## 5. Conventions: naming, ports, time, secrets

- **Naming.** Everything is prefixed `dbl-`: kind cluster `dbl-cluster` (kube context `kind-dbl-cluster`), namespace `dbl-data`, PostgreSQL cluster `dblcluster`, bucket `dblbackups`. Operator, cert-manager, monitoring and object store live in `dbl-cnpg-system`, `dbl-cert-manager`, `dbl-monitoring`, `dbl-objstore`.
- **Ports (host).** 25000 object-store console, 25001 S3 API, 25010 read-write, 25011 read-only, 25012 pooler. Temporary helpers use 25095 to 25099. All are bound to 127.0.0.1.
- **Time.** UTC everywhere. `kubectl cnpg status` prints local time; the lab's own scripts print UTC. The database timezone is `Etc/UTC` and its clock was within about 0.1 s of the host.
- **Secrets.** Generated by scripts into `.dbl-state/` (git-ignored) and loaded into Kubernetes Secrets. Never in Git, never in evidence files. See the scanner in section 10.
- **Safety.** Every script that touches Kubernetes checks that the kube context is `kind-dbl-cluster` and refuses otherwise.

## 6. The canary ledger

`ledger/ledger.py` inserts one row with an increasing sequence number about every 100 ms. **Only after the database confirms the commit** does it append `seq,utc` to a local file (fsynced). After any failure `ledger/compare.py` compares the file with the table:

- a number in the file but not in the table is a **lost acknowledged write**, the real RPO;
- a gap between consecutive acknowledgement timestamps is the **real write outage**, the real failover time.

Design points that were each tested in `scripts/test-ledger.sh` against a throwaway PostgreSQL container:

- a sequence number is never reused: if a commit's outcome is unknown the number is "burned" and logged in `err.log`;
- Test A kills and restarts the database under the writer: 0 lost, one gap seen;
- Test B deletes rows on purpose: `compare.py` must exit 1 and report exactly the deleted rows (it reported 5 of 5);
- Test C rejects every tenth row at COMMIT time with a deferred trigger: none of the rejected numbers may appear in the acknowledgement file, and none did.

The write gap in the game days comes from `scripts/gd_analyze.py`. Its first version looked only at the acknowledgements on either side of the fault timestamp and reported 0.104 s instead of 36.922 s; the numbers were recomputed from the saved files with the corrected method (finding F85).

## 7. Build log, step by step

The complete log, including every finding, is [docs/build-log.md](docs/build-log.md). This is the story in order.

### Phase 0: repository, tools and the first surprise
- Created the public repository with the MIT licence, a `.gitignore` for secrets, a `versions.env` that pins versions, a context guard (`scripts/lib.sh`), a staged-content secret scanner (`scripts/check-secrets.sh`) and a prediction gate (`scripts/require-prediction.sh`).
- **Finding F1/F2:** the MinIO client download returned HTTP 410 and `quay.io/minio/minio` has no manifest: the community edition is no longer distributed as binaries or images. Chosen replacement: `pgsty/silo` pinned by digest (decision record 00). **F3:** its server binary is `silo`, not `minio`; the client is bundled as `mcli`.

### Phase 1: foundation
- `scripts/up.sh` creates the 3-node kind cluster (with host port mappings) and the object store in its own namespace with a generated Secret and a bucket; `scripts/down.sh` removes only `dbl-` things.
- Gates proven by real runs: a memory gate refused when 64 GiB was demanded, the context guard refused while another cluster's context was selected, and `down.sh` left every other container and cluster exactly as it was (a before/after diff).

### Phase 2: the database
- Installed the CNPG operator pinned to chart 0.29.2 behind a version gate (operator tag and `kubectl-cnpg` must match).
- Created the 3-instance cluster with requests and limits, a 2 Gi volume per instance, no superuser access, a dedicated application user `dbl_app` with a generated password, required pod anti-affinity (this needs a toleration for the control-plane taint, F19) and `max_connections` 100. It took 6 min 23 s to become healthy.
- NodePort services copy the selector of the operator's own `-rw` and `-ro` services (`cnpg.io/instanceRole`), so the host-side ledger follows the primary without a per-pod port-forward (a port-forward dies with its pod and would distort the failover gap).
- `scripts/test-access.sh`: `rw` is the primary, `ro` is a replica, a write through `ro` is refused, the application user is not a superuser. `scripts/check-healthy.sh` (1 primary and 2 streaming replicas) was proven by killing a replica under the ledger: noticed after 2 s, back after 15 s, no lost write, no gap.

### Phase 3: backups
- cert-manager, then the Barman Cloud plugin behind a prerequisite gate (proven failing before cert-manager existed, failing with the webhook scaled to 0, passing when healthy).
- `ObjectStore` (7 day retention, gzip), `Cluster.spec.plugins` with WAL archiving, a `ScheduledBackup` at 02:00 UTC. The first backup completed in about 8 s; WAL files and a base backup appeared in the bucket. Adding the plugin rolled the cluster in 444 s with a 76.869 s write gap and 0 lost writes (F40: the primary was restarted in place).
- `scripts/restore-test.sh`: restores the latest backup into a NEW throwaway cluster (never in place), 52 s to healthy, identical ledger fingerprint (3808 rows, same md5), a fabricated acknowledgement was reported as lost, cleanup in 11 s.

### Phase 4: observability
- kube-prometheus-stack with default rules off (the lab writes its own), control-plane scrapes off, every container limited.
- Surprises: Grafana crash-looped (CPU throttled in 94 to 100 percent of periods, peak memory at 99.8 percent of its limit; F53 to F56); the config-reloader containers injected by the operator had no memory limit and were invisible to my render gate (F57, F59); a `verify` mode now inspects the real pods, init containers included, and was proven against a pod without limits.
- A hand-written PodMonitor (the cluster field `enablePodMonitor` is deprecated), six alert rules, Alertmanager routing (page and ticket), a Grafana dashboard whose panels are checked against Prometheus (a probe panel on a missing metric fails the check).
- Each alert was fired on purpose and routed (section 9).

### Phase 5: access path
- PgBouncer pooler (transaction mode, 2 pods), a NodePort for it on 25012, the ledger written through it twice: unchanged, and with prepared statements off. Both runs had 0 errors and 0 lost writes, which **falsified my prediction** that prepared statements would break (F84).
- Closing the limits gap: five containers injected by operators had no memory limit (F80/F81). A `LimitRange` in `dbl-data` fixed it; the inventory gate failed before and passes after, and `kubectl cnpg restart` recreated the database pods so the limit applied.

### Phase 6: the game days
Eight drills, each with a committed prediction, a real fault, a scorecard and evidence (section 8).

### Phase 7: handover
Seven decision records, a runbook per game day, the measurement sheet, this README, a cleanup script that removes only `dbl-` things, and a final audit that counts (never prints) every generated secret value in the tracked files and in the whole Git history.

## 8. The eight game days

Each row links to the runbook that came out of it. Predictions are in `scenarios/`, evidence in the matching directory under `evidence/` (for example `evidence/gd1/`).

| GD | Fault | What was measured | Runbook |
|---|---|---|---|
| 1 | primary pod deleted with grace period 0 under the ledger and a pgbench write load | new primary dblcluster-2 (as predicted); write gap **36.922 s** (predicted 10 to 25 s, target 30 s: both missed); **0 of 969** acknowledged rows lost; healthy 3 of 3 again after 82 s; old primary rejoined as a replica with no manual action (timeline 1 to 2); the operator changed `targetPrimary` 1.3 s after the fault and `currentPrimary` 37.1 s after it | [GD1](docs/runbooks/GD1.md) |
| 2 | drain the node of the primary (scoped to the database pods), then `kubectl cnpg promote` | the PodDisruptionBudget `dblcluster-primary` (0 disruptions allowed) blocked the eviction of the primary; switchover took about 28 s; write gap **28.568 s** (predicted 2 to 8 s, missed; faster than the crash, hit); 0 of 695 lost; the drained replica stayed Pending while the node was cordoned | [GD2](docs/runbooks/GD2.md) |
| 3 | `DROP TABLE orders`, recover to one second before | replicas showed the table gone after 0.2 s; recovery into a new cluster healthy in **99 s** (predicted 2 to 5 min, 10 min target met); 189 rows and md5 match the ledger up to the target, 0 lost, 0 holes; a tampered acknowledgement was caught; the table was loaded back into the live cluster in 2 s; the live pods were untouched | [GD3](docs/runbooks/GD3.md) |
| 4 | object store stopped for 15 minutes under writes | 0 lost, 0 write errors, 13191 acknowledgements; unarchived WAL grew from 0 to 12 segments (0.79 per minute at a throttled 300 tps); alert visible after **262 s**; archive caught up by itself 143 s after the store returned | [GD4](docs/runbooks/GD4.md) |
| 5 | disk pressure | resize of the claim to 3 Gi refused by the API (no volume expansion on this storage class); the disk alert fired (primary after 147 s at a drill threshold of 0.40). **The cleanup of the alert was not proven** (finding F100) and what Postgres does on a really full volume was **not tested** | [GD5](docs/runbooks/GD5.md) |
| 6 | 400 clients against `max_connections` 100 | direct: 95 of 400 connected, 305 failed, `pgbench` exits 1; pooled: 400 of 400, 0 errors, 2080 tps; canary on the direct endpoint 4 ok and 40 failed during the direct storm, 74 and 0 during the pooled one; the failing message is "remaining connection slots are reserved for roles with the SUPERUSER attribute" (3 slots are reserved); the near-limit alert fired after 171 s | [GD6](docs/runbooks/GD6.md) |
| 7 | idle transaction, blocked migration, queued readers | root blocker found with `pg_stat_activity` and `pg_blocking_pids`; before the fix the migration waited 12.0 s and a reader of the migrated table hit the 8 s cap, an unrelated table stayed at 2 ms; after `lock_timeout` 3 s and `idle_in_transaction_session_timeout` 10 s the migration failed after 3.01 s with "canceling statement due to lock timeout", the server ended the blocker, the slowest reader took 2509 ms; ledger untouched | [GD7](docs/runbooks/GD7.md) |
| 8 | delete the whole `dbl-data` namespace | namespace needed more than 5 minutes to disappear; the ledger kept being acknowledged for about 185 s after the delete (consistent with the 180 s default `smartShutdownTimeout`); rebuild from the object store with `scripts/rebuild-from-backup.sh`: first acknowledged write 76.1 s, healthy 3 of 3 138.4 s, first base backup of the new archive 179.7 s after the start of the rebuild; **0 lost** (a clean-shutdown result, not a crash result); role settings came back; the old archive was untouched | [GD8](docs/runbooks/GD8.md) |

Where the scorecards disagree with the predictions, the build log says so: GD1 and GD2 gaps, GD3 and GD8 faster than predicted, GD4 backlog rate lower than predicted, GD5 timing and cleanup, GD6 error message, and the pooler (F84).

## 9. The six alerts

Rules live in the `dbl-monitoring` namespace (`k8s/prometheusrule.yaml.tmpl`), so they survive a loss of `dbl-data`. Receivers are empty in this lab (`dbl-page`, `dbl-ticket`); the routing was verified by reading the receiver back from the Alertmanager API.

| Alert | Severity | Fires when | Fired on purpose |
|---|---|---|---|
| DblPostgresInstanceDown | page | fewer than 3 healthy scraped instances for 1 m | node cordoned and replica pod deleted: after 133 s, routed to dbl-page, resolved 92 s after the node came back |
| DblPostgresReplicationLag | ticket | a replica more than 30 s behind for 1 m | WAL replay paused on a replica while the primary took writes: after 174 s, dbl-ticket, resolved 60 s after resume |
| DblPostgresWalArchivingFailing | page | failed archives in the last 5 m, or more than 2 segments waiting, for 1 m | GD4: visible after 262 s |
| DblPostgresBackupTooOld | ticket | last backup older than 93600 s (26 h), or no backup metric, for 5 m | natural firing recorded; also a drill with a 600 s threshold (same expression, same routing): after 349 s, dbl-ticket, default restored |
| DblPostgresConnectionsNearLimit | ticket | backends above 80 percent of `max_connections` for 2 m | 85 idle connections: after 171 s, dbl-ticket, gone 19 s after release |
| DblPostgresDiskUsageHigh | page | (database size plus WAL size) divided by the volume request above 0.85 for 2 m. **A proxy**, because the kubelet publishes no volume statistics here | GD5 with a drill threshold of 0.40 |

Two warnings that come from the data: the failover and switchover gaps (36.9 s and 28.6 s) are shorter than the 1 m `for:` of the InstanceDown rule, so alerting never saw them (F88), and the WAL archiving alert briefly paged during the disk fill although the object store was up (F104).

## 10. Guards and gates, and how each was proven

A guard that has never been seen failing is only a hope. Each of these was made to fail on purpose.

| Guard | What it does | Shown failing by |
|---|---|---|
| Context guard (`lib.sh`) | every script refuses unless the kube context is `kind-dbl-cluster` | running it while another cluster's context was selected |
| Prediction gate (`require-prediction.sh`) | a drill refuses unless its prediction file is committed and pushed | missing file, untracked file, uncommitted change, committed but not pushed |
| Two-layer secret scanner (`check-secrets.sh`) | layer 1: key and token patterns in the staged diff; layer 2: every value from `.dbl-state/*.env` as a fixed string, which no marker can skip | a fake private key, the real password on a line carrying the skip marker (still blocked), a fake assignment |
| Memory gate (`up.sh`, `install-monitoring.sh`) | refuses below a minimum of available RAM | forcing 64 GiB |
| Free-disk gates (GD4, GD5, GD8) | refuse below a minimum of free host disk | forcing 999 GB |
| Healthy gate (`check-healthy.sh`) | 1 primary and 2 streaming replicas, all ready | a wrong expectation and a real replica kill |
| Plugin prerequisite gate | operator 1.26 or newer, cert-manager API ready | before cert-manager existed, and with its webhook scaled to 0 |
| Render and verify gates (`install-monitoring.sh`) | every container, init containers included, must have a memory limit; the operator must pass a non-zero config-reloader limit | values without limits, and a running pod without limits |
| Inventory gate (`limits-inventory.sh`) | the same, over all five `dbl-` namespaces | failed with 5 containers before the LimitRange, passes after |
| Schema gates | before a manifest is applied, `kubectl explain` must list the fields it uses | the guard refused a CRD description that was empty (F36) |
| Suspend guard (`suspend_guard.py`) | reads the host's suspended-time counter before and after a drill and marks the result INVALID if it moved | a start value 100 s earlier (logic test only; a real suspend was not forced) |
| Confirmation and scope gates | GD8 needs `DBL_GD8_CONFIRM=delete-dbl-data`; recovery names must start with `dbl` and may never equal the live cluster | running without the variable, with the live name, with a bad name |
| Ledger compare | exit 1 when an acknowledged row is missing | deleting rows on purpose, and a fabricated acknowledgement in the restore and GD3 checks |
| Panel-data gate (Grafana) | every dashboard panel's query must return series | a probe panel on a metric that does not exist |
| Documentation link check (`check-doc-links.py`) | every repository path named in the Markdown files must exist | a probe file naming a path that does not exist |

Caveat of the scanner: the skip marker also skips any line that merely mentions the marker word, but only for layer 1 (F45).

## 11. Findings: bugs, surprises and wrong predictions

The authoritative list is `docs/build-log.md`; these are the ones that matter most. "Mine" marks mistakes made by the author of the lab.

| ID | Finding |
|---|---|
| F1, F2, F3 | MinIO binaries and images are gone; the replacement's server binary has a different name (my guess was wrong). |
| F13, F20, F61 | The default storage class (local-path) has no volume expansion, and the kubelet publishes no volume statistics for these volumes, so the disk alert is a proxy. |
| F19 | The control-plane node is tainted and only two untainted workers exist; three instances with required anti-affinity need a toleration, so one instance runs on the control-plane node. |
| F40 | Adding the backup plugin rolled the cluster and restarted the primary in place: a 76.869 s write gap. |
| F50, F7 | `grep ... \| cut \|\| echo "not found"` can never print "not found" (the pipe's status is the last command's). Mine, twice. |
| F52 | Chart keys for sub-charts are absent from the parent chart's values, so "missing" did not mean "invalid"; verified by rendering the chart. |
| F53 to F56 | Grafana 13 crash-looped with the first limits; CPU throttling in 94 to 100 percent of periods; raised, minimum recorded. The sidecars' earlier exit 137 stays unexplained. |
| F57, F59, F80, F81 | Containers injected by operators (config reloaders, bootstrap and plugin init containers) had no memory limit and my checks did not look at them; one check also passed while pods were still starting (mine). |
| F63 | With the plugin, the backup-age metric has a different name; an alert on the old name would fire forever. |
| F65 | The replication lag metric is 0 on the primary as well, so a lag alert must select replicas. |
| F67, F68, F74, F77 | The host is a laptop that suspends. The operator's timers advanced in awake time only; the scheduled backup of the 02:00 slot was created 59 minutes after the host resumed. The sleep inhibitor is not trusted; every drill reads the suspend counter. |
| F82 | A `kubectl --context X cnpg ...` call failed, my results block wrote a restart data point anyway, and it had to be removed from the log (mine). |
| F84 | Prediction falsified: no prepared-statement errors through PgBouncer 1.26.1 in transaction mode. |
| F85 | My GD1 analysis method printed 0.104 s for a 36.922 s outage; corrected from the saved data (mine). |
| F86 | A gate piped `kubectl --help` into `grep -q` under `pipefail` and refused wrongly in 21 of 30 runs (SIGPIPE) (mine). |
| F87, F91 | Swap was full during GD1 and GD2; the host rebooted later, so GD3 onward ran without that pressure. |
| F88 | The 37 s and 29 s outages were invisible to alerting. |
| F94 | The "WAL growth in MB per minute" figure printed by the GD4 script was not a valid rate (recycled segments dominate) and is not used. |
| F97, F98, F100 | GD5 run 1 was invalid because my safety cap ended the fill before the alert's 2 minutes; two scorecard lines were not evidence; in run 2 the proxy ratio did not fall after the cleanup because it is dominated by the WAL directory (mine). |
| F101, F107 | The storm's failure message is "remaining connection slots are reserved...", not "too many clients" (my prediction named the wrong one). |
| F104 | The WAL archiving alert (severity page) fired briefly during a heavy write burst with the object store up. |
| F105 | GD7's claim that queries behind a migration slow down rests on one capped probe plus the activity view. |
| F111, F112 | A GD8 commit message said "result" for a drill that had failed (mine); deleting a namespace took more than 5 minutes. |
| F113 to F118 | GD8 part 2 numbers, the 185 s of continued writes, what was not measured, and what was not delivered (section 12). |
| F8, F30, F70, F110 | Shell patterns that shellcheck flagged (`A && B \|\| C`, false positives); the same mistake three times (mine). |
| F45, F60 | Scanner caveats: a marker word skips layer 1, and a literal that equals a generated value is blocked even if harmless. |

## 12. Known gaps

Honest list of what this lab does not show or does not do.

1. **No single command builds everything.** `scripts/up.sh` creates kind, the object store and the operator; the database, plugin, backups, monitoring, rules and pooler have their own scripts (section 15). The whole chain was never run from zero in one go.
2. **The object store is not a separate failure domain.** It runs inside the same kind cluster on the same laptop, as one replica on a local volume, reached with its root credentials (no least-privilege user), without versioning or object lock. Retention (7 days) is configured but its deletion behaviour was not demonstrated.
3. **Replication is asynchronous only.** Synchronous replication and its write-latency cost were not tested.
4. **Single runs.** Each game day ran once (GD5 twice). GD1 and GD2 ran while swap was full; they are not comparable with later runs.
5. **GD8 total not measured as written** (F112), and the 0 lost writes come from a clean shutdown (the instance had about 180 s to stop). A crash variant, where the pods die without archiving the last segment, was not run.
6. **GD5 is incomplete.** The volume size is not enforced and shares the host disk, so a really full volume was not tested; the disk alert is a proxy; its clean-up behaviour is unproven (F100).
7. **Prometheus and Grafana keep data in `emptyDir`.** Their history is lost when the pods restart. Alert receivers are empty receivers, not a real pager.
8. **The role timeouts live only in the database.** `lock_timeout` and `idle_in_transaction_session_timeout` were set with `ALTER ROLE` on `dbl_app`; they are not in Git (they survived GD8 through WAL replay).
9. **Pooler coverage.** Session-state problems (for example `search_path` per session) were not tested, and the prepared-statement behaviour of PgBouncer 1.26.1 was observed, not explained.
10. **Alert quality.** The 1 m `for:` hides short failovers (F88); the WAL archiving alert can page for a short lag (F104); the disk alert is a proxy.
11. **Host hazards.** A suspending laptop distorts timers (F67); the inhibitor cannot be trusted; the suspend guard was only logic-tested.
12. **Fragile helpers.** Some install scripts still pipe `helm` output into `grep -q`; they ran correctly but the pattern is fragile (F86). Restore checks use a port-forward that dies after each connection and therefore retry (F48).
13. **Scorecard caveats.** In GD6 the direct-storm latency percentiles cover only the 95 clients that connected (F103). The GD8 "contiguous tail" check was vacuous because nothing was lost.
14. **Stretch goals not done** (section 16).

## 13. Decision records

| # | Decision | Choice |
|---|---|---|
| 00 | [Which S3-compatible store replaces MinIO](docs/decisions/00-object-store.md) | `pgsty/silo`, pinned by digest |
| 01 | [Synchronous or asynchronous replication](docs/decisions/01-replication-mode.md) | asynchronous |
| 02 | [Backup method](docs/decisions/02-backup-method.md) | Barman Cloud plugin |
| 03 | [Pooler mode](docs/decisions/03-pooler-mode.md) | transaction |
| 04 | [Failure domain of the backups](docs/decisions/04-backup-failure-domain.md) | not a real one, documented |
| 05 | [Restore target](docs/decisions/05-restore-target.md) | always a new cluster |
| 06 | [Alert routing](docs/decisions/06-alert-routing.md) | page: 3 alerts, ticket: 3 alerts |
| 07 | [Anti-affinity](docs/decisions/07-anti-affinity.md) | required, with a toleration for the control plane |

## 14. Interview map

Where each interview question is answered by something that actually ran here.

- **"The primary is down and the pods look fine. What do you check first?"** Cluster status and which pod is `currentPrimary` / `targetPrimary`, whether a replica was promoted, replication state, the service endpoints the application uses, recent events, in that order: stop the bleeding before the root cause. Runbook [GD1](docs/runbooks/GD1.md), commands as used in `scripts/gd1.sh`.
- **"Disk on the primary is at 95 percent and climbing."** Unarchived WAL (object store unreachable), a replication slot holding WAL, bloat or a runaway job; never delete WAL files by hand. [GD4](docs/runbooks/GD4.md) and [GD5](docs/runbooks/GD5.md). This lab shows the first cause with numbers and cannot show a full volume.
- **"The data I wrote an hour ago is gone."** Replicas copy a logical mistake in 0.2 s, so only point-in-time recovery into a new cluster helps; verify against an independent record (the ledger). [GD3](docs/runbooks/GD3.md).
- **"Latency is up everywhere but CPU is low."** Lock waits, connection saturation, a migration queued behind an idle transaction. [GD7](docs/runbooks/GD7.md) has the query that finds the root blocker and the two settings that prevent a repeat (`lock_timeout` and `idle_in_transaction_session_timeout`); [GD6](docs/runbooks/GD6.md) covers saturation.
- **Archiver failing, 38 GB of WAL, last backup two days ago:** the archiver failed first, the next failure is a full disk, and the alerts that should have fired are the WAL archiving alert and the backup age alert (both fired here).
- **Transaction-mode pooler problems:** session state set per connection (for example `search_path`) is not preserved between transactions, and prepared statements can break depending on pooler version and client library. In this lab the prepared-statement case did **not** break with PgBouncer 1.26.1 and psycopg, and session state was not tested; decision record 03.
- **RPO and RTO:** RPO is how much data you can lose, RTO how long you can be down; continuous WAL archiving improves RPO. With a nightly base backup plus continuous archiving, worst-case loss is the WAL not yet archived (here: 0 on a clean shutdown, unknown on a crash).
- **500 GB at 100 MB/s:** about 83 minutes of copying before any WAL replay, which is what limits an honest RTO. The lab's restores are small (39 MB) and say nothing about that.
- **100 connections and 40 pods with pools of 10:** 400 wanted connections against 97 usable (3 are reserved): fix with a pooler and smaller application pools. [GD6](docs/runbooks/GD6.md) measured it.

## 15. Repository layout and how to reproduce

```
README.md                  this file
LICENSE                    MIT
versions.env               pinned versions and names (no secrets)
k8s/                       manifests: kind config, object store, cluster, ObjectStore, ScheduledBackup,
                           PodMonitor, rules template, monitoring values, pooler, LimitRange, dashboard
ledger/                    ledger.py (writer) and compare.py (comparison)
scripts/                   everything executable: up/down, installs, gates, drills (gd1 to gd8), analyzers
scenarios/                 predictions, written and pushed BEFORE each run
evidence/                  what the runs produced (one directory per phase and per game day), no secrets
docs/build-log.md          the full log with all findings
docs/measurement-sheet.md  the measurement sheet with caveats
docs/decisions/            decision records
docs/runbooks/             one runbook per game day
.dbl-state/                generated credentials and run state (git-ignored, never committed)
```

**Order in which it was built** (the full chain was not re-run from zero in one go, see known gap 1):

```bash
./scripts/up.sh                              # kind cluster, object store, operator (preflight gates inside)
kubectl --context kind-dbl-cluster apply -f k8s/limitrange.yaml   # recommended before the database; in the lab it was added later (F80)
./scripts/create-db.sh                       # app credentials and the 3-instance cluster
./scripts/expose-db.sh                       # NodePorts 25010 (rw) and 25011 (ro)
./scripts/install-certmanager.sh && ./scripts/install-plugin.sh
./scripts/enable-backups.sh                  # ObjectStore, WAL archiving, ScheduledBackup
./scripts/install-monitoring.sh install
kubectl --context kind-dbl-cluster apply -f k8s/podmonitor.yaml
./scripts/apply-rules.sh
./scripts/create-pooler.sh
# a game day, for example GD1 (its prediction scenarios/GD1.md must already be committed and pushed):
./scripts/gd1.sh
```

Each drill script runs its own preflight and prints its scorecard. Prerequisites on the host: Docker, kind, kubectl, helm, jq, curl, git, `psql` and `pgbench`, `kubectl-cnpg` in `~/.local/bin`, and a Python virtual environment with `psycopg[binary]` (see `requirements.txt`).

Teardown: `DBL_CLEANUP_CONFIRM=remove-dbl-lab ./scripts/cleanup.sh`.

## 16. Stretch goals not done

A major-version upgrade drill; a replica-lag drill with a throttled replica and a read-your-writes policy; backup encryption and a scheduled restore test that reports pass or fail; a second object store on another path; a cost-style report of base backups versus WAL per day.

## 17. Cleanup

`scripts/cleanup.sh` removes only what the lab created: the kind cluster `dbl-cluster` (through `scripts/down.sh`, which shows a before and after diff of everything else), the local `.dbl-state` directory, and the sleep inhibitor named `dbl-lab`. It needs `DBL_CLEANUP_CONFIRM=remove-dbl-lab`, checks the kube context, and was shown refusing without the confirmation and with the wrong context. Other kind clusters, containers, images and contexts are never touched.

## Licence

MIT, see `LICENSE`.
