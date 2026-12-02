# GD8 prediction: total loss
Fault: delete the entire database namespace. Only the object store survives.
- Design requirement: the object store must live in its own namespace, not in dbl-data, or this drill is meaningless.
- Data is recoverable to within the last archived WAL segment. Exposure depends on the archive timeout setting.
- Rebuild from backup, ledger comparison, and wall clock from "it is gone" to "writes accepted again": 6 to 12 min. Target 15 min or less.
- Would surprise me: needing anything that lived only in the deleted namespace (credentials, config) that the scripts cannot recreate.
