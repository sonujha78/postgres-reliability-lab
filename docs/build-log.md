# Build log

Findings are recorded as they happen, including the ones that are inconvenient.

## Phase 0: tools and prerequisites (2026-12-02)
- Host: Ubuntu, Docker 29.1.3, kind 0.30.0, kubectl 1.35.11, helm 4.3.2, 12 cores.
- Installed to ~/.local/bin: kubectl-cnpg 1.30.2. psql and pgbench were already present.
- FINDING F1: `mc` download from dl.min.io returned HTTP 410 (Gone). The MinIO client and
  server are no longer distributed as binaries.
- FINDING F2: quay.io/minio/minio:latest has no manifest. The official image is gone.
  See docs/decisions/00-object-store.md.
- FINDING F3: I guessed the server binary was called `minio`. In pgsty/silo it is `silo`
  (`minio` is not in PATH). The client is bundled as `mcli` and `mc`, so no host install.
- Probe run of the pinned image: health/live 200, bucket created with mcli, container removed.
- FINDING F4: host RAM was tight at the start (about 3.5 GiB available, swap nearly full)
  because another cluster was still running. Heavy phases wait until it is removed.

## Phase 1: kind + object store (2026-12-02)
- `up.sh` real run: 3 nodes Ready in about 60 s, silo rolled out, bucket dblbackups created, console :25000 and S3 health :25001 both 200. No bug hit on the first real apply.
- Guards proven by real runs: context guard refused on kind-slo-guard and passed on kind-dbl-cluster, memory gate refused with a forced 64 GiB, prediction gate refused for missing, untracked, uncommitted and unpushed files.
- FINDING F5: gate A reported "uncommitted changes", not "not committed", because I had staged the file first. Two branches were only proven later (gates D and E).
- FINDING F6: commit time printed in +05:30 while the lab rule is UTC. Fixed.
- FINDING F7: `command -v shellcheck && shellcheck || echo "not installed"` lied; shellcheck was installed and returned non-zero on info-level findings.
- FINDING F8/F9: shellcheck SC1091 needed `.shellcheckrc` with `source-path=SCRIPTDIR`. One commit message claimed "shellcheck clean" while it was not; corrected in a follow-up commit.
- Ledger self-test: A (docker kill/start) 0 lost, 1 gap of 3.8 s (a Docker restart, not a failover number); B (5 rows deleted on purpose) compare exit 1 with LOST_ACKED=5; C (rows rejected at COMMIT) none acknowledged.

## Phase 2: operator (2026-12-02)
- FINDING F12: no metrics-server, so `kubectl top` does not work. Resource numbers will come from Prometheus.
- FINDING F13: storage class `standard` is rancher.io/local-path with allowVolumeExpansion unset, so online volume expansion is not possible (GD5 documented limit). Reclaim policy is Delete.
- Chart cnpg/cloudnative-pg 0.29.2 has appVersion 1.30.2, matching kubectl-cnpg 1.30.2.
- Backup path: in-tree Barman Cloud is deprecated since 1.26 and planned for removal in 1.32.0; the Barman Cloud Plugin is the path for this lab.
- FINDING F14: `kubectl explain` separates field name and type with a TAB; my first grep assumed spaces and returned nothing. Fixed after reading the raw output.
- FINDING F15: `spec.monitoring.enablePodMonitor` is deprecated in this operator version. The PodMonitor is created by hand in Phase 4.
- FINDING F16: `spec.backup.barmanObjectStore` still exists but is deprecated; the Cluster uses `plugins` instead (Phase 3).
- FINDING F17: per the CRD text, `enablePDB` protects the PRIMARY. The GD2 prediction about eviction is a hypothesis until the real PDBs are read.
- DESIGN: the ledger runs on the host, so it needs an endpoint that follows the primary without a per-pod forward (a port-forward dies with its pod and would distort the GD1 gap). kind maps NodePorts 30910/30911/30912 to host 25010/25011/25012 at cluster creation, so the cluster was rebuilt. This also gave `down.sh` its real proof run.
- FINDING F18: after the last kind cluster is deleted kubectl has no current-context (the old slo-guard context was already gone). Scripts always pass the context explicitly, so no impact.
- FINDING F19: the control-plane node is tainted and only 2 untainted workers exist, so 3 instances with REQUIRED anti-affinity need a toleration for the control-plane taint. Instances therefore share nodes with the control plane (decision record 7).
- HYPOTHESIS F20 (to verify in Phase 4): local-path PVC size is not enforced; the volume is a host directory, so a "percent full" disk metric may describe the host disk, not the 2Gi claim.
- Phase 2: cluster dblcluster created with 3 instances, no superuser access, app user dbl_app, async replication, max_connections 100, memory limit 512Mi per instance. Evidence in evidence/phase-2/.
- FINDING F21: the 3-instance cluster took 6m23s to become healthy; replicas are created one after another. Reference number for the GD8 rebuild.
- FINDING F22: two PDBs exist. `dblcluster-primary` shows ALLOWED DISRUPTIONS 0 (primary cannot be evicted); `dblcluster` allows 1. The real drain behaviour is measured in GD2.
- FINDING F23: the operator's default PostgreSQL image is 18.7, so the lab runs PostgreSQL 18 (the brief names no version).
- FINDING F24: my `cut -c1-260` truncated the pod labels, so the role label was not visible. NodePort selectors are copied from the operator's own -rw/-ro services instead of typed by hand.
- Phase 2: NodePort services dbl-pg-rw-np / dbl-pg-ro-np map to host 25010 / 25011. Access test: rw is primary, ro is a replica, a write through ro is refused, the app user is not a superuser, a 10 s ledger baseline wrote with 0 lost and 0 gaps.
- Phase 2: `check-healthy.sh` gate (cluster status plus streaming replica count read inside the primary pod). Proven three ways: pass on a healthy cluster, fail on a forced wrong expectation, and fail then pass again around a real force-delete of a replica under ledger load. The ledger showed 0 lost writes and no gap while a replica was lost. Timings are in evidence/phase-2/gate-test.txt.

## Phase 3: backups (2026-12-02)
- FINDING F25: after the replica-kill gate test, `table_rows` (327) was higher than `acked` (227) because the table still held 100 rows from the earlier baseline writer. `compare` only checks that acked is a subset of the table, so it is correct, but a row-count claim in GD3 needs a fresh ledger table per drill. Drill scripts truncate and use a new ack directory.
- FINDING F26: the Barman Cloud plugin must be installed in the same namespace as the operator (here dbl-cnpg-system) and needs operator 1.26 or newer.
- FINDING F27: the plugin needs cert-manager (mTLS between operator and plugin). The prereq gate was proven failing before cert-manager existed and passing after.
- FINDING F28: the docs example for the ObjectStore is not copied blindly; the CRD schema is read with `kubectl explain` first.
- FINDING F29: my own step block ended with `|| exit 1` and closed the interactive VS Code terminal when a check failed. Nothing after it ran. Blocks now run inside a child `bash`, so an `exit` cannot close the terminal.
- FINDING F30: shellcheck flagged SC2015 (info) in install-certmanager.sh, an `A && B || C` pattern that is not if-then-else. Rewritten as an explicit if.
- FINDING F31: GATE J failed on its first real run because I hardcoded deployment names (`cert-manager`, `cert-manager-webhook`); the Helm release name makes them `dbl-cert-manager-*`. The gate failed closed, but for my wrong assumption. Fixed to count deployments and wait on all of them. The gate was then proven against a real fault (webhook scaled to 0 fails, restored passes).
- FINDING F32: my block committed even though GATE J had failed, so commit c02a77b ("proven fail-then-pass") was wrong at that point. Corrected by the follow-up commit. Commits are now gated on the gate result itself.
- FINDING F33: plugin chart cnpg/plugin-barman-cloud is at 0.9.0 (app v0.16.0) while the install docs page I read still showed v0.15.1.
- FINDING F34: with the cert-manager webhook scaled to 0, the gate reported "webhook rejected a trivial Issuer" and not "deployment not Available": a Deployment with 0 replicas still has Available=True. The API probe caught the fault; the deployment check alone would not have.
- Phase 3: Barman Cloud plugin chart 0.9.0 (app v0.16.0) installed in the operator namespace with resource limits. The ObjectStore, Cluster.plugins, ScheduledBackup and Backup schemas were saved with `kubectl explain` before any YAML was written (evidence/phase-3/explain-*.txt).
- FINDING F36/F37: the CRD description for `ObjectStore.spec.configuration.s3AddressingStyle` is empty, and the docs I found do not list its accepted values (Barman itself documents path, virtual and auto). My guard looked for the word "path" in the CRD text, found nothing and refused, which was correct. The field is left unset for the first real run; the docs say to put the bucket in destinationPath and keep endpointURL a base address, which the YAML does.
- FINDING F38: my block ran `test-backups` even though `enable-backups` had refused, so its 3 failures meant nothing. The two deliberate-failure checks still behaved. The test now runs only after a successful enable.
- FINDING F39: `grep | tee` block-buffered the output, so a running script looked frozen. Fixed by not filtering through grep in the middle of a pipe.
- Phase 3 RESULT: adding the plugin rolled the cluster in 444 s. FINDING F40: the ledger saw 0 lost acknowledged writes and ONE write gap of 76.869 s (2026-12-02T10:30:27Z to 10:31:44Z, 75 connect errors). The CRD default for primaryUpdateMethod is `restart`, so the primary was restarted in place rather than switched over. This is a baseline for GD2 (planned switchover vs in-place restart).
- FINDING F41: the "Continuous Backup" section of `kubectl cnpg status` came out empty inside my test script but was correct when run afterwards (Working WAL archiving OK, WALs waiting 0). Cause not established; the status output is now saved separately.
- FINDING F42: `Last Failed WAL` shows segment ...0A at 10:30:30Z, one failed archive attempt during the rollout; the segment was archived by 10:31:34Z with no manual action. Relevant to GD4 alert design.
- FINDING F43: `kubectl cnpg status` prints local time (IST) while the lab rule is UTC; evidence timestamps are written in UTC by our own scripts.
- FINDING F44: the secret scanner blocked a false positive (a sed line that renames env key names). Instead of weakening it, it got a second layer that compares staged lines with the exact secret values in .dbl-state, which no marker can bypass. Proven below with fake and real values.
- FINDING F45: the secret scanner's ignore marker also skips any line that merely mentions the marker word (scripts and this log). Only layer 1 (pattern matching) is skipped; layer 2 (exact secret values) still applies.
- Phase 3 restore: recovery goes into a NEW cluster, never in place (docs and decision record 5). The recovered cluster has archiving off on purpose; a recovered cluster that archives needs its own serverName or it can overwrite the original archive. Gates proven: restoring over the live cluster name and a name without the dbl prefix both refuse; a fabricated acknowledgement makes compare exit 1. Wall clock and fingerprints are in evidence/phase-3/restore-dblrestore-result.json.
- FINDING F45: the secret scanner's ignore marker also skips any line that merely mentions the marker word (scripts and this log). Only layer 1 (pattern matching) is skipped; layer 2 (exact secret values) still applies.
- Phase 3 restore, FIRST RUN: the restored cluster (1 instance) was healthy 52 s after apply, but every host connection through `kubectl port-forward` was then refused, so the fingerprint, compare and tamper checks all failed and nothing was committed. The script's connect gate had passed once, so the forward died after its first connection. Cause not established on that run.
- FINDING F46: I had sent the port-forward's stderr to /dev/null, which threw away the only evidence of why it died. It is now logged to .dbl-state/pf.log, and the forward runs in a restart loop against the pod.
- FINDING F47: right after deleting the throwaway cluster, 2 of its objects (pod or PVC) were still listed; deletion is asynchronous, and they were gone by the time the re-run started.
- Phase 3 restore rules: recovery goes into a NEW cluster, never in place. The recovered cluster has archiving off on purpose; one that archives needs its own serverName or it can overwrite the original archive. Gates proven: restoring over the live cluster name and a name without the dbl prefix both refuse.
- FINDING F48: `.dbl-state/pf.log` showed the cause of the refused connections: "lost connection to pod ... connection reset by peer". A `kubectl port-forward` to the pod dies after a connection and has to be restarted (here by a 1 s restart loop), so any client needs retries. The compare and fingerprint steps had them; the tamper check did not, and rightly failed closed with exit 2 (could not compare). The underlying kubectl or containerd bug was not investigated.
- FINDING F49: after deleting the throwaway cluster the script reported 2 leftover objects again. The script now waits up to 2 minutes, prints the object names and counts remaining objects as a failure, and reports how long cleanup took.
- Phase 3 restore RESULT (second run): restored cluster healthy in 52 s, ledger fingerprint identical to the source (3808 rows, same md5), 0 lost acknowledged writes. Third run below adds the retry on the tamper check and the cleanup timing.
- FINDING F48 follow-up (third run): the port-forward log again showed "connection reset by peer", and all checks passed because every step retries. The tamper check now has retries too.
- FINDING F49 follow-up: the third run reported `cleanup: 0 object(s) left after 11 s`. The earlier "2 leftovers" were not reproduced; I did not capture their names, so the cause (async delete) is a guess.
- Phase 3 RESULT (third run, all pass): restore of the latest backup + WAL into a new cluster healthy in 52 s (1 instance, restarts 0), ledger fingerprint identical to the source (3808 rows, same md5), 0 lost acknowledged writes, a fabricated ack detected as lost, cleanup 11 s. This is a restore to the latest point, not a point-in-time recovery; PITR timing is measured in GD3.

## Phase 4: observability (2026-12-02)
- FINDING F50: my F20 check used `grep ... | cut ... || echo "NO ..."`; the pipe's status is cut's, so the "not found" message could never print. Same class of bug as F7. The empty output was not evidence. Re-done with an explicit count.
- FINDING F51: `comm` complained about unsorted input in my metric comparison; redone with `LC_ALL=C sort`.
- FINDING F52: chart keys for grafana, kube-state-metrics and node-exporter are subchart values and do not appear in the parent chart's values.yaml, so "MISSING" there did not mean "invalid". They are verified by rendering the chart and checking every long-running container for a memory limit and the Grafana admin secret wiring, then again against the real pods after install.
- Phase 4 DECISIONS: etcd, scheduler, controller-manager and kube-proxy scrapes are off (kind binds them to localhost, so they would show permanently down); the chart's default rules are off and the lab writes its own alerts; Prometheus and Grafana keep data in emptyDir, so history is lost when their pods restart (known gap). Gates proven: forced memory refusal, and a render check that fails when prometheus and grafana limits are removed.
