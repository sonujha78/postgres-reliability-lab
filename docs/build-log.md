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
