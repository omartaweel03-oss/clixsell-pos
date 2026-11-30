<#
Stops the ClixSell P-A1 TEST server that ClixSellPOS.exe started (it has no window: it keeps running
for other cashiers when the app closes). Only javaw.exe processes running the jar of THIS test package
are stopped, after you confirm. Note: this is a forced stop (no graceful shutdown in P-A1); use it
for the test package's demo database only.

  powershell -ExecutionPolicy Bypass -File tools\windows_pa1\Stop-PA1-Server.ps1 [-Output C:\ClixSell\ClixSell_PA1]
#>
param([string]$Output = 'C:\ClixSell\ClixSell_PA1')
$jar = Join-Path $Output 'server\clixsell-backend.jar'
$found = Get-CimInstance Win32_Process -Filter "Name='javaw.exe' OR Name='java.exe'" |
  Where-Object { $_.CommandLine -and $_.CommandLine.Contains($jar) }
if (-not $found) { Write-Host "No ClixSell test server running from $jar."; exit 0 }
$found | ForEach-Object { Write-Host "PID $($_.ProcessId): $($_.CommandLine)" }
if ((Read-Host 'Stop these processes? Type YES') -ne 'YES') { Write-Host 'Nothing stopped.'; exit 0 }
$found | ForEach-Object { Stop-Process -Id $_.ProcessId }
Write-Host 'Stopped.'
