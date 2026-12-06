#!/usr/bin/env bash
# Removes ONLY what this lab created. Never touches other kind clusters, containers, images, kube contexts or helm repositories.
#  - the kind cluster dbl-cluster (everything in it goes with it), through down.sh, which shows a before and after diff of everything else
#  - the local state directory .dbl-state (generated credentials, git-ignored)
#  - the sleep inhibitor named dbl-lab
# NOT removed here: the project folder, pulled images, tools in ~/.local/bin (the last cleanup step lists them and asks first).
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$DBL_ROOT" || exit 1
if [ "${DBL_CLEANUP_CONFIRM:-}" != "remove-dbl-lab" ]; then
  echo "REFUSING: this removes the lab (cluster, state, inhibitor); set DBL_CLEANUP_CONFIRM=remove-dbl-lab to confirm" >&2; exit 1
fi
clusters="$(kind get clusters 2>/dev/null || true)"
if grep -qx "$DBL_KIND_CLUSTER" <<<"$clusters"; then
  kubectl config use-context "$DBL_CONTEXT" >/dev/null 2>&1 || true
  dbl_require_context
  others="$(grep -vx "$DBL_KIND_CLUSTER" <<<"$clusters" || true)"
  echo "kind clusters that will NOT be touched: ${others:-none}"
  "$DBL_ROOT/scripts/down.sh" || { echo "FAIL: down.sh failed" >&2; exit 1; }
else
  echo "no kind cluster $DBL_KIND_CLUSTER, nothing to remove there"
  rm -rf "$DBL_ROOT/.dbl-state"
fi
pids="$(pgrep -f 'systemd-inhibit.*--who=dbl-lab' || true)"
while read -r p; do
  if [ -z "$p" ]; then continue; fi
  pkill -P "$p" 2>/dev/null
  kill "$p" 2>/dev/null
  echo "stopped sleep inhibitor process $p"
done <<<"$pids"
echo "inhibitors named dbl-lab now: $(systemd-inhibit --list --no-pager 2>/dev/null | grep -c 'dbl-lab')"
echo "dbl- containers left: $(docker ps -a --format '{{.Names}}' | grep -c '^dbl-')"
echo "kind clusters now: $(kind get clusters 2>/dev/null | tr '\n' ' ')"
