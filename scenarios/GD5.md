# GD5 prediction: disk pressure
Fault: fill the primary data volume to about 90 percent with junk data.
- Online volume expansion: I expect the kind default storage class to NOT allow it. If so, documented as a limit.
- Risk: the disk-usage metric may not exist for local-path volumes. If missing, the alert must use another source, and that is a finding.
- If the disk fills completely: Postgres cannot write WAL, the primary crashes, and CNPG fails over to a replica that has its own volume.
- Alert fires before the disk is full. Cleanup path is proven. Response written as a runbook.
