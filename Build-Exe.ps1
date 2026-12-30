# Compiles MasterPrompter.ps1 into MasterPrompter.exe with custom icon (requires ps2exe)
# Run in PowerShell: .\Build-Exe.ps1

$ErrorActionPreference = 'Stop'
$appDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$src = Join-Path $appDir 'MasterPrompter.ps1'
$out = Join-Path $appDir 'MasterPrompter.exe'
$ico = Join-Path $appDir 'MasterPrompter.ico'

if (-not (Test-Path $ico)) {
    throw "Missing icon file: $ico"
}

if (-not (Get-Module -ListAvailable -Name ps2exe)) {
    Write-Host 'Installing ps2exe module for current user...' -ForegroundColor Yellow
    Install-Module -Name ps2exe -Scope CurrentUser -Force
}

Import-Module ps2exe

Invoke-PS2EXE `
    -inputFile $src `
    -outputFile $out `
    -iconFile $ico `
    -title 'Master Prompter' `
    -product 'Master Prompter' `
    -description 'Intent-driven AI prompt composer' `
    -version '3.0.0.0' `
    -noConsole `
    -STA `
    -requireAdmin:$false

Write-Host "Built: $out" -ForegroundColor Green
pause