<#
.SYNOPSIS
  ClixSell P-A2.2 S1: automatic checks of the TEMPORARY test service (demo data only).
.DESCRIPTION
  S1-01 registered as ours, StartMode Manual (never starts with Windows)
  S1-02 starts; /api/health = UP (time recorded)
  S1-03 demo login and products through the service
  S1-04 exactly one java.exe of the trial runs (java.exe, not javaw.exe: needed for the graceful stop)
  S1-05 normal service stop = Spring Boot GRACEFUL shutdown (server.log lines), no forced kill, < 45 s
  S1-06 starts again; data still there (same product count)
  S1-07 crash: java.exe killed -> Windows restarts the service by itself (recovery action), /health UP again
  S1-08 after the crash: login and products still work (same count)
  S1-09 still Manual; stopped at the end (left stopped)
  Results: console and C:\ClixSell\service-test-s1\logs\S1-RESULTS.txt. Send that file.
#>
[CmdletBinding()] param()
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'S1.Common.ps1')
Assert-Administrator
$results = New-Object Collections.Generic.List[string]
$fails = 0
function Check([string]$Id, [bool]$Ok, [string]$Detail) {
  $line = '{0} {1} {2}' -f $(if ($Ok) { 'PASS' } else { 'FAIL' }), $Id, $Detail
  $results.Add($line)
  if ($Ok) { Write-Ok "$Id $Detail" } else { $script:fails++; Write-Host "   FAIL $Id $Detail" -ForegroundColor Red }
}
function Login-AndCount {
  for ($i = 0; $i -lt 60; $i++) {   # the demo profile adds its data just after /health answers
    try {
      $t = (Invoke-RestMethod -Method Post -Uri "$S1Base/auth/login" -ContentType 'application/json' -Body '{"username":"shini.cashier","password":"Cashier-Pass-1"}' -TimeoutSec 10).token
      $n = @(Invoke-RestMethod -Uri "$S1Base/products" -Headers @{ Authorization = "Bearer $t" } -TimeoutSec 10).Count
      if ($n -gt 0) { return $n }
    } catch { }
    Start-Sleep -Seconds 1
  }
  return 0
}
$jar = Join-Path $S1TrialRoot 'server\clixsell-backend.jar'
$log = Join-Path $S1TrialRoot 'logs\server.log'
function Count-LogLines([string]$Pattern) { if (Test-Path $log) { @(Select-String -Path $log -Pattern $Pattern).Count } else { 0 } }

$svc = Get-S1Service
if (-not $svc) { Stop-Build "The test service is not installed (Install-ClixSellS1TestService.ps1)." }
Assert-S1ServiceIsOurs $svc
Check 'S1-01' ($svc.StartMode -eq 'Manual') "StartMode=$($svc.StartMode) account=$($svc.StartName)"

if ($svc.State -ne 'Running') {
  $t = Get-Date; Start-Service -Name $S1ServiceId
  $up = Wait-S1Health 'UP' 180
  Check 'S1-02' $up "health UP after $([int]((Get-Date) - $t).TotalSeconds) s"
} else { Check 'S1-02' ((Get-S1Health) -eq 'UP') 'already running, health UP' }

$count = Login-AndCount
Check 'S1-03' ($count -gt 0) "demo login OK, $count products"

$procs = @(Get-S1JavaProcesses $jar)
Check 'S1-04' ($procs.Count -eq 1 -and $procs[0].Name -eq 'java.exe') "processes: $(@($procs | ForEach-Object { "$($_.Name)#$($_.ProcessId)" }) -join ', ')"

$beforeStart = Count-LogLines 'Commencing graceful shutdown'
$beforeDone = Count-LogLines 'Graceful shutdown complete'
$t = Get-Date; Stop-Service -Name $S1ServiceId; $secs = [int]((Get-Date) - $t).TotalSeconds
Start-Sleep -Seconds 2
$graceful = (Count-LogLines 'Commencing graceful shutdown') -gt $beforeStart -and (Count-LogLines 'Graceful shutdown complete') -gt $beforeDone
Check 'S1-05' ($graceful -and $secs -lt 45 -and @(Get-S1JavaProcesses $jar).Count -eq 0) "graceful lines in server.log: $graceful, stop took $secs s"

$t = Get-Date; Start-Service -Name $S1ServiceId
$up = Wait-S1Health 'UP' 180
$count2 = Login-AndCount
Check 'S1-06' ($up -and $count2 -eq $count) "UP after $([int]((Get-Date) - $t).TotalSeconds) s, products $count2 (before: $count)"

$old = @(Get-S1JavaProcesses $jar)
if ($old.Count -eq 1) {
  Stop-Process -Id $old[0].ProcessId -Force     # simulated crash of the server process
  $t = Get-Date
  $gone = Wait-S1Health 'GONE' 30
  $back = Wait-S1Health 'UP' 180
  $new = @(Get-S1JavaProcesses $jar)
  Check 'S1-07' ($gone -and $back -and $new.Count -eq 1 -and $new[0].ProcessId -ne $old[0].ProcessId) "restarted by Windows in $([int]((Get-Date) - $t).TotalSeconds) s (pid $($old[0].ProcessId) -> $(@($new.ProcessId) -join ','))"
  $count3 = Login-AndCount
  Check 'S1-08' ($count3 -eq $count) "after the crash: products $count3 (before: $count)"
} else { Check 'S1-07' $false "expected one java.exe before the crash test, found $($old.Count)"; Check 'S1-08' $false 'not run' }

Stop-Service -Name $S1ServiceId -ErrorAction SilentlyContinue
$svc = Get-S1Service
Check 'S1-09' ($svc.StartMode -eq 'Manual' -and $svc.State -eq 'Stopped') "end: StartMode=$($svc.StartMode) State=$($svc.State)"

$file = Join-Path $S1TrialRoot 'logs\S1-RESULTS.txt'
$head = @("ClixSell P-A2.2 S1 service test - $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')", "service: $S1ServiceId  port: $S1Port  trial: $S1TrialRoot",
  "Windows: $((Get-CimInstance Win32_OperatingSystem).Caption) $((Get-CimInstance Win32_OperatingSystem).Version)", '')
Write-Utf8NoBom $file ((($head + $results + @('', "FAILED: $fails")) -join "`r`n") + "`r`n")
Write-Host "`nResults: $file" -ForegroundColor $(if ($fails) { 'Red' } else { 'Green' })
if ($fails) { exit 1 }
