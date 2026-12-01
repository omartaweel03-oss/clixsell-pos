<#
.SYNOPSIS
  Tries a ClixSell release staging folder (P-A2.1) on this computer with DISPOSABLE demo data.
.DESCRIPTION
  Creates a separate trial folder (default C:\ClixSell\trial-<commit7>) holding ONLY a new demo
  database, logs and a settings file, then starts app\ClixSellPOS.exe from the staging folder with
  --config=<that settings file>. The app starts the staged backend with the staged runtime (javaw:
  no console), demo profile, 127.0.0.1 only, port 8380. The staging folder itself is not changed,
  so its SHA256SUMS stay valid.
  Stop the trial server afterwards with -Stop. Delete the trial folder when done (demo data only).
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File tools\windows_release\Start-ClixSellStagingTrial.ps1 -Path C:\ClixSell\release\ClixSell-Release-1.0.0-abc1234
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File tools\windows_release\Start-ClixSellStagingTrial.ps1 -Path C:\ClixSell\release\ClixSell-Release-1.0.0-abc1234 -Stop
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$Path,
  [string]$TrialRoot,
  [int]$Port = 8380,
  [switch]$Stop
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ClixSellRelease.Common.ps1')
$Path = (Resolve-Path -LiteralPath $Path).Path
$info = Get-Content -LiteralPath (Join-Path $Path 'release.json') -Raw | ConvertFrom-Json
$short = $info.sourceCommit.Substring(0, 7)
if (-not $TrialRoot) { $TrialRoot = "C:\ClixSell\trial-$short" }
$jar = Join-Path $Path 'server\clixsell-backend.jar'

if ($Stop) {
  $found = @(Get-CimInstance Win32_Process -Filter "Name='javaw.exe' OR Name='java.exe'" | Where-Object { $_.CommandLine -and $_.CommandLine.Contains($jar) })
  if (-not $found.Count) { Write-Host "No trial server running from $jar."; exit 0 }
  $found | ForEach-Object { Write-Host "PID $($_.ProcessId): $($_.CommandLine)" }
  if ((Read-Host 'Stop these processes (trial demo data only)? Type YES') -ne 'YES') { Write-Host 'Nothing stopped.'; exit 0 }
  $found | ForEach-Object { Stop-Process -Id $_.ProcessId }
  Write-Host 'Stopped.'; exit 0
}

Write-Step 'Checking the staging folder first'
$problems = Test-ReleaseFolder $Path
if ($problems.Count) { Stop-Build "The staging folder is not valid (run Verify-ClixSellRelease.ps1):`n  $($problems -join "`n  ")" }
Write-Ok "valid: $($info.version)+$($info.build) commit $short"

$data = Join-Path $TrialRoot 'demo-data'
$marker = Join-Path $TrialRoot 'DISPOSABLE-TRIAL.txt'
if ((Test-Path $TrialRoot) -and -not (Test-Path $marker)) {
  Stop-Build "$TrialRoot exists and is not a ClixSell trial folder: refusing to use it. Choose -TrialRoot."
}
New-Item -ItemType Directory -Path (Join-Path $data 'logs') -Force | Out-Null
Set-Content -Path $marker -Value "Disposable ClixSell trial of $($info.sourceCommit) (demo data only). Safe to delete."
$config = [ordered]@{
  mode      = 'store-server'
  serverUrl = "http://127.0.0.1:$Port/api"
  server    = [ordered]@{
    autoStart   = $true
    java        = (Join-Path $Path 'runtime\bin\javaw.exe')
    jar         = $jar
    database    = (Join-Path $data 'clixsell-trial-demo.db')
    logFile     = (Join-Path $data 'logs\server.log')
    workingDirectory = $data
    arguments   = @('--spring.profiles.active=demo', '--server.address=127.0.0.1', "--clixsell.backup.dir=$data\backups")
    environment = [ordered]@{ CLIXSELL_RECEIPT_KEY_FILE = (Join-Path $data 'receipt-link.key') }
  }
}
$configFile = Join-Path $TrialRoot 'clixsell-client.json'
Write-Utf8NoBom $configFile ($config | ConvertTo-Json -Depth 5)
Write-Ok "trial settings: $configFile"

Write-Step 'Starting ClixSell POS from the staging folder'
Start-Process -FilePath (Join-Path $Path 'app\ClixSellPOS.exe') -ArgumentList "--config=`"$configFile`"" -WorkingDirectory (Join-Path $Path 'app')
Write-Host "Demo accounts: shini.cashier / Cashier-Pass-1, shini.admin / Admin-Pass-1, sysadmin / Admin12345"
Write-Host "Server log: $data\logs\server.log"
Write-Host "When finished: this script with -Stop, then delete $TrialRoot"
