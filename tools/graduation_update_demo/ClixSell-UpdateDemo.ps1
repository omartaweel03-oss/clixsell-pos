<#
.SYNOPSIS
  ClixSell POS - guided menu for the graduation automatic-update demonstration (1.0.0 build 1 -> 1.0.1 build 2).
.DESCRIPTION
  One window, numbered choices. Every choice says what it does BEFORE it runs:
    [READ-ONLY]         looks only, changes nothing.
    [YOUR FOLDER ONLY]  writes only inside the demo folder (Documents\ClixSellUpdateDemo); no administrator.
    [CHANGES SYSTEM]    changes ClixSell's update settings or services; needs an administrator PowerShell and you
                        must type YES. Nothing system-changing ever runs without that confirmation.
  It runs the same toolkit scripts that the disposable Windows CI test ran (run 49863799942: 96/96 passed).
  Important (review 2026-12-17):
    - The OLD 03d38cc build has NO update panel in the app: follow the update with choices 6 and 7 here.
    - Starting the feed (choice 5) is what lets the update INSTALL, once TEST updates are enabled (choice 4) and
      the store is quiet. It is not only a preview.
    - Choice 9 only turns automatic updates off again. It does NOT go back to the old version.
    - Never reinstall an older build over a store that a newer version has already updated (or migrated). To
      repeat the demonstration, use a fresh disposable computer / virtual machine snapshot.
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\ClixSell-UpdateDemo.ps1
#>
[CmdletBinding()]
param(
  [string]$ReleaseZip = '',
  [string]$OldInstaller = '',
  [string]$DemoDir = (Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'ClixSellUpdateDemo'),
  # published values (ClixSell_Latest_CI_And_Download_Links.txt): the tested demonstration source and target
  [string]$ReleaseSha256 = 'a36aced4e89dede8d83b9f543f99685ec4cfa80d41c1e7708f728c6376cc121f',
  [string]$OldInstallerSha256 = '102bd694ed653f5978e5a3fb9d84330180ca07160c1c6cf66f6084480f26fdc1',
  [int]$ExpectedBuild = 2,
  [string]$ExpectedCommit = '7464511c338e8285088de754a8e121021296a1ad',
  [int]$Port = 18765
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ClixSellUpdateDemo.Common.ps1')
$DemoDir = Assert-CxDemoDir $DemoDir

function Ask-File([string]$Prompt, [string]$Current) {
  if ($Current -and (Test-Path -LiteralPath $Current -PathType Leaf)) { return (Resolve-Path -LiteralPath $Current).Path }
  $p = (Read-Host $Prompt).Trim('"', ' ')
  if (-not $p -or -not (Test-Path -LiteralPath $p -PathType Leaf)) { Write-CxBad "file not found: $p"; return '' }
  return (Resolve-Path -LiteralPath $p).Path
}

function Confirm-Change([string]$What) {
  Write-Host ''
  Write-Host "  [CHANGES SYSTEM] $What" -ForegroundColor Yellow
  if (-not (Test-CxAdmin)) { Write-CxBad 'open PowerShell as administrator (right click > Run as administrator) for this choice'; return $false }
  return ((Read-Host '  Type YES to continue (anything else cancels)') -ceq 'YES')
}

function Run-Tool([string]$Script, [string[]]$ToolArgs) {
  $path = Join-Path $PSScriptRoot $Script
  & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $path @ToolArgs
  $code = $LASTEXITCODE
  Write-Host ''
  if ($code -eq 0) { Write-CxOk "$Script finished (exit 0)" } else { Write-CxWarn "$Script finished with exit $code (read the messages above)" }
  return $code
}

while ($true) {
  Write-Host ''
  Write-Host '=============== ClixSell update demonstration ===============' -ForegroundColor Cyan
  Write-Host ' 1. Inspect the current installation              [READ-ONLY]'
  Write-Host ' 2. Verify the downloaded files (SHA-256)          [READ-ONLY]'
  Write-Host ' 3. Prepare the local TEST update feed             [YOUR FOLDER ONLY]'
  Write-Host ' 4. Enable TEST updates (one time)                 [CHANGES SYSTEM]'
  Write-Host ' 5. Start the local feed: the update WILL INSTALL  [CAN INSTALL THE UPDATE]'
  Write-Host '    when TEST updates are on and the store is quiet'
  Write-Host ' 6. Monitor progress                               [READ-ONLY]'
  Write-Host ' 7. Verify the update and data integrity           [READ-ONLY]'
  Write-Host ' 8. Stop the local feed                            [YOUR FOLDER ONLY]'
  Write-Host ' 9. Turn automatic updates OFF again               [CHANGES SYSTEM]'
  Write-Host '    (keeps the installed version: NOT a downgrade)'
  Write-Host ' 0. Exit'
  $c = Read-Host 'Choice'
  try {
    switch ($c) {
      '1' { [void](Run-Tool '1-Inspect-ClixSellUpdate.ps1' @()); [void](Run-Tool '2-Test-ClixSellUpdateReadiness.ps1' @()) }
      '2' {
        $script:ReleaseZip = Ask-File 'Path of ClixSell-1.0.1-7464511.zip' $ReleaseZip
        $script:OldInstaller = Ask-File 'Path of the OLD ClixSell_Setup.exe (03d38cc)' $OldInstaller
        foreach ($pair in @(@($ReleaseZip, $ReleaseSha256, 'release package'), @($OldInstaller, $OldInstallerSha256, 'old installer'))) {
          if (-not $pair[0]) { continue }
          $got = Get-CxSha256 $pair[0]
          if ($got -eq $pair[1]) { Write-CxOk "$($pair[2]) SHA-256 matches ($got)" } else { Write-CxBad "$($pair[2]) SHA-256 is $got, expected $($pair[1]): download it again" }
        }
      }
      '3' {
        $script:ReleaseZip = Ask-File 'Path of ClixSell-1.0.1-7464511.zip' $ReleaseZip
        if ($ReleaseZip) {
          Write-CxInfo "writes only into $DemoDir (TEST key, feed folder); changes nothing in ClixSell or Windows"
          [void](Run-Tool '3-New-ClixSellDemoUpdateFeed.ps1' @('-ReleaseZip', $ReleaseZip, '-ExpectedSha256', $ReleaseSha256, '-DemoDir', $DemoDir, '-Port', "$Port"))
        }
      }
      '4' {
        $script:OldInstaller = Ask-File 'Path of the OLD ClixSell_Setup.exe (03d38cc)' $OldInstaller
        if ($OldInstaller -and (Confirm-Change 'Re-runs the SAME 03d38cc setup as a repair with the TEST update settings: writes config\updater.json and config\update-test-trust.json (public key only), restarts the ClixSell services. Data is not touched. Close every cash shift first. Undo: choice 9.')) {
          [void](Run-Tool '4-Enable-ClixSellTestUpdates.ps1' @('-Method', 'Setup', '-Installer', $OldInstaller, '-InstallerSha256', $OldInstallerSha256, '-DemoDir', $DemoDir, '-Port', "$Port", '-Confirm', 'YES'))
        }
      }
      '5' {
        Write-CxInfo 'starts the local feed on 127.0.0.1 only (no administrator, no firewall rule)'
        Write-CxWarn 'if TEST updates are enabled (choice 4), the updater WILL INSTALL the new version once the store is quiet (no open shift, 10 min without sales). Close the feed with choice 8 to stop offering it.'
        if ((Read-Host '  Type YES to start the feed (anything else cancels)') -ceq 'YES') {
          [void](Run-Tool '5-Start-ClixSellDemoFeed.ps1' @('-DemoDir', $DemoDir, '-Port', "$Port"))
          [void](Run-Tool '2-Test-ClixSellUpdateReadiness.ps1' @())
        } else { Write-CxInfo 'cancelled: the feed was not started' }
      }
      '6' { [void](Run-Tool 'Watch-ClixSellUpdate.ps1' @('-Minutes', '30')) }
      '7' { [void](Run-Tool 'Test-ClixSellAfterUpdate.ps1' @('-ExpectedBuild', "$ExpectedBuild", '-ExpectedCommit', $ExpectedCommit)) }
      '8' { [void](Run-Tool '6-Stop-ClixSellDemoFeed.ps1' @('-DemoDir', $DemoDir)) }
      '9' {
        if (Confirm-Change 'Moves config\updater.json and config\update-test-trust.json into the demo folder (kept, not deleted) and restarts the updater: automatic updates are DISABLED again. The installed version STAYS (this is not a downgrade; never reinstall an older build over an updated store).') {
          [void](Run-Tool 'Restore-ClixSellProductionUpdates.ps1' @('-DemoDir', $DemoDir, '-Confirm', 'YES'))
        }
      }
      '0' { return }
      default { Write-CxWarn 'choose 0-9' }
    }
  } catch {
    Write-CxBad $_.Exception.Message
  }
}
