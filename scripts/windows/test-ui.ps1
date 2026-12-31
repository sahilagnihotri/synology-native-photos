<#
Drives the real Windows app through every page with the made up library of the
Debug build (argument "demo"): no NAS, no network, no real settings.
It uses Windows UI Automation, the interface of screen readers, so it moves no
mouse, needs no focus and also works while the screen is off. It cannot see
drawing mistakes.
Usage: scripts/windows/test-ui.ps1 [-NoBuild]
#>
param([switch]$NoBuild)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\common.ps1"
if (-not $NoBuild) { & "$PSScriptRoot\build-app.ps1" -Configuration Debug }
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

if (Test-Path $data) { Remove-Item $data -Recurse -Force } # only ever holds the made up library
$exe = Join-Path $RepoRoot 'build\windows\dotnet\bin\MySynologyPhotos.App\debug_win-x64\MySynologyPhotos.exe'
$app = Start-Process $exe -ArgumentList 'demo' -PassThru
$watch = [System.Diagnostics.Stopwatch]::StartNew()
try {
    [void](Wait-For 'the window' { $app.Refresh(); $app.MainWindowHandle -ne 0 } 30)

    Write-Step 'Sign in: certificate, then two-factor code'
    Set-Text Host 'http://demo-nas'; Set-Text Username 'demo'; Set-Text Password 'secret'
    Invoke-Control SignIn
    Assert-Text 'Use an https:// address*'
    Set-Text Host 'demo-nas'; Invoke-Control SignIn
    Assert-Text '10:11:12:*'
    Invoke-Control ApproveCertificate
    Assert-Text 'Enter your two-factor code*'
    Set-Text Otp '000000'; Invoke-Control SignIn
    Assert-Text 'That code was not accepted*'
    Set-Text Otp '123456'; Invoke-Control SignIn
    Assert-Text '20,000 items'

    Write-Step 'Delete: cancel, confirm, undo'
    Select-Photo 0; Select-Photo 2
    Assert-Text '2 of 20,000 items selected'
    Invoke-Control Delete; Assert-Text 'Delete 2 items?*'
    Close-Dialog CloseButton
    Assert-Text '2 of 20,000 items selected'
    Invoke-Control Delete; [void](Find-Id CloseButton); Close-Dialog PrimaryButton
    Assert-Text '19,998 items'
    Invoke-Control Nav.Trash; Assert-Text '2 items in your Synology recycle bin'
    Invoke-Control (Wait-For 'the Undo button' { @(Find-All $element::NameProperty 'Undo') | Where-Object { Get-Pattern $_ ([System.Windows.Automation.InvokePattern]::Pattern) } | Select-Object -First 1 }) # with the recycle bin open, which must follow
    Assert-Text 'No recently deleted photos'
    Invoke-Control Nav.Library; Assert-Text '20,000 items'
    Select-Photo 0; Select-Photo 2
    Invoke-Control Delete; [void](Find-Id CloseButton); Close-Dialog PrimaryButton
    Assert-Text '19,998 items'

    Write-Step 'Recently Deleted: restore, delete permanently'
    Invoke-Control Nav.Trash; Assert-Text '2 items in your Synology recycle bin'; Assert-Text 'A restored photo keeps*'
    $items = Get-TrashItems 2
    (Get-Pattern $items[0] ([System.Windows.Automation.SelectionItemPattern]::Pattern)).Select()
    Invoke-Control Trash.Restore; Assert-Text '1 item in your Synology recycle bin'
    $items = Get-TrashItems 1
    (Get-Pattern $items[0] ([System.Windows.Automation.SelectionItemPattern]::Pattern)).Select()
    Invoke-Control Trash.Delete; [void](Find-Id CloseButton); Close-Dialog CloseButton
    Assert-Text '1 of 1 selected'
    Invoke-Control Trash.Delete; [void](Find-Id CloseButton); Close-Dialog PrimaryButton; Assert-Text 'No recently deleted photos'
    Invoke-Control Trash.Refresh; Assert-Text 'Nothing here'
    Invoke-Control Nav.Library; Assert-Text '19,999 items'

    Write-Step 'Viewer and editor'
    $second = (Wait-For 'photos' { $all = @(Find-Photos); if ($all.Count -gt 1) { $all } })[1].Current.Name -replace '^\w+ ([^,]+),.*', '$1'
    Open-Photo 0
    Invoke-Control Viewer.Next
    [void](Wait-For "the viewer to show $second" { (Find-Id Viewer.Name).Current.Name -eq $second }); $script:checks++
    Assert-Off Nav.Library
    if (@(Find-Photos)[0].Current.IsEnabled) { throw 'The grid behind the viewer still takes input.' }
    Invoke-Control Viewer.Info; Assert-Text 'Demo Camera'
    $zoom = Get-Pattern (Find-Id Viewer.Zoom) ([System.Windows.Automation.RangeValuePattern]::Pattern)
    $zoom.SetValue(4)
    $scroll = Wait-For 'the enlarged photo' { $all = @((Find-Id Viewer).FindAll($below, [System.Windows.Automation.PropertyCondition]::new($element::ClassNameProperty, 'ScrollViewer'))) | ForEach-Object { Get-Pattern $_ ([System.Windows.Automation.ScrollPattern]::Pattern) } | Where-Object { $_ -and $_.Current.HorizontallyScrollable -and $_.Current.HorizontalViewSize -lt 30 }; if ($all) { @($all)[0] } }
    if ([Math]::Abs($scroll.Current.HorizontalScrollPercent - 50) -gt 2) { throw "The zoom left the middle: $($scroll.Current.HorizontalScrollPercent)" }; $script:checks++
    Invoke-Control Viewer.Delete; Assert-Text "Delete ""$second""?*"
    Close-Dialog CloseButton
    Assert-Text $second
    Invoke-Control Viewer.Edit
    Invoke-Control Editor.Right
    Assert-Off Viewer.Close; Assert-Off Viewer.Delete
    foreach ($grip in 'Crop area', 'Upper left corner of the crop', 'Lower right corner of the crop') { # the crop works without a pointer
        [void](Wait-For "$grip for the keyboard" { @(Find-All $element::NameProperty $grip) | Where-Object { $_.Current.IsKeyboardFocusable } }); $script:checks++
    }
    [void](Wait-For 'the turn' { (Find-Id Editor.Save).Current.IsEnabled })
    Invoke-Control Editor.Cancel; Assert-Text 'Your changes to this photo are not saved*'
    Close-Dialog CloseButton
    Invoke-Control Editor.Save
    Assert-Gone Editor.Save
    Invoke-Control Viewer.Edit
    Invoke-Control Editor.Right
    [void](Wait-For 'the turn' { (Find-Id Editor.Save).Current.IsEnabled })
    (Get-Pattern (Get-Window) ([System.Windows.Automation.WindowPattern]::Pattern)).Close() # an edit is open, so the window asks first
    Assert-Text 'Your changes to this photo are not saved*'; Close-Dialog CloseButton
    Invoke-Control Editor.Cancel; Assert-Text 'Your changes to this photo are not saved*'
    (Get-Pattern (Get-Window) ([System.Windows.Automation.WindowPattern]::Pattern)).Close() # a second question cannot open, and must not end the app or the edit
    Start-Sleep -Milliseconds 500
    Close-Dialog PrimaryButton
    Assert-Gone Editor.Save
    Invoke-Control Viewer.Close; Assert-Gone Viewer.Close
    Assert-Text '20,000 items'

    Write-Step 'Shared space'
    Invoke-Control Nav.Shared; Assert-Text '500 items'
    if (@(Find-Photos)[0].Current.Name -notlike '*SHARED_*') { throw 'The Shared page shows other photos.' }; $script:checks++
    Select-Photo 0; Invoke-Control Delete
    Assert-Text '*this delete is permanent and cannot be undone*'; Close-Dialog CloseButton
    Invoke-Control Nav.Map; Assert-Text 'Map of Shared'
    Invoke-Control Nav.Library; Assert-Text '20,000 items'

    Write-Step 'Search, collections, map'
    Invoke-Control Nav.Albums; [void](Find-Id Tiles)
    $box = (Find-Id Search).FindFirst($below, [System.Windows.Automation.PropertyCondition]::new($element::AutomationIdProperty, 'TextBox'))
    (Get-Pattern $box ([System.Windows.Automation.ValuePattern]::Pattern)).SetValue('IMG_9990') # results come without Enter
    [void](Wait-For 'the search result' { (Find-Text '3 items') -and @(Find-Photos).Count -eq 3 -and @(Find-Photos)[0].Current.Name -like '*IMG_9990*' }); $script:checks++
    (Get-Pattern $box ([System.Windows.Automation.ValuePattern]::Pattern)).SetValue('no such photo')
    Assert-Text 'No photos found for "no such photo".'
    Invoke-Control Filter; Assert-Text '*Cameras: Demo Camera*'
    (Get-Pattern $box ([System.Windows.Automation.ValuePattern]::Pattern)).SetValue('')
    Assert-Text 'Album 1' # the page from before the search
    Invoke-Control Nav.Library; Invoke-Control Filter
    $kind = Find-Id Filter.Kind
    (Get-Pattern $kind ([System.Windows.Automation.ExpandCollapsePattern]::Pattern)).Expand()
    $videos = Wait-For 'the type Videos' { @(Find-All $element::NameProperty 'Videos') | Where-Object { Get-Pattern $_ ([System.Windows.Automation.SelectionItemPattern]::Pattern) } | Select-Object -First 1 }
    (Get-Pattern $videos ([System.Windows.Automation.SelectionItemPattern]::Pattern)).Select()
    Assert-Text 'Library, filtered: Videos'
    (Get-Pattern $box ([System.Windows.Automation.ValuePattern]::Pattern)).SetValue('IMG_9990'); Assert-Text '3 items'
    (Get-Pattern $box ([System.Windows.Automation.ValuePattern]::Pattern)).SetValue('')
    Assert-Text 'Library, filtered: Videos' # with its filter
    foreach ($page in @('Albums', 'Album 1'), @('People', 'Person 1'), @('Places', 'Oslo'), @('Subjects', 'Beach'), @('Tags', 'family')) {
        Invoke-Control "Nav.$($page[0])"
        $tile = Wait-For "tile $($page[1])" { @(Find-All $element::ControlTypeProperty ([System.Windows.Automation.ControlType]::ListItem)) | Where-Object { $_.Current.Name -like "$($page[1])*" } | Select-Object -First 1 }
        Invoke-Control $tile
        [void](Wait-For "photos of $($page[1])" { (Find-Id Title).Current.Name -like "$($page[1])*" -and @(Find-Photos).Count -gt 0 }); $script:checks++
    }
    Invoke-Control Nav.Favorites
    [void](Wait-For 'the favorites' { (Find-Id Title).Current.Name -like 'Favorites*' -and @(Find-Photos).Count -gt 0 }); $script:checks++
    Invoke-Control Nav.Map; Assert-Text '*photos with a location'

    Write-Step 'Settings and sign out'
    Invoke-Control SettingsItem; Assert-Text 'demo on *demo-nas'
    Assert-Text 'Now * file*'; Invoke-Control Cache.Clear; Assert-Text 'No originals are kept on this PC right now.'
    Assert-Text '*Author: Sahil Agnihotri*'
    Invoke-Control SignOut; Assert-Text 'Sign in to your NAS'
    if ((Get-Pattern (Find-Id Username) ([System.Windows.Automation.ValuePattern]::Pattern)).Current.Value -ne 'demo') { throw 'The username is not kept after sign out.' }

    Write-Step 'Another account, and a session that ends during an edit'
    function Get-Person([string]$Name) { # in the open Filter panel
        (Get-Pattern (Find-Id Filter.Person) ([System.Windows.Automation.ExpandCollapsePattern]::Pattern)).Expand()
        $found = Wait-For "person $Name" { @(Find-All $element::NameProperty $Name) | Where-Object { Get-Pattern $_ ([System.Windows.Automation.SelectionItemPattern]::Pattern) } | Select-Object -First 1 }
        $script:checks++; $found
    }
    Set-Text Username 'guest'; Set-Text Password 'secret'; Invoke-Control SignIn
    Assert-Text 'Enter your two-factor code*'; Set-Text Otp '123456'; Invoke-Control SignIn
    Assert-Text '20,000 items'
    Invoke-Control Filter; [void](Get-Person 'guest 1')
    if (@(Find-All $element::NameProperty 'Person 1').Count) { throw 'The Filter panel still names people of the other account.' }; $script:checks++
    (Get-Pattern (Find-Id Filter.Person) ([System.Windows.Automation.ExpandCollapsePattern]::Pattern)).Collapse()
    $box = (Find-Id Search).FindFirst($below, [System.Windows.Automation.PropertyCondition]::new($element::AutomationIdProperty, 'TextBox'))
    (Get-Pattern $box ([System.Windows.Automation.ValuePattern]::Pattern)).SetValue('IMG_9990') # the open panel follows the page
    for ($try = 1; ; $try++) {
        try { Assert-Text '*Cameras: Demo Camera*'; break }
        catch {
            # Windows closes an open panel when another program takes the focus. Closed every time means the app does it.
            if ($try -eq 3 -or $app.HasExited -or @(Find-All $element::AutomationIdProperty 'Filter.Facets').Count) { throw }
            Write-Host 'The Filter panel was closed. Once more.'
            (Get-Pattern $box ([System.Windows.Automation.ValuePattern]::Pattern)).SetValue(''); Assert-Text '20,000 items'
            Invoke-Control Filter; [void](Find-Id Filter.Person)
            (Get-Pattern $box ([System.Windows.Automation.ValuePattern]::Pattern)).SetValue('IMG_9990')
        }
    }
    (Get-Pattern $box ([System.Windows.Automation.ValuePattern]::Pattern)).SetValue(''); Assert-Text '20,000 items'
    New-Item (Join-Path $data 'cache\end-session') -ItemType File -Force | Out-Null # the made up NAS ends the session at the next upload
    Open-Photo 0; Invoke-Control Viewer.Edit; Invoke-Control Editor.Right
    [void](Wait-For 'the turn' { (Find-Id Editor.Save).Current.IsEnabled })
    Invoke-Control Editor.Save
    Assert-Text 'You were signed out while your edit was being saved*'
    Assert-Text 'Sign in to your NAS'

    Write-Step 'A start without the NAS, Try again, and a full recycle bin'
    Stop-Process -Id $app.Id; $app.WaitForExit()
    $app = Start-Process $exe -ArgumentList 'demo', 'away', 'full-bin' -PassThru
    [void](Wait-For 'the window' { $app.Refresh(); $app.MainWindowHandle -ne 0 } 30)
    Assert-Text '*The made up NAS is away.*'
    Invoke-Control RetryRestore; Assert-Text '17,000 items'
    Invoke-Control Nav.Trash; Assert-Text '3,000 items in your Synology recycle bin'
    $list = Find-Id Trash.Items
    $scroll = Wait-For 'the bin to scroll' { $p = Get-Pattern $list ([System.Windows.Automation.ScrollPattern]::Pattern); if ($p -and $p.Current.VerticallyScrollable) { $p } }
    $named = { @($list.FindAll($below, [System.Windows.Automation.PropertyCondition]::new($element::ControlTypeProperty, [System.Windows.Automation.ControlType]::ListItem)) | Where-Object { $_.Current.Name -like '*.*' }) }
    [void](Wait-For 'the first items' { (& $named).Count -gt 0 })
    $scroll.SetScrollPercent(-1, 100)
    [void](Wait-For 'the last item' { (& $named) | Where-Object { $_.Current.Name -like '*IMG_7000*' } }); $script:checks++
    if ((& $named).Count -gt 500) { throw 'The recycle bin builds a view for every item.' }; $script:checks++
    (Get-Pattern @(& $named)[-1] ([System.Windows.Automation.SelectionItemPattern]::Pattern)).Select(); Assert-Text '1 of 3,000 selected'
    $log = Join-Path $data 'last-error.txt'
    if (Test-Path $log) { throw "The app logged an error:`n$(Get-Content $log -Raw)" }
    Write-Step ("UI test passed: {0} checks in {1:0} s" -f $script:checks, $watch.Elapsed.TotalSeconds)
}
catch {
    Write-Host "UI test failed after $($script:checks) checks: $_"
    if (-not $app.HasExited) { Write-Host 'On screen:'; (Get-Window).FindAll($below, [System.Windows.Automation.Condition]::TrueCondition) | Where-Object { $_.Current.Name } | Select-Object -First 80 | ForEach-Object { Write-Host "  $($_.Current.AutomationId) | $($_.Current.Name)" } }
    throw
}
finally { if (-not $app.HasExited) { Stop-Process -Id $app.Id } }
