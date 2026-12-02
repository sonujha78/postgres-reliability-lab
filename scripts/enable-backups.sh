#!/usr/bin/env bash
# Enables WAL archiving + scheduled base backups through the Barman Cloud plugin.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$DBL_ROOT"
dbl_require_context
"$DBL_ROOT/scripts/check-healthy.sh"


tmp="$(mktemp)"; trap 'rm -f "$tmp"' EXIT
sed -e 's/^MINIO_ROOT_USER=/ACCESS_KEY_ID=/' -e 's/^MINIO_ROOT_PASSWORD=/ACCESS_SECRET_KEY=/' .dbl-state/objstore.env > "$tmp"  # dbl-scan-ignore: renames env KEY names only, no values
kd -n "$DBL_NAMESPACE" create secret generic dbl-backup-s3 --from-env-file="$tmp" --dry-run=client -o yaml | kd apply -f -
kd apply -f k8s/backup-objectstore.yaml
kd -n "$DBL_NAMESPACE" get objectstore

# fresh ledger for this run (F25: never reuse an old table for a claim)
dbl_pg_env rw
"$DBL_ROOT/.venv/bin/python" ledger/ledger.py --init
psql -qc 'TRUNCATE ledger'
rm -rf .dbl-state/ledger-backup-setup .dbl-state/ledger-backup-setup.pid .dbl-state/ledger-backup-setup.stdout
"$DBL_ROOT/scripts/ledger-start.sh" backup-setup
sleep 5

grep -q '^  plugins:' k8s/cluster.yaml || cat >> k8s/cluster.yaml <<'YEOF'
  plugins:
    - name: barman-cloud.cloudnative-pg.io
      isWALArchiver: true
      parameters:
        barmanObjectName: dbl-store
YEOF
t0="$(date +%s)"
echo "applying plugins block at $(dbl_now_utc)"
kd apply -f k8s/cluster.yaml

sleep 20
ok=""
for _ in $(seq 1 90); do
  n="$(kd -n "$DBL_NAMESPACE" get pods -l cnpg.io/cluster="$DBL_PG_CLUSTER" -o json | jq '[.items[] | select(([.spec.containers[]?.image, .spec.initContainers[]?.image] | map(select(test("plugin-barman-cloud-sidecar"))) | length) > 0)] | length')"
  if [ "$n" = "3" ] && "$DBL_ROOT/scripts/check-healthy.sh" >/tmp/dbl-h.txt 2>&1; then ok=1; break; fi
  sleep 8
done
t1="$(date +%s)"
echo "rolling update: $((t1 - t0)) s, pods with the plugin sidecar image and healthy: ${ok:-NO}"
kd -n "$DBL_NAMESPACE" get pods -o json | jq -r '.items[] | "\(.metadata.name): containers=\([.spec.containers[].name]|join(",")) init=\([.spec.initContainers[]?.name]|join(","))"'
[ -n "$ok" ] || { echo "FAIL: cluster did not roll out healthy with the plugin" >&2; "$DBL_ROOT/scripts/ledger-stop.sh" backup-setup || true; exit 1; }

kd apply -f k8s/scheduledbackup.yaml
bok=""
for _ in $(seq 1 45); do
  ph="$(kd -n "$DBL_NAMESPACE" get backup -o json | jq -r '[.items[] | "\(.metadata.name)=\(.status.phase // "?")"] | join(" ")')"
  echo "$(date -u +%H:%M:%S)Z backups: $ph"
  case "$ph" in *=completed*) bok=1; break ;; esac
  sleep 8
done

"$DBL_ROOT/scripts/ledger-stop.sh" backup-setup
dbl_pg_env rw
set +e
"$DBL_ROOT/.venv/bin/python" ledger/compare.py --ack .dbl-state/ledger-backup-setup/ack.log --err .dbl-state/ledger-backup-setup/err.log --report evidence/phase-3/ledger-enable-backups.json
crc=$?
set -e
echo "ledger compare exit (0 = no acknowledged write lost): $crc"
[ -n "$bok" ] || { echo "FAIL: no backup reached 'completed'" >&2; exit 1; }
exit "$crc"
