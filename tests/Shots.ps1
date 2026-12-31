$ErrorActionPreference = 'Stop'
$out = Join-Path $PWD 'screenshots'; New-Item -ItemType Directory $out -Force | Out-Null
function Wait-Ui([int]$Ms) {
    $frame = New-Object System.Windows.Threading.DispatcherFrame
    $timer = New-Object System.Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromMilliseconds($Ms)
    $timer.Add_Tick({ $timer.Stop(); $frame.Continue = $false }.GetNewClosure())
    $timer.Start()
    [System.Windows.Threading.Dispatcher]::PushFrame($frame)
}
function Shot($Visual, [string]$Name) {
    $w = $Visual.ActualWidth; $h = $Visual.ActualHeight
    if ($Visual -is [System.Windows.Window] -and $Visual -ne $script:Window) { $c = $Visual.Content; $w = $c.ActualWidth + $c.Margin.Left + $c.Margin.Right; $h = $c.ActualHeight + $c.Margin.Top + $c.Margin.Bottom }
    $bitmap = New-Object System.Windows.Media.Imaging.RenderTargetBitmap([int]($w * 2), [int]($h * 2), 192, 192, [System.Windows.Media.PixelFormats]::Pbgra32)
    $bitmap.Render($Visual)
    $encoder = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
    $encoder.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($bitmap))
    $file = [System.IO.File]::Create((Join-Path $out "$Name.png")); try { $encoder.Save($file) } finally { $file.Close() }
}
function Root($Visual) { [System.Windows.PresentationSource]::FromVisual($Visual).RootVisual }
# Runs $Open, which blocks, and takes the picture from a timer
function Shot-Dialog([scriptblock]$Open, [string]$Registry, [string]$Name) {
    $script:shotInfo = $Registry, $Name
    $timer = New-Object System.Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromMilliseconds(900)
    $timer.Add_Tick({ param($s, $e); $s.Stop(); $w = (Get-Variable $script:shotInfo[0] -Scope Script -ValueOnly).Window; try { Shot $w $script:shotInfo[1] } finally { $w.Close() } })
    $timer.Start()
    & $Open | Out-Null
}
$temp = Join-Path $env:TEMP 'mp-shots'; New-Item -ItemType Directory $temp -Force | Out-Null
$repo = Split-Path -Parent $PSScriptRoot
Copy-Item (Join-Path $repo 'categories.json') $temp
'{"version":3,"activeModelId":"a","pinned":true,"models":[{"id":"a","provider":"ollama","modelName":"qwen2.5:14b","displayName":"Local · qwen2.5:14b"},{"id":"b","provider":"ollama","modelName":"gemma3:12b","displayName":"Local · gemma3:12b"}]}' | Set-Content (Join-Path $temp 'config.json') -Encoding UTF8
$source = [System.IO.File]::ReadAllText((Join-Path $repo 'MasterPrompter.ps1')).TrimEnd()
$app = Join-Path $temp 'MasterPrompter.ps1'
[System.IO.File]::WriteAllText($app, $source.Substring(0, $source.Length - '$script:Window.ShowDialog() | Out-Null'.Length), (New-Object System.Text.UTF8Encoding($true)))
. $app
try {
    $script:Window.Show(); Wait-Ui 600
    Shot $script:Window '01-main'
    $script:PromptBox.Text = 'Write a short birthday message for my sister. Keep it warm and a little funny.'; Wait-Ui 700
    Switch-Assist; Wait-Ui 700
    Shot $script:Window '02-assist'
    Switch-Assist; Wait-Ui 400
    foreach ($combo in @('CategoryCombo', '03-categories-list'), @('ModelCombo', '04-models-list')) {
        $c = $script:Window.FindName($combo[0]); $c.IsDropDownOpen = $true; Wait-Ui 500
        $item = $c.ItemContainerGenerator.ContainerFromIndex(0); Shot (Root $item) $combo[1]
        $c.IsDropDownOpen = $false; Wait-Ui 200
    }
    Open-SettingsMenu; Wait-Ui 500
    Shot (Root $script:SettingsMenu) '05-settings-menu'
    $sub = @($script:SettingsMenu.Items | Where-Object { $_ -is [System.Windows.Controls.MenuItem] -and $_.Header -eq 'Theme' })[0]
    $sub.IsSubmenuOpen = $true; Wait-Ui 600
    Shot (Root $sub.Items[0]) '06-theme-menu'
    $script:SettingsMenu.IsOpen = $false; Wait-Ui 200
    Open-ThemeWindow; Wait-Ui 500
    Shot $script:ThemeUI.Window '07-themes'
    Use-Theme 'Custom'; Wait-Ui 500
    Shot $script:ThemeUI.Window '08-custom-colors'
    Use-Theme 'Midnight'; $script:ThemeUI.Window.Close()
    Shot-Dialog { Open-ManageModelsModal } 'ManageModelsUI' '09-models-and-keys'
    Shot-Dialog { Open-ModelModal } 'ModelModalUI' '10-add-model'
    Shot-Dialog { Open-ManageCategoriesModal } 'ManageCatUI' '11-manage-categories'
    Shot-Dialog { Open-CategoryModal -EditCategoryId 'bug-report' } 'CategoryModalUI' '12-edit-category'
    Hide-ToSide; Wait-Ui 900
    Shot $script:Window '13-side-tab'
} finally { $script:Window.Close() }
Get-ChildItem $out\*.png | ForEach-Object { "IMG $($_.Name) " + [Convert]::ToBase64String([IO.File]::ReadAllBytes($_.FullName)) }
