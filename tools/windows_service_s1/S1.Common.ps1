# ClixSell P-A2.2 S1 - shared settings and safety checks of the TEMPORARY test service scripts.
# Dot-sourced. Windows PowerShell 5.1 / PowerShell 7. Reuses the release helpers of P-A2.1.

. (Join-Path $PSScriptRoot '..\windows_release\ClixSellRelease.Common.ps1')

# Fixed, deliberately distinct from anything a real installation will use:
$script:S1ServiceId   = 'ClixSellS1Test'                                   # never "ClixSellServer"
$script:S1ServiceName = 'ClixSell S1 TEST service (temporary - remove after the test)'
$script:S1Port        = 8480                                               # not 8080/8180/8280/8380
$script:S1TrialRoot   = 'C:\ClixSell\service-test-s1'
$script:S1Marker      = 'DISPOSABLE-S1-SERVICE-TEST.txt'
$script:S1Base        = "http://127.0.0.1:$($script:S1Port)/api"

function Assert-Administrator {
  $id = [Security.Principal.WindowsIdentity]::GetCurrent()
  $isAdmin = (New-Object Security.Principal.WindowsPrincipal $id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
  if (-not $isAdmin) { Stop-Build 'Run this in PowerShell opened "as Administrator" (needed to register / remove a Windows service).' }
}

# The test service as Windows sees it (or $null).
function Get-S1Service { Get-CimInstance Win32_Service -Filter "Name='$($script:S1ServiceId)'" -ErrorAction SilentlyContinue }

# Only ever act on a service that is OURS: its executable must be the WinSW copy inside the trial folder.
function Assert-S1ServiceIsOurs($svc) {
  $expected = Join-Path $script:S1TrialRoot "service\$($script:S1ServiceId).exe"
  if ($svc -and ($svc.PathName -notlike "*$expected*")) {
    Stop-Build "A service named $($script:S1ServiceId) exists but runs '$($svc.PathName)', not $expected. Not touching it."
  }
}

function Test-S1TrialFolder {
  (Test-Path -LiteralPath $script:S1TrialRoot) -and (Test-Path -LiteralPath (Join-Path $script:S1TrialRoot $script:S1Marker))
}

function Test-PortFree([int]$Port) {
  try { $l = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, $Port); $l.Start(); $l.Stop(); return $true } catch { return $false }
}

# GET /api/health -> 'UP', 'DOWN' or $null (no answer).
function Get-S1Health {
  try { return (Invoke-RestMethod -Uri "$($script:S1Base)/health" -TimeoutSec 3).status } catch { return $null }
}

function Wait-S1Health([string]$Want = 'UP', [int]$Seconds = 120) {
  for ($i = 0; $i -lt $Seconds; $i++) {
    $h = Get-S1Health
    if (($Want -eq 'UP' -and $h -eq 'UP') -or ($Want -eq 'GONE' -and -not $h)) { return $true }
    Start-Sleep -Seconds 1
  }
  return $false
}

# The java.exe process(es) running the trial's JAR (the child of the WinSW service).
# IMPORTANT - always call it as  @(Get-S1JavaProcesses ...) : PowerShell unrolls what a function returns,
# so 0 processes arrive as $null and 1 process as a single object; with Set-StrictMode 2.0 (inherited
# from ClixSellRelease.Common.ps1) "$null.Count" then fails ("The property 'Count' cannot be found").
function Get-S1JavaProcesses([string]$Jar) {
  Get-CimInstance Win32_Process -Filter "Name='java.exe' OR Name='javaw.exe'" |
    Where-Object { $_.CommandLine -and $_.CommandLine.Contains("--server.port=$($script:S1Port)") -and $_.CommandLine.Contains($Jar) }
}

# What is still left after removal: a list of texts (empty = nothing left). The three probes are passed in
# so the decision can be tested without a service (Test-S1ScriptHelpers.ps1).
#   $ServiceProbe -> the service object or $null;  $ProcessProbe -> 0, 1 or more process objects;
#   $PortFreeProbe -> $true when the port is free.
function Get-S1Leftovers([scriptblock]$ServiceProbe, [scriptblock]$ProcessProbe, [scriptblock]$PortFreeProbe) {
  $left = New-Object Collections.Generic.List[string]
  if (& $ServiceProbe) { $left.Add("service $($script:S1ServiceId) still registered (Windows removes it after every open Services window is closed)") }
  $java = @(& $ProcessProbe)
  if ($java.Count -gt 0) { $left.Add("java process(es) still running: $(@($java | ForEach-Object { $_.ProcessId }) -join ', ')") }
  if (-not (& $PortFreeProbe)) { $left.Add("port $($script:S1Port) still in use") }
  , $left   # the unary comma keeps an EMPTY list a list for the caller
}

# Deletes a trial folder only when it is an S1 test folder (marker file) and nothing is left running.
# Returns what happened: 'absent', 'deleted', 'kept-no-marker' or 'kept-still-running'.
function Remove-S1TrialFolder([string]$Path, [int]$LeftoverCount) {
  if (-not (Test-Path -LiteralPath $Path)) { return 'absent' }
  if (-not (Test-Path -LiteralPath (Join-Path $Path $script:S1Marker))) { return 'kept-no-marker' }
  if ($LeftoverCount -gt 0) { return 'kept-still-running' }
  Remove-Item -LiteralPath $Path -Recurse -Force
  return 'deleted'
}
