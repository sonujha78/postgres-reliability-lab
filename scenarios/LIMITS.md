# Prediction: closing the "limits on everything" gap (written before the change)
Gap: 5 containers have no memory limit: the plugin-barman-cloud init container of the 3 database pods and the bootstrap-controller init container of the 2 pooler pods.
Change: a LimitRange (default memory 256Mi) in dbl-data, a rollout restart of the pooler, and `kubectl cnpg restart` for the database.
- The pooler pods get a limit after the rollout. Whether `kubectl cnpg restart` recreates the database pods (a limit is only applied at pod creation) is NOT known to me; if the inventory still shows the 3 database init containers afterwards, it did not.
- Ledger during the database restart: 0 lost acknowledged writes. Write gap between 15 s and 90 s (the earlier rolling update with the plugin gave 76.9 s with the primary restarted in place).
- The restart takes 3 to 8 minutes in total.
- The 256Mi default is only used if the measured peak of the plugin container is below 128Mi.
- Would surprise me: lost writes, a gap above 120 s, or the pooler ending up without limits.
