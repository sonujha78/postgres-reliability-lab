# Decision 02: backup method (plugin or built-in)

**Options.** (a) The in-tree `spec.backup.barmanObjectStore` of the Cluster. (b) The Barman Cloud Plugin (`ObjectStore` resource, `Cluster.spec.plugins`).

**Choice.** The Barman Cloud Plugin (chart 0.9.0, app v0.16.0).

**Reason.** The documentation read at build time says the in-tree path is deprecated since operator 1.26 and planned for removal in 1.32.0; the CRD still carries the old field. The lab runs operator 1.30.2, and a build that uses a path that is going away would age badly. The plugin must run in the operator's namespace and needs operator 1.26 or newer.

**What it costs.** cert-manager (three more pods) for the mTLS between the operator and the plugin; one more Deployment; a sidecar init container injected into every database pod (which had no memory limit until a `LimitRange` fixed it, finding F80); a different metric name for the last backup (`barman_cloud_cloudnative_pg_io_last_available_backup_timestamp`, F63); adding the plugin rolled the cluster (444 s, 76.869 s write gap).

**Evidence.** Continuous archiving works (WAL and base backups appear in the bucket), restore into a new cluster in 52 s (latest) and 99 s (point in time), recovery verified against the ledger.

**What is given up.** Simplicity: more moving parts than the built-in path.

**Revisit when.** The plugin's API changes or the operator version changes; re-read the documentation first (the install page and the chart version differed in this build, F33).
