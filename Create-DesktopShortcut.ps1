# Creates a Desktop shortcut for Master Prompter
$appDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$vbs = Join-Path $appDir 'Launch-MasterPrompter.vbs'
$desktop = [Environment]::GetFolderPath('Desktop')
$lnkPath = Join-Path $desktop 'Master Prompter.lnk'

$ws = New-Object -ComObject WScript.Shell
$sc = $ws.CreateShortcut($lnkPath)
$sc.TargetPath = 'wscript.exe'
$sc.Arguments = "`"$vbs`""
$sc.WorkingDirectory = $appDir
$sc.Description = 'Master Prompter - floating AI prompt enhancer bar'
$sc.IconLocation = (Join-Path $appDir 'MasterPrompter.ico')
$sc.Save()

Write-Host "Shortcut created: $lnkPath" -ForegroundColor Green
