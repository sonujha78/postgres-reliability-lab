# Prediction: DblPostgresBackupTooOld drill (written before the fault)
Fault: lower the backup-age threshold from 93600 s to 600 s (a DRILL value; same expression, same routing). The last backup is already older than 600 s.
- The rule is reloaded within about 2 minutes, then it must stay true for 5 minutes (for: 5m): the alert fires 300 to 540 s after the change.
- It is routed to dbl-ticket (severity ticket), not dbl-page.
- After the default threshold is applied again, the alert disappears within 3 minutes.
- Would surprise me: no firing within 720 s, or routing to dbl-page.
This proves the rule and its routing. It does not prove a natural 26 h firing; that is evidence/phase-4/schedule-outcome.json.
