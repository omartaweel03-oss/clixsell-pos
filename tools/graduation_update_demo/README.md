# ClixSell graduation update demonstration toolkit

PowerShell 5.1 scripts for demonstrating a REAL automatic update (old version -> new version) on the store server
computer, through a PRIVATE TEST channel. The feed is reachable from that computer only, and every update is
TEST-signed. None of these scripts turns off signature, hash, anti-downgrade, sequence, schema or update-gate
checks. None of them holds a password, signing secret or API key.

Run them only on the store computer you are demonstrating, after reading what each one does. Run each script with:

    powershell -ExecutionPolicy Bypass -File .\<script>.ps1

| Script | Changes the computer? | Administrator? | Purpose (toolkit item) |
|---|---|---|---|
| 1-Inspect-ClixSellUpdate.ps1 | no (read-only) | no (yes to read the updater log) | 1 installed version, 2 updater configuration, 3 services, 4 build number, 5 TEST updates supported? |
| 2-Test-ClixSellUpdateReadiness.ps1 | no (read-only) | no | 9 is the store idle enough to update (no open shift, nothing being saved, quiet period) |
| 3-New-ClixSellDemoUpdateFeed.ps1 | only files in YOUR demo folder | no | 6 private TEST feed, 7 signed manifest + full package verification |
| 4-Enable-ClixSellTestUpdates.ps1 | YES: config\updater.json + config\update-test-trust.json, restarts ClixSellUpdater | YES | one-time: the installation trusts YOUR TEST public key (backup first; confirmation; undo below) |
| 5-Start-ClixSellDemoFeed.ps1 | starts a background process (127.0.0.1 only) | no | 8 loopback-only update feed |
| Watch-ClixSellUpdate.ps1 | no (read-only) | recommended | 10 live progress (updater log + feed requests + version) |
| Test-ClixSellAfterUpdate.ps1 | no (read-only; integrity check on a TEMP COPY of the backup) | recommended | 11 updated version, 12 database integrity |
| Restore-ClixSellProductionUpdates.ps1 | YES: moves the two files away (kept), restarts ClixSellUpdater | YES | 13 back to the previous (production, updates DISABLED) configuration |
| 6-Stop-ClixSellDemoFeed.ps1 | stops the feed process it started | no | 14 stop the temporary feed |
| Serve-ClixSellDemoFeed.ps1 | - | no | the feed server itself (started by 5-) |

The private TEST signing key is created in `Documents\ClixSellUpdateDemo\keys\test-release.key`. Only your
Windows account can read it. It is never copied into ClixSell, the feed, a ZIP or GitHub, and a production
installation does not accept it. Full Arabic step-by-step: ClixSell_Graduation_Update_Demo_Guide.txt.

Undo at any time: `Restore-ClixSellProductionUpdates.ps1` as administrator. To do the same by hand, delete
`C:\ProgramData\ClixSell\config\updater.json` and `update-test-trust.json`, then run
`Restart-Service ClixSellUpdater`.
