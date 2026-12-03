#!/usr/bin/env bash
# Usage: install-monitoring.sh [install|check|verify]
#   check  : render the chart, verify limits and secret wiring (changes nothing)
#   verify : inspect the REAL pods: all Ready, every container (init too) has a memory limit
#   install: memory gate + render gate + helm upgrade --install + verify
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$DBL_ROOT" || exit 1
dbl_require_context
MODE="${1:-install}"
VALUES="${DBL_MON_VALUES:-k8s/monitoring-values.yaml}"
PYBIN="$DBL_ROOT/.venv/bin/python"

render_check() {
  helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null 2>&1 || true
  helm template dbl-monitoring prometheus-community/kube-prometheus-stack --version "$DBL_KPS_CHART_VERSION" \
    --namespace "$DBL_MON_NAMESPACE" -f "$VALUES" >/tmp/dbl-kps-render.yaml 2>/tmp/dbl-kps-render.err \
    || { echo "RENDER FAIL: helm template error"; head -5 /tmp/dbl-kps-render.err; return 1; }
  "$PYBIN" - <<'PYEOF'
import sys, yaml
docs = [d for d in yaml.safe_load_all(open('/tmp/dbl-kps-render.yaml')) if d]
bad, seen, keys = [], 0, set()
for d in docs:
    k, name = d.get('kind'), d.get('metadata', {}).get('name', '?')
    if k in ('Deployment', 'StatefulSet', 'DaemonSet'):
        for c in d['spec']['template']['spec'].get('containers', []):
            seen += 1
            if not (c.get('resources', {}).get('limits', {}).get('memory')): bad.append(f"{k}/{name}/{c['name']}")
            for e in c.get('env', []) or []:
                ref = (e.get('valueFrom') or {}).get('secretKeyRef')
                if ref and ref.get('name') == 'dbl-grafana-admin': keys.add(ref['key'])
    elif k in ('Prometheus', 'Alertmanager'):
        seen += 1
        if not (d['spec'].get('resources', {}).get('limits', {}).get('memory')): bad.append(f"{k}/{name}")
print(f"render check: {seen} long-running containers/CRs inspected, {len(bad)} without a memory limit")
for b in bad: print("  NO LIMIT:", b)
print("grafana admin secret keys wired from dbl-grafana-admin:", sorted(keys))
rl = None
for d in docs:
    if d.get('kind') == 'Deployment' and d['metadata']['name'].endswith('operator'):
        for a in d['spec']['template']['spec']['containers'][0].get('args', []):
            if a.startswith('--config-reloader-memory-limit='):
                rl = a.split('=', 1)[1]
print("operator passes config-reloader memory limit:", rl)
ok = (not bad) and keys == {'admin-user', 'admin-password'} and rl not in (None, '', '0', '0Mi')
print("RENDER PASS" if ok else "RENDER FAIL")
sys.exit(0 if ok else 1)
PYEOF
}

verify_limits() {
  if ! kd -n "$DBL_MON_NAMESPACE" wait --for=condition=Ready pod --all --timeout="${DBL_VERIFY_WAIT:-240s}" >/dev/null 2>&1; then
    echo "VERIFY FAIL: not every pod is Ready"
    kd -n "$DBL_MON_NAMESPACE" get pods --no-headers | awk '{print "  ", $1, $2, $3}'
    return 1
  fi
  echo "--- memory limit of every container (init and regular) on the REAL pods ---"
  kd -n "$DBL_MON_NAMESPACE" get pods -o json | jq -r '.items[] | .metadata.name as $p | .status.phase as $ph | ((.spec.initContainers // []) + .spec.containers)[] | "\($ph) \($p)/\(.name): memory_limit=\(.resources.limits.memory // "NONE")"'
  local missing
  missing="$(kd -n "$DBL_MON_NAMESPACE" get pods -o json | jq '[.items[] | select(.status.phase=="Running") | ((.spec.initContainers // []) + .spec.containers)[] | select(.resources.limits.memory == null)] | length')"
  if [ "$missing" != "0" ]; then echo "VERIFY FAIL: $missing container(s) without a memory limit"; return 1; fi
  echo "VERIFY PASS: every container in every Ready pod has a memory limit"
}

case "$MODE" in
  check) render_check; exit $? ;;
  verify) verify_limits; exit $? ;;
  install) ;;
  *) echo "usage: install-monitoring.sh [install|check|verify]" >&2; exit 2 ;;
esac

min_gb="${DBL_MIN_MEM_GB:-3.5}"
avail_gb="$(awk '/^MemAvailable:/ {printf "%.1f", $2/1048576}' /proc/meminfo)"
if awk -v a="$avail_gb" -v m="$min_gb" 'BEGIN{exit !(a<m)}'; then
  echo "REFUSING: only ${avail_gb} GiB RAM available, monitoring needs ${min_gb} GiB (override: DBL_MIN_MEM_GB)" >&2; exit 1
fi
render_check || { echo "REFUSING: render gate failed" >&2; exit 1; }

kd create namespace "$DBL_MON_NAMESPACE" --dry-run=client -o yaml | kd apply -f -
mkdir -p .dbl-state && chmod 700 .dbl-state
if [ ! -f .dbl-state/grafana.env ]; then
  ( umask 077; printf 'admin-user=dbl%s\nadmin-password=%s\n' "$(openssl rand -hex 4)" "$(openssl rand -hex 16)" > .dbl-state/grafana.env )
fi
kd -n "$DBL_MON_NAMESPACE" create secret generic dbl-grafana-admin --from-env-file=.dbl-state/grafana.env --dry-run=client -o yaml | kd apply -f -

helm upgrade --install dbl-monitoring prometheus-community/kube-prometheus-stack \
  --kube-context "$DBL_CONTEXT" --namespace "$DBL_MON_NAMESPACE" --version "$DBL_KPS_CHART_VERSION" \
  -f "$VALUES" --wait --timeout 9m || { echo "FAIL: helm install" >&2; exit 1; }

kd -n "$DBL_MON_NAMESPACE" get pods -o wide
verify_limits || exit 1
kd -n "$DBL_MON_NAMESPACE" get svc
