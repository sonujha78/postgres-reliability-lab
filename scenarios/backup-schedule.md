# Prediction: when does the dbl-daily ScheduledBackup fire next?
Written 2026-12-03T05:57:19Z, before the outcome.

Observed: the 02:00 UTC slot passed while the host was suspended. The last completed backup stopped at 2026-12-02T10:31:47Z
and no Backup has been created since.

Theory (unproven): the operator's requeue timer counts awake time only, so suspended time delays it. Support: the operator's
own hourly ticks were exactly one hour apart in awake time in 6 of 6 pairs (max deviation 3 s).
This supports timers in general, it does not prove the ScheduledBackup requeue behaves the same.

Forecast, assuming the host stays awake (a sleep inhibitor named dbl-lab is held):
- awake time still needed by the requeue timer: 8h50m52s
- a new Backup named dbl-daily-<timestamp> appears at about 2026-12-03T14:48:12Z
- the 26 h "age of last backup" threshold is crossed at 2026-12-03T12:31:47Z, which is BEFORE the predicted backup,
  so a real 26 h alert should fire naturally and resolve when the backup runs.

Falsified if: no new Backup exists 15 minutes after 2026-12-03T14:48:12Z while the host stayed awake.
