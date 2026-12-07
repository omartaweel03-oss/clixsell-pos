<#
.SYNOPSIS
  ClixSell P-A2.2 S2: PREVIEW of the production service definition. Writes ONE file and nothing else.
.DESCRIPTION
  Fills ClixSellServer.xml.template for the given folders, runs every safety check
  (Test-ClixSellServiceXml) and writes the result to -OutFile so it can be read and reviewed.
  It does NOT install, register, start or change anything in Windows. The installer (P-A2.4) will use
  the same New-ClixSellServiceXml function.
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File tools\windows_service\New-ClixSellServiceConfig.ps1 -OutFile $env:TEMP\ClixSellServer.preview.xml
#>
[CmdletBinding()]
param(
  [string]$AppDir = 'C:\Program Files\ClixSell',
  [string]$DataDir = 'C:\ProgramData\ClixSell',
  [ValidateSet('127.0.0.1', '0.0.0.0')][string]$BindAddress = '127.0.0.1',
  [int]$Port = 8080,
  [Parameter(Mandatory = $true)][string]$OutFile
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
. (Join-Path $PSScriptRoot 'ClixSellService.Common.ps1')
if ([IO.Path]::GetFileName($OutFile) -ieq 'ClixSellServer.xml') {
  throw 'Use another file name: a file named ClixSellServer.xml next to the service program would be read by WinSW.'
}
$xml = New-ClixSellServiceXml $AppDir $DataDir $BindAddress $Port
[IO.File]::WriteAllText($OutFile, $xml, (New-Object Text.UTF8Encoding $false))
Write-Host "Valid service definition written to $OutFile (nothing was installed)." -ForegroundColor Green
