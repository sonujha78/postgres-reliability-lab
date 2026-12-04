#!/usr/bin/env python3
"""Print a Grafana dashboard JSON. Usage: build_dashboard.py DATASOURCE_UID UID TITLE [--nodata]"""
import json
import sys

ds_uid, uid, title = sys.argv[1:4]
nodata = "--nodata" in sys.argv
NS = 'namespace="dbl-data"'
DISK = (f'(sum by (pod) (cnpg_pg_database_size_bytes{{{NS}}}) + max by (pod) (cnpg_collector_pg_wal{{{NS},value="size"}})) '
        f'/ on(pod) label_replace(max by (persistentvolumeclaim) (kube_persistentvolumeclaim_resource_requests_storage_bytes{{{NS}}}), "pod", "$1", "persistentvolumeclaim", "(.*)")')
P = [
    ("Healthy dblcluster instances", "stat", "short", [(f'count(up{{{NS},job="dbl-data/dbl-cnpg"}} == 1)', "")]),
    ("In recovery (1 = replica, 0 = primary)", "timeseries", "short", [(f"cnpg_pg_replication_in_recovery{{{NS}}}", "{{pod}}")]),
    ("Replica lag", "timeseries", "s", [(f"cnpg_pg_replication_lag{{{NS}}} and on(pod) cnpg_pg_replication_in_recovery{{{NS}}} == 1", "{{pod}}")]),
    ("Backends vs max_connections", "timeseries", "short", [(f"sum by (pod) (cnpg_backends_total{{{NS}}})", "{{pod}} backends"),
                                                           (f'max by (pod) (cnpg_pg_settings_setting{{{NS},name="max_connections"}})', "{{pod}} max")]),
    ("WAL archiver failures (5m) and WAL waiting", "timeseries", "short", [(f"increase(cnpg_pg_stat_archiver_failed_count{{{NS}}}[5m])", "{{pod}} failed"),
                                                                        (f'cnpg_collector_pg_wal_archive_status{{{NS},value="ready"}}', "{{pod}} waiting")]),
    ("Age of the last backup", "timeseries", "s", [(f"time() - max(barman_cloud_cloudnative_pg_io_last_available_backup_timestamp{{{NS}}})", "age")]),
    ("Disk usage proxy (database + WAL) / volume request", "timeseries", "percentunit", [(DISK, "{{pod}}")]),
    ("Database size", "timeseries", "bytes", [(f"sum by (pod) (cnpg_pg_database_size_bytes{{{NS}}})", "{{pod}}")]),
    ("dbl alerts firing", "stat", "short", [('count(ALERTS{alertstate="firing",alertname=~"Dbl.*"}) or vector(0)', "")]),
]
if nodata:
    P = [("Probe: metric that does not exist", "stat", "short", [("cnpg_no_such_metric_total", "")])]
ds = {"type": "prometheus", "uid": ds_uid}
panels = []
for i, (t, kind, unit, targets) in enumerate(P):
    panels.append({
        "id": i + 1, "type": kind, "title": t, "datasource": ds,
        "gridPos": {"h": 8, "w": 12, "x": 12 * (i % 2), "y": 8 * (i // 2)},
        "fieldConfig": {"defaults": {"unit": unit}, "overrides": []},
        "targets": [{"refId": chr(65 + j), "expr": e, "legendFormat": lg, "datasource": ds} for j, (e, lg) in enumerate(targets)],
    })
print(json.dumps({"uid": uid, "title": title, "tags": ["dbl"], "timezone": "utc", "schemaVersion": 39, "version": 1,
                  "refresh": "10s", "time": {"from": "now-6h", "to": "now"}, "panels": panels}, indent=1))
