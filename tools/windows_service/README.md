# ClixSell production Windows service files (P-A2.2 S2)

Definition and checks only — **nothing here installs a service**. See `docs/WINDOWS_SERVICE_PA22_S2.md`.

| File | Purpose |
|---|---|
| `ClixSellServer.xml.template` | production WinSW definition (`ClixSellServer`, Automatic (not delayed), `NT SERVICE\ClixSellServer`, java.exe, graceful stop, bounded restarts, production-only flags, data in ProgramData) |
| `ClixSellService.Common.ps1` | `New-ClixSellServiceXml` (fill + validate), `Test-ClixSellServiceXml`, `Test-ClixSellServiceInputs` |
| `New-ClixSellServiceConfig.ps1` | preview: writes one validated definition file, installs nothing |
| `winsw.lock.json` | the pinned WinSW 2.12.0 file (official URL, SHA-256, size; upstream is unsigned) |
| `licenses/WinSW-LICENSE.txt` | WinSW MIT licence (from the v2.12.0 source tag), shipped in every release |

The S1 test-service files (`tools/windows_service_s1`) remain separate and test-only.
