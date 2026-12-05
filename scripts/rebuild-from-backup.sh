#!/usr/bin/env bash
# Rebuilds the database after a total loss of dbl-data, from the backup in the object store. Idempotent on the namespace; refuses if the cluster still exists.
# Usage: rebuild-from-backup.sh SOURCE_SERVER NEW_SERVER   (e.g. dblcluster dblcluster2)
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$DBL_ROOT" || exit 1
dbl_require_context
SRC="${1:?usage: rebuild-from-backup.sh SOURCE_SERVER NEW_SERVER}"; NEW="${2:?}"
if [ "$SRC" = "$NEW" ]; then echo "REFUSING: the new server name must differ from the source (a recovered cluster must not overwrite the old archive)" >&2; exit 1; fi
if kd -n "$DBL_NAMESPACE" get cluster "$DBL_PG_CLUSTER" >/dev/null 2>&1; then echo "REFUSING: cluster $DBL_PG_CLUSTER still exists" >&2; exit 1; fi
if [ ! -f .dbl-state/app.env ] || [ ! -f .dbl-state/objstore.env ]; then echo "REFUSING: .dbl-state credentials are missing" >&2; exit 1; fi
kd -n dbl-objstore get deploy dbl-objstore -o jsonpath='{.status.readyReplicas}' | grep -qx 1 || { echo "REFUSING: the object store is not running" >&2; exit 1; }
kd create namespace "$DBL_NAMESPACE" --dry-run=client -o yaml | kd apply -f - >/dev/null
kd apply -f k8s/limitrange.yaml >/dev/null
kd -n "$DBL_NAMESPACE" create secret generic dbl-app-creds --type=kubernetes.io/basic-auth --from-env-file=.dbl-state/app.env --dry-run=client -o yaml | kd apply -f - >/dev/null
tmp="$(mktemp)"; trap 'rm -f "$tmp"' EXIT
sed -e 's/^MINIO_ROOT_USER=/ACCESS_KEY_ID=/' -e 's/^MINIO_ROOT_PASSWORD=/ACCESS_SECRET_KEY=/' .dbl-state/objstore.env > "$tmp"  # dbl-scan-ignore: renames env KEY names only, no values
kd -n "$DBL_NAMESPACE" create secret generic dbl-backup-s3 --from-env-file="$tmp" --dry-run=client -o yaml | kd apply -f - >/dev/null
kd apply -f k8s/backup-objectstore.yaml >/dev/null
# recovery cluster: the committed cluster.yaml with its bootstrap swapped for recovery, and the archive under the NEW server name
.venv/bin/python - "$SRC" "$NEW" > /tmp/dbl-rebuild.yaml <<'PYEOF'
import sys, yaml
src, new = sys.argv[1:3]
c = yaml.safe_load(open("k8s/cluster.yaml"))
c["spec"]["bootstrap"] = {"recovery": {"source": "dbl-origin", "database": "dblapp", "owner": "dbl_app", "secret": {"name": "dbl-app-creds"}}}
c["spec"]["externalClusters"] = [{"name": "dbl-origin", "plugin": {"name": "barman-cloud.cloudnative-pg.io", "parameters": {"barmanObjectName": "dbl-store", "serverName": src}}}]
for p in c["spec"]["plugins"]:
    p["parameters"]["serverName"] = new
print(yaml.safe_dump(c, sort_keys=False))
PYEOF
kd apply -f /tmp/dbl-rebuild.yaml || exit 1
kd apply -f k8s/pooler.yaml >/dev/null
"$DBL_ROOT/scripts/expose-db.sh" >/dev/null 2>&1 || true
kd apply -f k8s/podmonitor.yaml >/dev/null
echo "rebuild applied at $(dbl_now_utc): recovery from server '$SRC', archiving under '$NEW'"
