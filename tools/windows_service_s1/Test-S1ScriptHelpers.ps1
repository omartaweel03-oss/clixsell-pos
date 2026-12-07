<#
.SYNOPSIS
  ClixSell P-A2.2 S1: regression tests of the cleanup logic - NO service, NO administrator rights needed.
.DESCRIPTION
  Runs the same helper functions Remove-ClixSellS1TestService.ps1 uses, with fake inputs, under the same
  Set-StrictMode 2.0, and checks every case:
    H-01  the original bug, reproduced: "$null.Count" fails under Set-StrictMode 2.0
    H-02  0 Java processes, service already uninstalled, port free  -> nothing left (no error)
    H-03  1 Java process (a single object, not a list)               -> 1 leftover naming its PID
    H-04  2 Java processes                                           -> 1 leftover naming both PIDs
    H-05  service still registered                                   -> leftover
    H-06  port still in use                                          -> leftover
    H-07  all three at once                                          -> 3 leftovers
    H-08  folder deletion: missing folder                            -> 'absent'
    H-09  folder WITHOUT the S1 marker                               -> 'kept-no-marker', NOT deleted
    H-10  marked folder while something still runs                   -> 'kept-still-running', NOT deleted
    H-11  marked folder, nothing left                                -> 'deleted'
    H-12  the real process query with a JAR path no process uses     -> 0, without error
  Folders are created only under %TEMP%\clixsell-s1-helper-test-<random> and removed at the end.
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File tools\windows_service_s1\Test-S1ScriptHelpers.ps1
#>
[CmdletBinding()] param()
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'S1.Common.ps1')
$fails = 0
function Check([string]$Id, [bool]$Ok, [string]$Detail) {
  if ($Ok) { Write-Ok "$Id $Detail" } else { $script:fails++; Write-Host "   FAIL $Id $Detail" -ForegroundColor Red }
}
function Fake-Process([int]$ProcessId) { [pscustomobject]@{ ProcessId = $ProcessId; Name = 'java.exe' } }

# H-01: the root cause, shown under the same strict mode
function Emit-Nothing { @() }
$x = Emit-Nothing   # intentional: reproduces the original bug (no @(...))
$threw = $false
try { $null = $x.Count } catch { $threw = $_.Exception.Message -like "*Count*" }
Check 'H-01' $threw 'a function returning an empty list gives $null; .Count on it fails under StrictMode 2.0 (the reported error)'
Check 'H-01b' (@(Emit-Nothing).Count -eq 0) '@(...) around the call gives 0 instead'

$svcNone = { $null }; $svcThere = { [pscustomobject]@{ Name = $S1ServiceId } }
$portFree = { $true }; $portBusy = { $false }

$l = Get-S1Leftovers $svcNone { } $portFree
Check 'H-02' ($l.Count -eq 0) "0 processes, no service, port free -> $($l.Count) leftovers"
$l = Get-S1Leftovers $svcNone { Fake-Process 4242 } $portFree
Check 'H-03' ($l.Count -eq 1 -and $l[0] -like '*4242*') "1 process -> '$($l -join ' | ')'"
$l = Get-S1Leftovers $svcNone { Fake-Process 11; Fake-Process 22 } $portFree
Check 'H-04' ($l.Count -eq 1 -and $l[0] -like '*11, 22*') "2 processes -> '$($l -join ' | ')'"
$l = Get-S1Leftovers $svcThere { } $portFree
Check 'H-05' ($l.Count -eq 1 -and $l[0] -like "service $S1ServiceId*") "service registered -> '$($l -join ' | ')'"
$l = Get-S1Leftovers $svcNone { } $portBusy
Check 'H-06' ($l.Count -eq 1 -and $l[0] -like "port $S1Port*") "port busy -> '$($l -join ' | ')'"
$l = Get-S1Leftovers $svcThere { Fake-Process 7 } $portBusy
Check 'H-07' ($l.Count -eq 3) "all three -> $($l.Count) leftovers"

$root = Join-Path $env:TEMP ("clixsell-s1-helper-test-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $root | Out-Null
try {
  Check 'H-08' ((Remove-S1TrialFolder (Join-Path $root 'missing') 0) -eq 'absent') 'missing folder -> absent'
  $plain = Join-Path $root 'not-a-test-folder'; New-Item -ItemType Directory -Path $plain | Out-Null
  Set-Content -Path (Join-Path $plain 'important.txt') -Value 'must survive'
  $r = Remove-S1TrialFolder $plain 0
  Check 'H-09' ($r -eq 'kept-no-marker' -and (Test-Path (Join-Path $plain 'important.txt'))) "no marker -> $r, file still there"
  $marked = Join-Path $root 'marked'; New-Item -ItemType Directory -Path $marked | Out-Null
  Set-Content -Path (Join-Path $marked $S1Marker) -Value 'test'
  $r = Remove-S1TrialFolder $marked 1
  Check 'H-10' ($r -eq 'kept-still-running' -and (Test-Path $marked)) "marked but something runs -> $r, kept"
  $r = Remove-S1TrialFolder $marked 0
  Check 'H-11' ($r -eq 'deleted' -and -not (Test-Path $marked)) "marked, nothing left -> $r"
} finally {
  Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}

$n = @(Get-S1JavaProcesses 'C:\no-such-folder\clixsell-backend.jar').Count
Check 'H-12' ($n -eq 0) "real process query, unused JAR path -> $n processes, no error"

Write-Host ''
if ($fails) { Write-Host "FAILED: $fails" -ForegroundColor Red; exit 1 }
Write-Host 'ALL HELPER CHECKS PASSED' -ForegroundColor Green
