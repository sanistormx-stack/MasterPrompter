# Runs the real app from a temporary copy, with the model call stubbed.
# Close Master Prompter first, then: powershell -STA -ExecutionPolicy Bypass -File tests\Test-App.ps1
# It opens small test windows and uses your clipboard. Add -ScreenshotDir <folder> to save pictures of the window.
param([string]$ScreenshotDir)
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

function Save-Screenshot([string]$Name) {
    if (-not $ScreenshotDir) { return }
    $bitmap = New-Object System.Windows.Media.Imaging.RenderTargetBitmap(
        [int]($script:Window.ActualWidth * 2), [int]($script:Window.ActualHeight * 2), 192, 192, [System.Windows.Media.PixelFormats]::Pbgra32)
    $bitmap.Render($script:Window)
    $encoder = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
    $encoder.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($bitmap))
    New-Item -ItemType Directory $ScreenshotDir -Force | Out-Null
    $file = [System.IO.File]::Create((Join-Path (Resolve-Path $ScreenshotDir) "$Name.png"))
    try { $encoder.Save($file) } finally { $file.Close() }
}
# Opens another program, presses Rephrase from Other App and returns the text it picked up
function Get-PickedUpText([string]$Kind) {
    $script:PromptBox.Text = 'my draft'
    $child = Start-Process powershell -PassThru -ArgumentList '-NoProfile', '-STA', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSScriptRoot\Source-Window.ps1`"", $Kind
    try {
        for ($i = 0; $i -lt 100; $i++) {
            Wait-Ui 100
            $hwnd = [MasterPrompterNative.Win32]::FindSourceWindow([uint32]$PID)
            if ([MasterPrompterNative.Win32]::WindowTitle($hwnd) -eq "Source $Kind") { break }
        }
        Wait-Ui 500
        Start-ExternalRephrase; Wait-Job
        if ($script:PromptBox.Text -ne 'result') {
            Write-Host "  $Kind window: $($script:StatusHint.Text)"
            return ''
        }
        return [string]$script:Received.Text
    } finally { $child.Kill(); $child.WaitForExit() }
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
if (-not $source.TrimEnd().EndsWith($run)) { throw 'The app no longer ends with ShowDialog; update this test.' }
$source = $source.TrimEnd()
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

    # Layout and pin button
    foreach ($size in @(720, 500), @(800, 540)) {
        $script:Window.Width = $size[0]; $script:Window.Height = $size[1]; Wait-Ui 300
        foreach ($name in 'CategoryCombo', 'ModelCombo', 'NewModelBtn', 'UndoBtn', 'CopyBtn', 'RephraseBtn', 'ExternalRephraseBtn', 'EnhanceBtn', 'ClearBtn') {
            $control = $script:Window.FindName($name)
            $clip = [System.Windows.Controls.Primitives.LayoutInformation]::GetLayoutClip($control)
            Check "$name is not cut off at $($size -join 'x')" ($null -eq $clip)
        }
        Save-Screenshot "pinned-$($size -join 'x')"
    }
    $script:Config.pinned = $true; Sync-PinUI
    Check 'pinned is green' ($script:PinBtn.Foreground.Color.ToString() -eq '#FF59D6A0')
    $script:Config.pinned = $false; Sync-PinUI
    Check 'not pinned is red' ($script:PinBtn.Foreground.Color.ToString() -eq '#FFF87171')
    Wait-Ui 100
    Save-Screenshot 'not-pinned'

    # Rephrase from Other App. The stubbed model records the text and the task it was given.
    $script:Received = [hashtable]::Synchronized(@{ Text = ''; Task = '' })
    [AppDomain]::CurrentDomain.SetData('MpReceived', $script:Received)
    $script:CallAiScript = {
        param($Provider, $ApiKey, $Model, $BaseUrl, $Temperature, $MaxTokens, $SystemPrompt, $UserText, $Task)
        $received = [AppDomain]::CurrentDomain.GetData('MpReceived')
        $received.Text = $UserText; $received.Task = $Task; $received.System = $SystemPrompt
        'result'
    }
    [System.Windows.Forms.Clipboard]::SetText('my clipboard')
    Check 'selected text is picked up' ((Get-PickedUpText 'selection') -eq 'second')
    Check 'rephrase is not asked to expand the text' ($script:Received.Task -like 'Rephrase the text*')
    Undo-LastEnhance
    Check 'one undo after external rephrase restores the draft' ($script:PromptBox.Text -eq 'my draft')
    Check 'whole field is picked up without a selection' ((Get-PickedUpText 'field') -eq 'first second')
    Check 'text is copied from apps that hide it' ((Get-PickedUpText 'copy') -eq 'copied text')
    Check 'clipboard is restored' ([System.Windows.Forms.Clipboard]::GetText() -eq 'my clipboard')
    Check 'password field is not read' ((Get-PickedUpText 'password') -eq '')
    Check 'draft is kept when nothing is found' ($script:PromptBox.Text -eq 'my draft')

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
