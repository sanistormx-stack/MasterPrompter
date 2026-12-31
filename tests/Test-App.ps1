# Runs the real app from a temporary copy, with the model call and app-name prompt stubbed.
# Close Master Prompter first, then: powershell -STA -ExecutionPolicy Bypass -File tests\Test-App.ps1
# It replaces the text on your clipboard.
$ErrorActionPreference = 'Stop'
$failures = 0
function Check([string]$Name, [bool]$Ok) {
    if ($Ok) { Write-Host "PASS $Name" } else { Write-Host "FAIL $Name"; $script:failures++ }
}
function Wait-Ui([int]$Ms) {
    $frame = New-Object System.Windows.Threading.DispatcherFrame
    $timer = New-Object System.Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromMilliseconds($Ms)
    $timer.Add_Tick({ $timer.Stop(); $frame.Continue = $false }.GetNewClosure())
    $timer.Start()
    [System.Windows.Threading.Dispatcher]::PushFrame($frame)
}
function Wait-Job {
    for ($i = 0; $i -lt 100 -and $script:IsBusy; $i++) { Wait-Ui 100 }
    if ($script:IsBusy) { throw 'The model call did not finish within 10 seconds.' }
}
function Test-Press($Button) {
    $setPressed = [System.Windows.Controls.Primitives.ButtonBase].GetMethod('SetIsPressed', [System.Reflection.BindingFlags]'Instance,NonPublic')
    try {
        $setPressed.Invoke($Button, @($true)) | Out-Null
        Wait-Ui 150
        $transform = $Button.Template.FindName('Bd', $Button).RenderTransform
        $shrinks = $transform -is [System.Windows.Media.ScaleTransform] -and $transform.ScaleX -lt 1
        $setPressed.Invoke($Button, @($false)) | Out-Null
        return $shrinks
    } catch {
        Write-Host "  press error: $($_.Exception.GetBaseException().Message)"
        return $false
    }
}

$repo = Split-Path -Parent $PSScriptRoot
$temp = Join-Path ([System.IO.Path]::GetTempPath()) ('mp-test-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory $temp | Out-Null
Copy-Item (Join-Path $repo 'categories.json') $temp

# A saved local model keeps the first-launch dialog from opening
'{"version":3,"activeModelId":"m","models":[{"id":"m","provider":"ollama","modelName":"test"},{"broken":true}]}' |
    Set-Content (Join-Path $temp 'config.json') -Encoding ASCII

$source = [System.IO.File]::ReadAllText((Join-Path $repo 'MasterPrompter.ps1'))
$run = '$script:Window.ShowDialog() | Out-Null'
$ask = '(?s)\[Microsoft\.VisualBasic\.Interaction\]::InputBox\(.*?\)\.Trim\(\)'
if (-not $source.TrimEnd().EndsWith($run)) { throw 'The app no longer ends with ShowDialog; update this test.' }
if ([regex]::Matches($source, $ask).Count -ne 1) { throw 'The app-name prompt changed; update this test.' }
$source = [regex]::Replace($source.TrimEnd(), $ask, "'Word'")
$source = $source.Substring(0, $source.Length - $run.Length)
$app = Join-Path $temp 'MasterPrompter.ps1'
[System.IO.File]::WriteAllText($app, $source, (New-Object System.Text.UTF8Encoding($true)))
. $app

try {
    $script:CallAiScript = { 'result' }
    $script:Window.Show()
    Wait-Ui 500
    Check 'window opens' $script:Window.IsLoaded

    # Settings and keys
    Check 'broken model entry is skipped' (@($script:Config.models).Count -eq 1)
    $stored = Protect-ApiKey 'secret-key'
    Check 'API key is not stored as plain text' ($stored -notmatch 'secret-key')
    Check 'API key round trip' ((Unprotect-ApiKey $stored).Key -eq 'secret-key')
    Check 'damaged API key is reported' (Unprotect-ApiKey 'dpapi:AAAA').Corrupt
    Check 'short API key is rejected' (-not (Test-ApiKeyFormat 'openai' 'sk-1').Ok)
    Check 'key with spaces is rejected' (-not (Test-ApiKeyFormat 'openai' 'sk-1234567890 1234567890').Ok)
    Save-Config
    Check 'settings survive a save and reload' ((Load-Config).activeModelId -eq 'm')

    # Rewrite, undo and redo
    $script:PromptBox.Text = 'my draft'
    Start-Enhance -Mode 'rephrase'; Wait-Job
    Check 'rephrase inserts the result' ($script:PromptBox.Text -eq 'result')
    Undo-LastEnhance
    Check 'undo restores the draft' ($script:PromptBox.Text -eq 'my draft')
    Redo-LastChange
    Check 'redo reapplies the result' ($script:PromptBox.Text -eq 'result')
    Clear-AllPromptText
    Check 'clear empties the draft' ($script:PromptBox.Text -eq '')
    Undo-LastEnhance
    Check 'undo restores cleared text' ($script:PromptBox.Text -eq 'result')

    $script:PromptBox.Text = 'my draft'
    [System.Windows.Clipboard]::SetText('external text')
    Start-ExternalRephrase; Wait-Job
    Check 'external rephrase inserts the result' ($script:PromptBox.Text -eq 'result')
    Undo-LastEnhance
    Check 'one undo after external rephrase restores the draft' ($script:PromptBox.Text -eq 'my draft')

    # Press animations
    foreach ($name in 'CopyBtn', 'UndoBtn', 'RedoBtn', 'ClearBtn', 'RephraseBtn', 'ExternalRephraseBtn', 'NewModelBtn', 'EnhanceBtn') {
        Check "$name shrinks when pressed" (Test-Press $script:Window.FindName($name))
    }
    # Same press on a button without the transform, to prove the check above can fail
    $brokenXaml = [regex]::Replace($mainXaml.OuterXml, '<Border\.RenderTransform.*?</Border\.RenderTransform>', '')
    if ($brokenXaml -eq $mainXaml.OuterXml) { throw 'No press transform found to remove; update this test.' }
    $broken = [Windows.Markup.XamlReader]::Parse($brokenXaml)
    $broken.Show(); Wait-Ui 300
    Check 'press check catches a missing transform' (-not (Test-Press $broken.FindName('CopyBtn')))
    $broken.Close()

    Check 'app logged no errors' (-not (Test-Path $script:ErrorLogPath))
    if (Test-Path $script:ErrorLogPath) { Get-Content $script:ErrorLogPath }
} finally {
    $script:Window.Close()
    Remove-Item $temp -Recurse -Force
}
if ($failures) { Write-Host "$failures check(s) failed"; exit 1 }
Write-Host 'All checks passed'
