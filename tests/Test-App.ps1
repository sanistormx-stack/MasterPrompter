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
        # The animation starts on the next drawn frame, which can be late on a busy machine
        for ($i = 0; $i -lt 20; $i++) {
            Wait-Ui 50
            $transform = $Button.Template.FindName('Bd', $Button).RenderTransform
            $shrinks = $transform -is [System.Windows.Media.ScaleTransform] -and $transform.ScaleX -lt 1
            if ($shrinks) { break }
        }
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
# Real mouse input: press on the tab, move by $Pixels and release
function Move-Mouse([int]$Pixels) {
    $start = $script:EdgeTab.PointToScreen((New-Object System.Windows.Point(15, 40)))
    $mouse::SetCursorPos($start.X, $start.Y) | Out-Null; Wait-Ui 100
    $mouse::mouse_event(2, 0, 0, 0, [IntPtr]::Zero); Wait-Ui 100
    for ($i = 1; $i -le 5; $i++) { $mouse::SetCursorPos($start.X, $start.Y + $Pixels * $i / 5) | Out-Null; Wait-Ui 50 }
    $mouse::mouse_event(4, 0, 0, 0, [IntPtr]::Zero); Wait-Ui 700
}
function Get-SourceTitle { [MasterPrompterNative.Win32]::WindowTitle([MasterPrompterNative.Win32]::FindSourceWindow([uint32]$PID)) }
# Opens another program, runs the test against it and closes it again
function Use-SourceApp([string]$Kind, [scriptblock]$Test) {
    $script:PromptBox.Text = 'my draft'
    $script:Received.Text = ''
    if ($Kind -like 'web*') {
        $page = ([Uri](Join-Path $PSScriptRoot "$Kind.html")).AbsoluteUri
        $browser = @("$env:ProgramFiles\Google\Chrome\Application\chrome.exe", "${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe") | Where-Object { Test-Path $_ } | Select-Object -First 1
        if (-not $browser) { throw 'Chrome or Edge is needed for the web page checks.' }
        $child = Start-Process $browser -PassThru -ArgumentList '--no-first-run', '--no-default-browser-check', "--user-data-dir=`"$temp\$Kind`"", '--new-window', $page
    } else {
        $child = Start-Process powershell -PassThru -ArgumentList '-NoProfile', '-STA', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSScriptRoot\Source-Window.ps1`"", $Kind
    }
    try {
        for ($i = 0; $i -lt 150 -and (Get-SourceTitle) -notlike "Source $Kind*"; $i++) { Wait-Ui 100 }
        Wait-Ui 700
        & $Test
    } finally {
        cmd /c "taskkill /PID $($child.Id) /T /F >nul 2>&1"
        Wait-Ui 500
    }
}
function Get-PickedUpText([string]$Mode = 'external-rephrase') {
    $script:ExternalChoice = $null
    Start-ExternalAction -Mode $Mode -Button $script:ExternalRephraseBtn; Wait-Job
    if ($script:PromptBox.Text -ne 'result') { 
        Write-Host "  status: $($script:StatusHint.Text)"
        if ($script:ExternalChoice) { $script:ExternalChoice.Boxes | ForEach-Object { Write-Host "  offered: $($_.Text) | $($_.Element.Current.ClassName) | $($_.Element.Current.Name)" } }
        return ''
    }
    return [string]$script:Received.Text
}
# The test windows show their current text in the title
function Test-PutBack([string]$Name, [string]$Expected) {
    Send-TextToApp
    Wait-Ui 300
    $title = Get-SourceTitle
    Write-Host "  title: $title | status: $($script:StatusHint.Text)"
    Check $Name ($title -like "*: $Expected*")
}

$repo = Split-Path -Parent $PSScriptRoot
$temp = Join-Path ([System.IO.Path]::GetTempPath()) ('mp-test-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory $temp | Out-Null
Copy-Item (Join-Path $repo 'categories.json') $temp

# A saved local model keeps the first-launch dialog from opening
'{"version":3,"activeModelId":"m","assistVisible":true,"window":{"width":800,"height":580},"models":[{"id":"m","provider":"ollama","modelName":"test"},{"broken":true}]}' |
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
    Check 'old settings open at the compact size' ($script:Window.Width -eq 460 -and $script:Window.Height -eq 380)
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

    # Green pulse
    Show-DoneGlow; Wait-Ui 600
    Check 'green pulse shows' ($script:DoneGlow.Opacity -gt 0.3)
    Save-Screenshot 'result-ready'
    Wait-Ui 1500
    Check 'green pulse fades out' ($script:DoneGlow.Opacity -eq 0)

    # Assist and hide to side
    Write-Host "  Windows animations on: $([System.Windows.SystemParameters]::ClientAreaAnimation)"
    $before = $script:Window.Height
    Switch-Assist; Wait-Ui 400
    Check 'window grows for the Assist panel' ($script:Window.Height -gt $before -and $script:AssistPanel.IsVisible)
    Save-Screenshot 'assist-open'
    Switch-Assist; Wait-Ui 400
    Check 'window shrinks when Assist closes' ($script:Window.Height -eq $before)
    $area = Get-ScreenArea
    $script:Config.pinned = $false; Sync-PinUI
    foreach ($side in 'left', 'right') {
        $script:Window.Left = if ($side -eq 'left') { $area.Left + 40 } else { $area.Right - 520 }
        Wait-Ui 100
        $place = $script:Window.Left, $script:Window.Top, $script:Window.ActualWidth, $script:Window.ActualHeight
        Hide-ToSide; Wait-Ui 700
        $edge = if ($side -eq 'left') { $script:Window.Left -eq $area.Left } else { [math]::Abs($script:Window.Left + $script:Window.ActualWidth - $area.Right) -lt 1 }
        Check "hides to the $side with a visible tab" ($edge -and $script:EdgeTab.IsVisible -and $script:Window.ActualWidth -le 40 -and -not $script:MainPanel.IsVisible)
        Check "tab on the $side stays on top" $script:Window.Topmost
        Save-Screenshot "tab-$side"
        Show-FromSide; Wait-Ui 700
        $now = $script:Window.Left, $script:Window.Top, $script:Window.ActualWidth, $script:Window.ActualHeight
        Check "comes back from the $side to the same place and size" (($now -join ' ') -eq ($place -join ' ') -and $script:MainPanel.IsVisible)
        Check "pin setting is kept after the $side" (-not $script:Window.Topmost)
    }

    $mouse = Add-Type -Name Mouse -Namespace Test -PassThru -MemberDefinition '[DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y); [DllImport("user32.dll")] public static extern void mouse_event(uint flags, uint x, uint y, uint data, IntPtr extra);'

    # Themes and custom colours
    Check 'taskbar question is skipped when run from source' (-not $script:Config.taskbarAsked)
    Open-SettingsMenu; Wait-Ui 200
    Check 'settings menu offers themes' ($script:SettingsMenu.Items.Count -eq 2)
    $script:SettingsMenu.IsOpen = $false
    $script:Window.Left = $area.Left + 20; $script:Window.Top = $area.Top + 20
    Open-ThemeWindow; Wait-Ui 400
    $ui = $script:ThemeUI
    foreach ($name in $script:Themes.Keys) {
        $script:Config.theme = $name; $script:Config.customColorsOn = $false; Update-Theme; Wait-Ui 150
        $expected = $script:Themes[$name]
        Check "$name theme colours the window" ((Get-PartColor 'CardBorder' 'Background').ToString() -eq "#FF$($expected[0].Substring(1))" -and (Get-PartColor 'EnhanceBtn' 'Background').ToString() -eq "#FF$($expected[7].Substring(1))")
        Save-Screenshot "theme-$name"
    }
    $script:Config.theme = 'Midnight'; Update-Theme

    Set-PickMode $true
    $spot = $script:RephraseBtn.PointToScreen((New-Object System.Windows.Point(20, 10)))
    $mouse::SetCursorPos($spot.X, $spot.Y) | Out-Null; Wait-Ui 200
    Check 'picking outlines the part' ($script:PickOutline.IsVisible -and [math]::Abs($script:PickOutline.Width - $script:RephraseBtn.ActualWidth) -lt 1)
    $script:PromptBox.Text = 'my draft'
    $mouse::mouse_event(2, 0, 0, 0, [IntPtr]::Zero); Wait-Ui 50; $mouse::mouse_event(4, 0, 0, 0, [IntPtr]::Zero); Wait-Ui 300
    Check 'clicking chooses the part without pressing it' ($ui.Part -eq 'RephraseBtn' -and -not $script:IsBusy -and $script:PromptBox.Text -eq 'my draft' -and -not $script:PickMode)
    $ui.Hex.Text = '#FF8800'
    Check 'hex code colours only that part' ((Get-PartColor 'RephraseBtn' 'Background').ToString() -eq '#FFFF8800' -and (Get-PartColor 'NewModelBtn' 'Background').ToString() -eq '#FF171D28')
    Check 'hex code fills in RGB' ("$($ui.Red.Text) $($ui.Green.Text) $($ui.Blue.Text)" -eq '255 136 0')
    $ui.Text.IsChecked = $true
    $ui.Red.Text = '10'; $ui.Green.Text = '20'; $ui.Blue.Text = '30'
    Check 'RGB values colour the text' ((Get-PartColor 'RephraseBtn' 'Text').ToString() -eq '#FF0A141E')
    $ui.Red.Text = '999'
    Check 'wrong values change nothing' ((Get-PartColor 'RephraseBtn' 'Text').ToString() -eq '#FF0A141E')
    Check 'codes are understood' ((ConvertTo-Color 'rgb(1, 2, 3)').ToString() -eq '#FF010203' -and (ConvertTo-Color 'f80').ToString() -eq '#FFFF8800' -and $null -eq (ConvertTo-Color 'red-ish'))

    Select-Part 'EnhanceBtn' 'Background'
    $spot = $ui.Wheel.PointToScreen((New-Object System.Windows.Point(170, 90)))
    $mouse::SetCursorPos($spot.X, $spot.Y) | Out-Null; Wait-Ui 100
    $mouse::mouse_event(2, 0, 0, 0, [IntPtr]::Zero); Wait-Ui 100; $mouse::mouse_event(4, 0, 0, 0, [IntPtr]::Zero); Wait-Ui 200
    $color = Get-PartColor 'EnhanceBtn' 'Background'
    Check 'clicking the right side of the wheel gives red' ($color.R -gt 240 -and $color.G -lt 60 -and $color.B -lt 60)
    $ui.Bright.Value = 50; Wait-Ui 50
    Check 'brightness darkens the colour' ([math]::Abs((Get-PartColor 'EnhanceBtn' 'Background').R - 128) -le 2)
    Save-Screenshot 'custom-colours'
    $main = $script:Window; $script:Window = $ui.Window; Save-Screenshot 'theme-window'; $script:Window = $main
    $saved = Load-Config
    Check 'custom colours are saved' ($saved.customColorsOn -and $saved.customColors['RephraseBtn.Background'] -eq '#FF8800')
    $ui.ResetAll.RaiseEvent((New-Object System.Windows.RoutedEventArgs([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent)))
    Check 'reset brings the theme back' ((Get-PartColor 'RephraseBtn' 'Background').ToString() -eq '#FF171D28')
    $ui.Window.Close(); Wait-Ui 100
    $script:Window.Left = $area.Right - 520

    # Moving the side tab
    Hide-ToSide; Wait-Ui 700
    $top = $script:Window.Top
    Move-Mouse 80
    Check 'tab can be dragged' ([math]::Abs($script:Window.Top - $top - 80) -le 2)
    Check 'dragging does not open the window' ($script:SideState -eq 'hidden')
    Move-Mouse 5000
    Check 'tab stops at the end of the edge' ([math]::Abs($script:Window.Top + $script:Window.Height - $area.Bottom) -lt 1)
    Move-Mouse -200
    $top = $script:Window.Top
    Save-Screenshot 'tab-unlocked'
    $script:TabPinBtn.RaiseEvent((New-Object System.Windows.RoutedEventArgs([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent)))
    Check 'locked tab pin is green' ($script:TabPinBtn.Foreground.Color.ToString() -eq '#FF59D6A0')
    Wait-Ui 100
    Save-Screenshot 'tab-locked'
    Move-Mouse -20
    Check 'pinned tab does not move or open when dragged' ($script:Window.Top -eq $top -and $script:SideState -eq 'hidden')
    Move-Mouse 0
    Check 'click opens the window' ($script:SideState -eq 'open')
    Hide-ToSide; Wait-Ui 700
    Check 'tab returns to where it was dragged' ($script:Window.Top -eq $top)
    $saved = Load-Config
    Check 'tab position and pin are saved' ($saved.tabTop -eq $top -and $saved.tabPinned)
    Show-FromSide; Wait-Ui 700

    # Layout and pin button
    foreach ($size in @(440, 330), @(460, 380)) {
        $script:Window.Width = $size[0]; $script:Window.Height = $size[1]; Wait-Ui 300
        foreach ($name in 'CategoryCombo', 'ModelCombo', 'NewModelBtn', 'UndoBtn', 'CopyBtn', 'RephraseBtn', 'EnhanceBtn', 'ClearBtn', 'ExternalRephraseBtn', 'ExternalEnhanceBtn', 'PutBackBtn', 'RedoBtn', 'SideHideBtn', 'CloseBtn') {
            $control = $script:Window.FindName($name)
            $clip = [System.Windows.Controls.Primitives.LayoutInformation]::GetLayoutClip($control)
            # Text wider than its button is clipped inside the button, not on it
            $content = [System.Windows.Media.VisualTreeHelper]::GetDescendantBounds($control)
            if ($control -is [System.Windows.Controls.Button] -and $content.Width -gt $control.ActualWidth + 12) { $clip = $content }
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
    Use-SourceApp 'selection' {
        Check 'selected text is picked up' ((Get-PickedUpText) -eq 'second')
        Check 'rephrase is not asked to expand the text' ($script:Received.Task -like 'Rephrase the text*')
        Undo-LastEnhance
        Check 'one undo after external rephrase restores the draft' ($script:PromptBox.Text -eq 'my draft')
        Redo-LastChange
        Test-PutBack 'copy back replaces only the selection' 'first result'
    }
    Use-SourceApp 'field' {
        Check 'only text box is picked up without a selection' ((Get-PickedUpText 'external-enhance') -eq 'first second')
        Check 'external master prompt uses the full workflow' (-not $script:Received.Task -and $script:Received.System -like '*ACTIVE CATEGORY*')
        Test-PutBack 'copy back replaces the whole text box' 'result'
        $script:PromptBox.Text = 'better result'
        Test-PutBack 'copy back works a second time' 'better result'
        $script:ExternalTarget.Text = 'something else'
        $script:PromptBox.Text = 'overwritten'
        Test-PutBack 'changed text is not overwritten' 'better result'
    }
    Use-SourceApp 'copy' {
        Check 'text is copied from apps that hide it' ((Get-PickedUpText) -eq 'copied text')
    }
    Use-SourceApp 'password' {
        Check 'password field is not read' ((Get-PickedUpText) -eq '')
        Check 'draft is kept when nothing is found' ($script:PromptBox.Text -eq 'my draft')
    }
    Use-SourceApp 'web-one' {
        Check 'chat box in a web page is picked up' ((Get-PickedUpText) -eq 'chat text')
        $script:PromptBox.Text = "line one`r`nline two"
        Test-PutBack 'copy back replaces the chat box text' 'line one*line two'
    }
    Use-SourceApp 'web-two' {
        Start-ExternalAction -Mode 'external-rephrase' -Button $script:ExternalRephraseBtn
        Wait-Ui 300
        $boxes = @($script:ExternalChoice.Boxes)
        Check 'several text boxes open a menu' ($script:ExternalChoice.Menu.IsOpen -and $boxes.Count -eq 2)
        $item = $script:ExternalChoice.Menu.Items[2]
        $item.RaiseEvent((New-Object System.Windows.RoutedEventArgs([System.Windows.Controls.MenuItem]::ClickEvent)))
        Wait-Job
        $script:ExternalChoice.Menu.IsOpen = $false
        Check 'the chosen text box is used' ($script:Received.Text -eq 'second box')
        Test-PutBack 'copy back targets the chosen text box' 'first box / result'
    }
    Check 'clipboard is restored' ([System.Windows.Forms.Clipboard]::GetText() -eq 'my clipboard')

    # Press animations
    foreach ($name in 'CopyBtn', 'UndoBtn', 'RedoBtn', 'ClearBtn', 'RephraseBtn', 'ExternalRephraseBtn', 'ExternalEnhanceBtn', 'PutBackBtn', 'NewModelBtn', 'EnhanceBtn') {
        Check "$name shrinks when pressed" (Test-Press $script:Window.FindName($name))
    }
    # Same press on a button without the transform, to prove the check above can fail
    $brokenXaml = [regex]::Replace($mainXaml.OuterXml, '<Border\.RenderTransform.*?</Border\.RenderTransform>', '')
    if ($brokenXaml -eq $mainXaml.OuterXml) { throw 'No press transform found to remove; update this test.' }
    $broken = [Windows.Markup.XamlReader]::Parse($brokenXaml)
    $broken.Show(); Wait-Ui 300
    Check 'press check catches a missing transform' (-not (Test-Press $broken.FindName('UndoBtn')))
    $broken.Close()

    Check 'app logged no errors' (-not (Test-Path $script:ErrorLogPath))
    if (Test-Path $script:ErrorLogPath) { Get-Content $script:ErrorLogPath }
} finally {
    $script:Window.Close()
    Remove-Item $temp -Recurse -Force
}
if ($failures) { Write-Host "$failures check(s) failed"; exit 1 }
Write-Host 'All checks passed'
