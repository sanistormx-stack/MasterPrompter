# A small window that plays the other app in Test-App.ps1
param([string]$Kind)
Add-Type -AssemblyName System.Windows.Forms
$form = New-Object System.Windows.Forms.Form
$form.Text = "Source $Kind"
if ($Kind -eq 'copy') {
    # Shows no text to Windows, but answers Ctrl+Insert
    $form.KeyPreview = $true
    $form.Add_KeyDown({ if ($_.Control -and $_.KeyCode -eq 'Insert') { [System.Windows.Forms.Clipboard]::SetText('copied text') } })
} else {
    $box = New-Object System.Windows.Forms.TextBox
    $box.Text = 'first second'
    $box.UseSystemPasswordChar = $Kind -eq 'password'
    if ($Kind -ne 'password') { $box.Add_TextChanged({ $form.Text = "Source ${Kind}: $($box.Text)" }) }
    $form.Controls.Add($box)
    $form.Add_Shown({
        $box.Focus()
        if ($Kind -eq 'selection') { $box.Select(6, 6) } else { $box.Select(0, 0) }
    })
}
[System.Windows.Forms.Application]::Run($form)
