#!/usr/bin/env bash
# One command to build the lab (Phase 1 so far: kind + object store).
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$DBL_ROOT"

# ---- preflight gates: nothing is created before these pass ----
min_gb="${DBL_MIN_MEM_GB:-6}"
avail_gb="$(awk '/^MemAvailable:/ {printf "%.1f", $2/1048576}' /proc/meminfo)"
if awk -v a="$avail_gb" -v m="$min_gb" 'BEGIN{exit !(a<m)}'; then
  echo "REFUSING: only ${avail_gb} GiB RAM available, need ${min_gb} GiB (override: DBL_MIN_MEM_GB)" >&2
  exit 1
fi
listening="$(ss -ltn)"
for p in 25000 25001 25010 25011 25012; do
  if grep -qE ":${p}\b" <<<"$listening"; then echo "REFUSING: host port $p already in use" >&2; exit 1; fi
done

# ---- cluster ----
clusters="$(kind get clusters 2>/dev/null || true)"
if ! grep -qx "$DBL_KIND_CLUSTER" <<<"$clusters"; then
  kind create cluster --config k8s/kind-config.yaml
fi
kubectl config use-context "$DBL_CONTEXT" >/dev/null
dbl_require_context
kd wait --for=condition=Ready nodes --all --timeout=180s

# ---- object store (own namespace so it survives deleting dbl-data) ----
kd create namespace dbl-objstore --dry-run=client -o yaml | kd apply -f -
mkdir -p .dbl-state && chmod 700 .dbl-state
if [ ! -f .dbl-state/objstore.env ]; then
  ( umask 077
    { echo "MINIO_ROOT_USER=dbl$(openssl rand -hex 4)"
      echo "MINIO_ROOT_PASSWORD=$(openssl rand -hex 16)"; } > .dbl-state/objstore.env )
fi
kd -n dbl-objstore create secret generic dbl-objstore-creds \
  --from-env-file=.dbl-state/objstore.env --dry-run=client -o yaml | kd apply -f -
sed "s|__OBJSTORE_IMAGE__|$DBL_OBJSTORE_IMAGE|" k8s/objstore.yaml | kd apply -f -
kd -n dbl-objstore rollout status deploy/dbl-objstore --timeout=240s

for _ in $(seq 1 30); do
  [ "$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:25001/minio/health/live || true)" = "200" ] && break
  sleep 2
done

# shellcheck disable=SC2016
kd -n dbl-objstore exec deploy/dbl-objstore -- sh -c \
  'mcli alias set l http://127.0.0.1:9000 "$MINIO_ROOT_USER" "$MINIO_ROOT_PASSWORD" >/dev/null && { mcli ls "l/$1" >/dev/null 2>&1 || mcli mb "l/$1"; }' _ "$DBL_BUCKET"

# ---- operator ----
"$DBL_ROOT/scripts/install-cnpg.sh"

# ---- evidence (no secrets in here) ----
mkdir -p evidence/phase-1
{
  echo "# phase-1 up, $(dbl_now_utc)"
  kd get nodes -o wide
  kd -n dbl-objstore get deploy,pods,svc,pvc
  echo "s3 health (host :25001): $(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:25001/minio/health/live || true)"
  echo "console (host :25000):   $(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:25000/ || true)"
  echo "buckets:"; kd -n dbl-objstore exec deploy/dbl-objstore -- mcli ls l/
} 2>&1 | tee evidence/phase-1/up.txt
echo "Console: http://localhost:25000  (login: see .dbl-state/objstore.env, gitignored)"
