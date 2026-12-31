# Helpers of test-ui.ps1 and test-input.ps1: find and use controls of $app through Windows UI Automation.
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes

$element = [System.Windows.Automation.AutomationElement]
$below = [System.Windows.Automation.TreeScope]::Descendants
$data = Join-Path ([System.IO.Path]::GetTempPath()) 'MySynologyPhotos-demo'
$script:checks = 0

# WinUI and UI Automation both work with delays, so everything waits for a result.
function Wait-For([string]$What, [scriptblock]$Test, [int]$Seconds = 15) {
    $end = (Get-Date).AddSeconds($Seconds)
    do {
        if ($app.HasExited) { throw "The app stopped with code $($app.ExitCode) while waiting for: $What" }
        try { $result = & $Test } catch [System.Windows.Automation.ElementNotAvailableException] { $result = $null }
        if ($result) { return $result }
        Start-Sleep -Milliseconds 100
    } while ((Get-Date) -lt $end)
    throw "Timed out: $What"
}
function Get-Window { $app.Refresh(); $element::FromHandle($app.MainWindowHandle) }
function Find-All($Property, $Value) { (Get-Window).FindAll($below, [System.Windows.Automation.PropertyCondition]::new($Property, $Value)) }
function Find-Id([string]$Id) { Wait-For "control $Id" { @(Find-All $element::AutomationIdProperty $Id)[0] } }
function Find-Text([string]$Pattern) { @(Find-All $element::ControlTypeProperty ([System.Windows.Automation.ControlType]::Text)) | Where-Object { $_.Current.Name -like $Pattern } | Select-Object -First 1 }
# Cells are reused, so they come in no order. The newest sample photo has the highest name.
function Find-Photos { @(Find-All $element::ControlTypeProperty ([System.Windows.Automation.ControlType]::ListItem)) | Where-Object { $_.Current.Name -match '^(Photo|Video) ' } | Sort-Object { $_.Current.Name -replace '^\w+ ', '' } -Descending }
function Get-Pattern($Control, $Pattern) { $found = $null; if ($Control.TryGetCurrentPattern($Pattern, [ref]$found)) { $found } }
function Invoke-Control($Control) {
    if ($Control -is [string]) { $id = $Control; $Control = Wait-For "enabled $id" { $c = Find-Id $id; if ($c.Current.IsEnabled) { $c } } }
    $p = Get-Pattern $Control ([System.Windows.Automation.InvokePattern]::Pattern)
    if ($p) { $p.Invoke(); return }
    $p = Get-Pattern $Control ([System.Windows.Automation.TogglePattern]::Pattern)
    if ($p) { $p.Toggle(); return }
    (Get-Pattern $Control ([System.Windows.Automation.SelectionItemPattern]::Pattern)).Select()
}
# A dialog ignores its buttons until it is fully open.
function Close-Dialog([string]$Button) { Wait-For "the dialog to close with $Button" { $b = @(Find-All $element::AutomationIdProperty $Button)[0]; if ($b) { Invoke-Control $b; Start-Sleep -Milliseconds 300 }; @(Find-All $element::AutomationIdProperty $Button).Count -eq 0 } | Out-Null; $script:checks++ }
function Set-Text([string]$Id, [string]$Value) { (Get-Pattern (Find-Id $Id) ([System.Windows.Automation.ValuePattern]::Pattern)).SetValue($Value) }
function Select-Photo([int]$Number) { $p = @(Wait-For "photo $Number" { $all = @(Find-Photos); if ($all.Count -gt $Number) { $all } })[$Number]; (Get-Pattern $p ([System.Windows.Automation.SelectionItemPattern]::Pattern)).AddToSelection() }
function Open-Photo([int]$Number) { $p = @(Wait-For "photo $Number" { $all = @(Find-Photos); if ($all.Count -gt $Number) { $all } })[$Number]; Invoke-Control $p }
function Assert-Text([string]$Pattern) { [void](Wait-For "text '$Pattern'" { Find-Text $Pattern }); $script:checks++ }
function Get-TrashItems([int]$Count) { # views come a moment after the list
    ,@(Wait-For "$Count named items in the recycle bin" {
        $all = @((Find-Id Trash.Items).FindAll($below, [System.Windows.Automation.PropertyCondition]::new($element::ControlTypeProperty, [System.Windows.Automation.ControlType]::ListItem)) | Where-Object { $_.Current.Name -like '*.*' })
        if ($all.Count -eq $Count) { $all }
    }); $script:checks++
}
function Assert-Off([string]$Id) { [void](Wait-For "$Id to be off" { -not (Find-Id $Id).Current.IsEnabled }); $script:checks++ }
function Assert-Gone([string]$Id) { [void](Wait-For "$Id to close" { @(Find-All $element::AutomationIdProperty $Id).Count -eq 0 }); $script:checks++ }
