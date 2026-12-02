#!/usr/bin/env bash
# Lists objects under dblbackups/<prefix> from inside the object-store pod (no secrets printed).
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
dbl_require_context
# shellcheck disable=SC2016
kd -n dbl-objstore exec deploy/dbl-objstore -- sh -c \
  'mcli alias set l http://127.0.0.1:9000 "$MINIO_ROOT_USER" "$MINIO_ROOT_PASSWORD" >/dev/null && mcli ls --recursive "l/$1"' _ "$DBL_BUCKET/${1:-}"
