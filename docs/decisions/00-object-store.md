# Decision 00: which S3-compatible store replaces "MinIO"

Context: the lab brief says MinIO. At build time (2026-12-02) the official path is gone:
dl.min.io returns HTTP 410 for mc, quay.io/minio/minio has no manifest, and the MinIO
README says the community edition is source-only. The lab needs an in-cluster S3 store
for base backups and WAL.

Options
1. pgsty/silo, a community fork of MinIO, image pinned by digest.
2. Build MinIO from source ourselves.
3. A different S3-compatible store. Not evaluated in this lab.
4. AIStor Free (MinIO's own free edition). Not evaluated in this lab.

Choice: option 1. It keeps the MINIO_* variables and /minio/health/live, ships the
client (mcli, mc) inside the image, and was verified here with a real probe run
(health 200, bucket created).

What we give up: it is a third-party fork, not upstream. We pin the digest so nothing
moves under us, and CNPG only needs the S3 API, so the store can be swapped later.
License is AGPLv3, which is fine for a local lab.
