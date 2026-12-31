# Starts the built exe from a temporary copy and answers Yes to its first-launch taskbar question.
# It adds a Start menu shortcut to that copy, so run it on a build server, not on your own PC.
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
$temp = Join-Path $env:TEMP "mp-exe-$([guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory $temp | Out-Null
Copy-Item (Join-Path $PSScriptRoot '..\MasterPrompter.exe'), (Join-Path $PSScriptRoot '..\categories.json') $temp
@{ version = 3; models = @(@{ id = 'test'; provider = 'ollama'; name = 'test'; model = 'test'; baseUrl = 'http://localhost'; apiKey = '' }); activeModelId = 'test' } |
    ConvertTo-Json -Depth 5 | Set-Content (Join-Path $temp 'config.json') -Encoding ASCII

function Find-Dialog($App) {
    $ofApp = New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ProcessIdProperty, $App.Id)
    $isDialog = New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ClassNameProperty, '#32770')
    for ($i = 0; $i -lt 40; $i++) {
        if ($App.HasExited) { throw 'The exe closed by itself.' }
        foreach ($window in [System.Windows.Automation.AutomationElement]::RootElement.FindAll('Children', $ofApp)) {
            $dialog = $window.FindFirst('Subtree', $isDialog)
            if ($dialog) { return $dialog }
        }
        Start-Sleep -Milliseconds 500
    }
    return $null
}
function Get-DialogText($Dialog) {
    $all = $Dialog.FindAll('Descendants', [System.Windows.Automation.Condition]::TrueCondition)
    return (@($all | ForEach-Object { $_.Current.Name }) -join ' | ')
}

$app = Start-Process (Join-Path $temp 'MasterPrompter.exe') -WorkingDirectory $temp -PassThru
try {
    $question = Find-Dialog $app
    if (-not $question) { throw 'The taskbar question did not appear.' }
    $text = Get-DialogText $question
    Write-Host "Question: $text"
    if ($text -notmatch 'pin Master Prompter to your taskbar') { throw 'A different dialog appeared.' }
    $yes = $question.FindFirst('Descendants', (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::AutomationIdProperty, '6')))
    $yes.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    Start-Sleep -Seconds 1
    $next = Find-Dialog $app
    Write-Host "After Yes: $(if ($next) { Get-DialogText $next } else { 'no dialog' })"
    if (-not (Test-Path (Join-Path ([Environment]::GetFolderPath('Programs')) 'Master Prompter.lnk'))) { throw 'No Start menu shortcut was made.' }
    if (-not (Get-Content (Join-Path $temp 'config.json') -Raw | ConvertFrom-Json).taskbarAsked) { throw 'The answer was not remembered.' }
    Write-Host 'Exe checks passed'
} finally {
    if (-not $app.HasExited) { $app.Kill() }
}
