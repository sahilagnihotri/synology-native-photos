<#
Drives the real Windows app through every page with the made up library of the
Debug build (argument "demo"): no NAS, no network, no real settings.
It uses Windows UI Automation, the interface of screen readers, so it moves no
mouse and also works while the screen is off. It brings the app to the front
for its menus, because Windows closes a menu when the focus moves. It cannot
see drawing mistakes.
Usage: scripts/windows/test-ui.ps1 [-NoBuild]
#>
param([switch]$NoBuild)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\common.ps1"
if (-not $NoBuild) { & "$PSScriptRoot\build-app.ps1" -Configuration Debug }
. "$PSScriptRoot\ui-common.ps1"

# The menu that a right click or the menu key opens, asked for as a screen reader does. The .NET classes lack this call.
Add-Type -IgnoreWarnings -WarningAction SilentlyContinue @'
using System; using System.Runtime.InteropServices;
public static class ContextMenu {
  [UnmanagedFunctionPointer(CallingConvention.StdCall)] delegate int FromHandle(IntPtr self, IntPtr window, out IntPtr element);
  [UnmanagedFunctionPointer(CallingConvention.StdCall)] delegate int Condition(IntPtr self, int property, [MarshalAs(UnmanagedType.Struct)] object value, out IntPtr condition);
  [UnmanagedFunctionPointer(CallingConvention.StdCall)] delegate int Find(IntPtr self, int scope, IntPtr condition, out IntPtr element);
  [UnmanagedFunctionPointer(CallingConvention.StdCall)] delegate int Show(IntPtr self);
  // The numbers are the places of the functions in UIAutomationClient.h.
  static T Call<T>(IntPtr o, int place) { return (T)(object)Marshal.GetDelegateForFunctionPointer(Marshal.ReadIntPtr(Marshal.ReadIntPtr(o), place * IntPtr.Size), typeof(T)); }
  static void Check(int result, IntPtr o, string what) { Marshal.ThrowExceptionForHR(result); if (o == IntPtr.Zero) throw new InvalidOperationException("Not found: " + what); }
  public static void Open(IntPtr window, string name) {
    var client = Activator.CreateInstance(Type.GetTypeFromCLSID(new Guid("e22ad333-b25f-460c-83d0-0581107395c9")));
    IntPtr automation = Marshal.GetIUnknownForObject(client), main, root, named, found, item;
    Guid first = new Guid("30cbe57d-d9d0-452a-ab13-7ac5ac4825ee"), third = new Guid("8471df34-aee0-4a01-a7de-7db9af12c296");
    Marshal.ThrowExceptionForHR(Marshal.QueryInterface(automation, ref first, out main));
    Check(Call<FromHandle>(main, 6)(main, window, out root), root, "the window");
    Check(Call<Condition>(main, 23)(main, 30005, name, out named), named, "the condition");
    Check(Call<Find>(root, 5)(root, 4, named, out found), found, name);
    Marshal.ThrowExceptionForHR(Marshal.QueryInterface(found, ref third, out item));
    Marshal.ThrowExceptionForHR(Call<Show>(item, 91)(item));
    foreach (var o in new[] { item, found, named, root, main, automation }) Marshal.Release(o);
  }
}
'@
# Keys go straight to the app, as messages with the key state of its own thread. Nothing reaches the keyboard or another program.
Add-Type -IgnoreWarnings -WarningAction SilentlyContinue @'
using System; using System.Runtime.InteropServices; using System.Text;
public static class AppKey {
  delegate bool Each(IntPtr h, IntPtr p);
  [DllImport("user32.dll")] static extern bool EnumChildWindows(IntPtr h, Each e, IntPtr p);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();
  [DllImport("user32.dll")] static extern bool AttachThreadInput(uint a, uint b, bool on);
  [DllImport("user32.dll")] static extern bool GetKeyboardState(byte[] s);
  [DllImport("user32.dll")] static extern bool SetKeyboardState(byte[] s);
  [DllImport("user32.dll")] static extern IntPtr SendMessage(IntPtr h, uint m, IntPtr w, IntPtr l);
  [DllImport("user32.dll")] static extern uint MapVirtualKey(uint c, uint t);
  [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
  public static bool IsInFront(IntPtr window) { return GetForegroundWindow() == window; }
  // Windows may refuse it, for example while the screen is locked. Then nothing else takes the focus either.
  public static void BringToFront(IntPtr window) {
    if (IsInFront(window)) return;
    uint pid, theirs = GetWindowThreadProcessId(GetForegroundWindow(), out pid), mine = GetCurrentThreadId();
    bool joined = theirs != 0 && theirs != mine && AttachThreadInput(mine, theirs, true);
    try { SetForegroundWindow(window); } finally { if (joined) AttachThreadInput(mine, theirs, false); }
  }
  public static void Press(IntPtr window, int key, bool control, bool shift) {
    IntPtr site = IntPtr.Zero;
    EnumChildWindows(window, (h, p) => { var s = new StringBuilder(99); GetClassName(h, s, 99); if (s.ToString() == "InputSiteWindowClass" && site == IntPtr.Zero) site = h; return true; }, IntPtr.Zero);
    if (site == IntPtr.Zero) throw new InvalidOperationException("No window takes keys.");
    uint pid, theirs = GetWindowThreadProcessId(site, out pid), mine = GetCurrentThreadId();
    if (!AttachThreadInput(mine, theirs, true)) throw new InvalidOperationException("No access to the keys of the app.");
    var before = new byte[256];
    try {
      GetKeyboardState(before);
      var state = (byte[])before.Clone(); if (control) state[0x11] = state[0xA2] = 0x80; if (shift) state[0x10] = state[0xA0] = 0x80;
      SetKeyboardState(state);
      long scan = MapVirtualKey((uint)key, 0) << 16;
      SendMessage(site, 0x100, (IntPtr)key, (IntPtr)(1 | scan));
      SendMessage(site, 0x101, (IntPtr)key, (IntPtr)(0xC0000001L | scan));
    }
    finally { SetKeyboardState(before); AttachThreadInput(mine, theirs, false); }
  }
}
'@
function Send-Key([int]$Key, [switch]$Control, [switch]$Shift) { [AppKey]::Press($app.MainWindowHandle, $Key, $Control, $Shift) }
function Send-SelectAll { Send-Key 0x41 -Control }
# What the made up NAS does while a file of this name is there, see DemoLibrary.cs.
function Set-Demo([string]$Name, [switch]$Off) { $file = Join-Path $data "cache\$Name"; if ($Off) { Remove-Item $file } else { New-Item $file -ItemType File -Force | Out-Null } }
function Open-Tile([string]$Name) {
    Invoke-Control Nav.Albums; Invoke-Control (Get-Tile $Name)
    [void](Wait-For "photos of $Name" { (Find-Id Title).Current.Name -eq $Name -and @(Find-Photos).Count -gt 0 })
}
function Set-Focus { Open-Photo 0; Invoke-Control Viewer.Close; Assert-Gone Viewer.Close } # the grid gets the keys after the viewer
function Clear-Selection { Invoke-Control (Wait-For 'Clear selection' { @(Find-All $element::NameProperty 'Clear selection')[0] }) }
function Start-Change([string]$Photo, [string]$Item) { Select-Named $Photo; Use-More More $Item }
function Open-Menu($Control) { [AppKey]::BringToFront($app.MainWindowHandle); [ContextMenu]::Open($app.MainWindowHandle, $Control.Current.Name) }
function Get-Tile([string]$Name) { Wait-For "tile $Name" { @(Find-All $element::ControlTypeProperty ([System.Windows.Automation.ControlType]::ListItem)) | Where-Object { $_.Current.Name -like "$Name, *" } | Select-Object -First 1 } }
function Open-Album([string]$Name, [int]$Count) {
    Invoke-Control Nav.Albums; Assert-Name "$Name, $Count item*"; Invoke-Control (Get-Tile $Name)
    [void](Wait-For "$Count photos of $Name" { (Find-Id Title).Current.Name -eq $Name -and (Find-Id Status).Current.Name -like "$Count item*" -and @(Find-Photos).Count -gt 0 }); $script:checks++
}
function Assert-Name([string]$Pattern) { [void](Wait-For "tile '$Pattern'" { @(Find-All $element::ControlTypeProperty ([System.Windows.Automation.ControlType]::ListItem)) | Where-Object { $_.Current.Name -like $Pattern } }); $script:checks++ }
function Assert-Toast([string]$Pattern) { [void](Wait-For "message '$Pattern'" { (Find-Id Toast).FindAll($below, [System.Windows.Automation.Condition]::TrueCondition) | Where-Object { $_.Current.Name -like $Pattern } }); $script:checks++ }
function Get-Name([int]$Number) { (Wait-For "photo $Number" { $all = @(Find-Photos); if ($all.Count -gt $Number) { $all } })[$Number].Current.Name -replace ', selected$', '' }
function Find-Named([string]$Name) { @(Find-Photos) | Where-Object { ($_.Current.Name -replace ', selected$', '') -eq $Name } | Select-Object -First 1 }
function Select-Named([string]$Name) { (Get-Pattern (Wait-For $Name { Find-Named $Name }) ([System.Windows.Automation.SelectionItemPattern]::Pattern)).AddToSelection(); Assert-Text '1 of *selected' }
function Assert-Photo([string]$Name) { [void](Wait-For "$Name in the list" { Find-Named $Name }); $script:checks++ }
function Assert-NoPhoto([string]$Name) { [void](Wait-For "$Name to leave the list" { -not (Find-Named $Name) }); $script:checks++ }
function Find-Menu { @(Find-All $element::ClassNameProperty 'MenuFlyout')[0] }
function Find-MenuItem([string]$Item) { @(Find-All $element::ControlTypeProperty ([System.Windows.Automation.ControlType]::MenuItem)) | Where-Object { $Item -in $_.Current.AutomationId, $_.Current.Name } | Select-Object -First 1 }
<# Opens a menu, looks at it with $Check, which gets the item, and chooses $Item (id or text).
Windows closes a menu when the focus moves, for example to another program. So a menu that is gone before anything was
chosen is opened again, at most three times. What is wrong in an open menu fails at once, and nothing is chosen twice. #>
function Use-Menu([scriptblock]$Open, [string]$Item, [scriptblock]$Check = {}) {
    for ($try = 1; ; $try++) {
        $choice = $problem = $null
        [AppKey]::BringToFront($app.MainWindowHandle)
        & $Open
        try {
            $found = Wait-For "$Item in the menu" { Find-MenuItem $Item } 5
            & $Check $found
            # Asked for after the check: what was missing in a menu that had closed says nothing.
            if (Find-MenuItem $Item) { $choice = Get-Pattern $found ([System.Windows.Automation.InvokePattern]::Pattern) }
        } catch { $problem = $_ }
        if ($choice) { break }
        Start-Sleep -Milliseconds 500 # a menu that closes is still there for a moment
        if ($app.HasExited -or (Find-Menu)) { throw $(if ($problem) { $problem } else { "$Item is in the menu, but cannot be chosen." }) }
        if ($try -eq 4) { throw "The menu with $Item closed $try times before anything was chosen. Last problem: $problem" }
        $script:reopened++
        Write-Host "The menu with $Item was closed$(if ([AppKey]::IsInFront($app.MainWindowHandle)) { ', although the app is in front' }). Once more."
    }
    $choice.Invoke() # an error here ends the test, because it may have been chosen
}
function Use-More([string]$Button, [string]$Item, [scriptblock]$Check = {}) { Use-Menu { Invoke-Control $Button } $Item $Check }
function Close-Menu { Send-Key 0x1B; [void](Wait-For 'the menu to close' { -not (Find-Menu) }) }
# After a control of the same menu or page is there, one that is missing stays missing.
function Assert-Missing([string]$Id) { if (@(Find-All $element::AutomationIdProperty $Id).Count) { throw "$Id must not be offered here." }; $script:checks++ }

if (Test-Path $data) { Remove-Item $data -Recurse -Force } # only ever holds the made up library
$exe = Join-Path $RepoRoot 'build\windows\dotnet\bin\MySynologyPhotos.App\debug_win-x64\MySynologyPhotos.exe'
$app = Start-Process $exe -ArgumentList 'demo' -PassThru
$watch = [System.Diagnostics.Stopwatch]::StartNew()
$script:reopened = 0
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

    Write-Step 'Albums and favorites'
    Invoke-Control Nav.Library; Assert-Text '20,000 items'
    $first, $third = (Get-Name 0), (Get-Name 2)
    Select-Photo 0; Select-Photo 2; Assert-Text '2 of 20,000 items selected'
    Use-More More Selected.AddToAlbum { Assert-Missing Selected.RemoveFromAlbum }; Assert-Text 'Add 2 items to an album'
    Assert-Name 'Album 1, *'; Assert-Off PrimaryButton
    $offered = @((Find-Id Album.List).FindAll($below, [System.Windows.Automation.PropertyCondition]::new($element::ControlTypeProperty, [System.Windows.Automation.ControlType]::ListItem)) | ForEach-Object { $_.Current.Name -replace ',.*' })
    if ($offered -contains 'Album 2' -or $offered -contains 'Album 3') { throw 'A shared or smart album is offered for photos.' }; $script:checks++
    Set-Text Album.Name '   '; Assert-Off PrimaryButton
    Set-Text Album.Name 'Trip'; [void](Wait-For 'a name to be enough' { (Find-Id PrimaryButton).Current.IsEnabled })
    $choice = Get-Pattern (Get-Tile 'Album 1') ([System.Windows.Automation.SelectionItemPattern]::Pattern)
    $choice.Select() # an album or a name, never both
    [void](Wait-For 'the name to go' { (Get-Pattern (Find-Id Album.Name) ([System.Windows.Automation.ValuePattern]::Pattern)).Current.Value -eq '' -and (Find-Id PrimaryButton).Current.IsEnabled }); $script:checks++
    Set-Text Album.Name ' Trip '; [void](Wait-For 'the album to be let go' { -not $choice.Current.IsSelected }); $script:checks++
    Close-Dialog PrimaryButton; Assert-Toast 'Album "Trip" created with 2 items'
    Open-Album 'Trip' 2; Assert-Photo $first; Assert-Photo $third

    Invoke-Control Nav.Library; Assert-Text '20,000 items'; $fourth = Get-Name 3
    Select-Named $fourth; Use-Menu { Open-Menu (Find-Named $fourth) } Selected.AddToAlbum { if (-not (Find-MenuItem Selected.Favorite)) { throw 'The menu of a photo does not offer Favorites.' } } # the menu of the photos offers the same
    (Get-Pattern (Get-Tile 'Trip') ([System.Windows.Automation.SelectionItemPattern]::Pattern)).Select(); Close-Dialog PrimaryButton
    Assert-Toast '1 item added to "Trip"'
    Open-Album 'Trip' 3; Assert-Photo $fourth
    Select-Named $first; Use-More More Selected.RemoveFromAlbum
    Assert-Text '2 items'; Assert-NoPhoto $first; Assert-Photo $third; Assert-Toast '1 item removed from the album, and still in your library'
    Invoke-Control Nav.Library; Assert-Text '20,000 items'; Assert-Photo $first
    Open-Album 'Trip' 2

    Invoke-Control Nav.Favorites; [void](Wait-For 'the favorites' { (Find-Id Title).Current.Name -eq 'Favorites' -and @(Find-Photos).Count -gt 0 })
    $before = (Find-Id Status).Current.Name; $marked = @(Find-Photos | ForEach-Object { $_.Current.Name })
    Invoke-Control Nav.Library; Assert-Text '20,000 items'
    [void](Get-Name 5); $plain = @(Find-Photos | ForEach-Object { $_.Current.Name } | Where-Object { $marked -notcontains $_ -and $_ -notin $first, $third, $fourth })[0..1]
    Select-Named $plain[0]; Use-More More Selected.Favorite { param($Found) if ($Found.Current.Name -ne 'Add to Favorites') { throw 'The library does not offer to add a favorite.' }; $script:checks++ }
    Assert-Toast '1 item added to Favorites'
    Invoke-Control Nav.Favorites; Assert-Photo $plain[0]
    Select-Named $plain[0]; Use-More More Selected.Favorite { param($Found) if ($Found.Current.Name -ne 'Remove from Favorites') { throw 'Favorites does not offer to remove one.' }; $script:checks++; Assert-Missing Selected.RemoveFromAlbum }
    Assert-Toast '1 item removed from Favorites'; Assert-NoPhoto $plain[0]; Assert-Text $before
    Invoke-Control Nav.Library; Assert-Text '20,000 items'; Assert-Photo $plain[0]

    Write-Step 'Albums and favorites in the viewer'
    Invoke-Control (Find-Named $plain[1]); Use-More Viewer.More Viewer.Favorite; Assert-Toast '1 item added to Favorites'
    Use-More Viewer.More Viewer.AddToAlbum; Assert-Text 'Add 1 item to an album'; Close-Dialog CloseButton
    Use-More Viewer.More Viewer.AddToAlbum
    (Get-Pattern (Get-Tile 'Trip') ([System.Windows.Automation.SelectionItemPattern]::Pattern)).Select(); Close-Dialog PrimaryButton
    Assert-Toast '1 item added to "Trip"'
    Invoke-Control Viewer.Close; Assert-Gone Viewer.Close
    Open-Album 'Trip' 3; Assert-Photo $plain[1]
    Invoke-Control Nav.Favorites; Assert-Photo $plain[1]
    Invoke-Control (Find-Named $plain[1]); Use-More Viewer.More Viewer.AddToAlbum { Assert-Missing Viewer.Favorite }
    Close-Dialog CloseButton
    Invoke-Control Viewer.Close; Assert-Gone Viewer.Close

    Write-Step 'A menu that closes too early'
    Invoke-Control Nav.Library; Assert-Text '20,000 items'; $once = $plain[1] # a favorite already, so nothing changes
    Select-Named $once; $closed = @{ Times = 0 }; Set-Demo hold-changes
    Use-More More Selected.Favorite { if ($closed.Times -lt 2) { $closed.Times++; Close-Menu } }
    Start-Sleep -Seconds 1 # a second choice would say that another change is running, for 12 seconds, and then the message below comes back
    if (Find-Text 'Another change is still running*') { throw 'The item was chosen twice.' }; $script:checks++; Assert-Toast 'Adding to Favorites...'
    if ($closed.Times -ne 2) { throw 'The menu was not opened again.' }; $script:checks++
    Set-Demo hold-changes -Off; Assert-Toast '1 item added to Favorites'
    function Assert-Fails([string]$Pattern, [scriptblock]$Body) { try { & $Body } catch { if ("$_" -notlike $Pattern) { throw }; $script:checks++; return }; throw "This must fail: $Pattern" }
    $closed.Times = 0; Assert-Fails '*closed 4 times before anything was chosen*' { Use-More More Selected.AddToAlbum { $closed.Times++; Close-Menu } }
    if ($closed.Times -ne 4) { throw "Tried $($closed.Times) times." }; $script:checks++; Assert-Missing Album.Name
    $closed.Times = 0; Assert-Fails '*No.Such.Item in the menu*' { Use-Menu { $closed.Times++; Invoke-Control More } No.Such.Item }; Close-Menu
    $closed.Times += 10; Assert-Fails 'Wrong.' { Use-Menu { $closed.Times++; Invoke-Control More } Selected.AddToAlbum { throw 'Wrong.' } }; Close-Menu
    if ($closed.Times -ne 12) { throw 'A mistake in an open menu was tried again.' }; $script:checks++; Assert-Missing Album.Name
    $script:reopened = 0; Clear-Selection

    Write-Step 'New and deleted albums'
    Invoke-Control Nav.Albums; Invoke-Control Albums.New; Assert-Text 'New Album'; Assert-Off PrimaryButton
    Set-Text Album.Name 'Later'; Close-Dialog CloseButton
    Invoke-Control Albums.New; Set-Text Album.Name 'Empty one'; Close-Dialog PrimaryButton
    Assert-Toast 'Album "Empty one" created'; Assert-Name 'Empty one, 0 items'
    if (@(Find-All $element::NameProperty 'Later, 0 items').Count) { throw 'A cancelled album was made.' }; $script:checks++
    Use-Menu { Open-Menu (Get-Tile 'Trip') } Albums.Delete; Assert-Text 'Delete the album "Trip"? Its photos stay in your library.'
    Close-Dialog CloseButton; Assert-Name 'Trip, 3 items'
    Use-Menu { Open-Menu (Get-Tile 'Trip') } Albums.Delete; [void](Find-Id CloseButton); Close-Dialog PrimaryButton
    Assert-Toast 'Album "Trip" deleted. Its photos are still in your library.'
    [void](Wait-For 'the album to go' { -not @(Find-All $element::NameProperty 'Trip, 3 items').Count }); $script:checks++
    Assert-Name 'Empty one, 0 items'
    Invoke-Control Nav.Library; Assert-Text '20,000 items'; foreach ($photo in $third, $fourth, $plain[1]) { Assert-Photo $photo }
    foreach ($album in 'Album 2', 'Album 3') { # shared, smart
        Invoke-Control Nav.Albums; Open-Menu (Get-Tile $album); Start-Sleep -Milliseconds 700; Assert-Missing Albums.Delete
        Invoke-Control (Get-Tile $album); [void](Wait-For "photos of $album" { (Find-Id Title).Current.Name -eq $album -and @(Find-Photos).Count -gt 0 })
        Select-Photo 0; Use-More More Selected.AddToAlbum { Assert-Missing Selected.RemoveFromAlbum }
        Close-Dialog CloseButton
    }

    Write-Step 'No albums and favorites in the shared space, and a narrow window'
    Invoke-Control Nav.Shared; Assert-Text '500 items'; Select-Photo 0; Assert-Text '1 of 500 items selected'
    [void](Find-Id SaveCopy); Assert-Missing More
    Use-Menu { Open-Menu @(Find-Photos)[0] } Open { 'Selected.Favorite', 'Selected.AddToAlbum', 'Selected.RemoveFromAlbum' | ForEach-Object { Assert-Missing $_ } }
    [void](Find-Id Viewer.Close); Assert-Missing Viewer.More
    Invoke-Control Viewer.Close; Assert-Gone Viewer.Close
    Invoke-Control Nav.Library; Assert-Text '20,000 items'; Select-Photo 0
    $size = (Get-Window).Current.BoundingRectangle
    $shape = Get-Pattern (Get-Window) ([System.Windows.Automation.TransformPattern]::Pattern)
    $shape.Resize(100, 100) # the app stops at its smallest size
    [void](Wait-For 'every button inside the narrow window' {
        $edge = (Get-Window).Current.BoundingRectangle; $status = (Find-Id Status).Current.BoundingRectangle; $sync = (Find-Id Sync).Current.BoundingRectangle
        $edge.Width -lt $size.Width -and $sync.Right -le $edge.Right -and $sync.Width -gt 20 -and $status.Width -gt 60
    }); $script:checks++
    $shape.Resize($size.Width, $size.Height)

    Write-Step 'Select all'
    $none = 'Not all photos of this list could be loaded*'
    Clear-Selection; Assert-Text '20,000 items'; Set-Focus; Send-SelectAll; Assert-Text '20,000 of 20,000 items selected'
    Open-Tile 'Album 1'; Set-Focus; Send-SelectAll; Assert-Text '500 of 500 items selected' # more than one page, and the NAS gives no total
    foreach ($meanwhile in 'click', 'escape', 'leave') { # what the user does while the rest loads wins
        Open-Tile 'Album 1'; Set-Focus; Set-Demo hold-pages; Send-SelectAll; Start-Sleep -Milliseconds 300; Assert-Missing SaveCopy
        if ($meanwhile -eq 'click') { Select-Photo 1; Assert-Text '1 of * selected' }
        elseif ($meanwhile -eq 'escape') { Send-Key 0x1B }
        else { Invoke-Control Nav.Albums; [void](Get-Tile 'Album 1') }
        Set-Demo hold-pages -Off; Start-Sleep -Seconds 1
        if ($meanwhile -eq 'click') { Assert-Text '1 of * selected' } else { if ($meanwhile -eq 'leave') { Open-Tile 'Album 1' }; Assert-Missing SaveCopy }
    }
    Open-Tile 'Album 1'; Set-Focus; Set-Demo fail-pages; Send-SelectAll; Assert-Toast $none; Assert-Missing SaveCopy
    Set-Demo fail-pages -Off; Send-SelectAll; Assert-Text '500 of 500 items selected'
    Open-Tile 'Album 1'; Set-Focus; Select-Photo 0; Send-Key 0x23 -Shift; Assert-Text '500 of 500 items selected' # Shift+End

    Write-Step 'The number of photos in an album of more than one page'
    Open-Tile 'Album 1'; Assert-Text '200+ items'; Set-Focus; Send-SelectAll; Assert-Text '500 of 500 items selected'; Clear-Selection; Assert-Text '500 items' # the list before it was scrolled to its end, and this one must still load its start only
    Start-Change (Get-Name 0) Selected.RemoveFromAlbum; Assert-Toast '1 item removed from the album*'; Assert-Text 'About 499 items' # its end is not loaded again yet
    Set-Focus; Send-SelectAll; Assert-Text '499 of 499 items selected'; Clear-Selection; Assert-Text '499 items'
    Select-Named (Get-Name 0); Invoke-Control Delete; [void](Find-Id CloseButton); Close-Dialog PrimaryButton; Assert-Text 'About 498 items'
    Invoke-Control Toast.Action; Assert-Toast 'Restored*'; Invoke-Control Nav.Library; Assert-Text '20,000 items'

    Write-Step 'A change that takes long'
    $wait = 'Another change is still running*'
    Invoke-Control Nav.Library; Assert-Text '20,000 items'
    $held = @(0..11 | ForEach-Object { Get-Name $_ } | Where-Object { $_ -notin $marked -and $_ -ne $plain[1] })
    Set-Demo hold-changes
    Start-Change $held[0] Selected.Favorite; Assert-Toast 'Adding to Favorites...'
    Start-Sleep -Seconds 13; Assert-Toast 'Adding to Favorites...' # longer than other messages stay
    Invoke-Control Delete; Assert-Toast $wait; Assert-Missing PrimaryButton
    Invoke-Control Nav.Favorites; [void](Wait-For 'the favorites' { (Find-Id Title).Current.Name -eq 'Favorites' -and @(Find-Photos).Count -gt 0 }); Assert-NoPhoto $held[0]
    Set-Demo hold-changes -Off; Assert-Photo $held[0]; Assert-Toast '1 item added to Favorites'
    Set-Demo hold-changes; Start-Change $held[0] Selected.Favorite; Assert-Toast 'Removing from Favorites...'
    Open-Photo 0; Assert-Toast $wait; Assert-Missing Viewer.Close
    Invoke-Control Nav.Library; Assert-Text '20,000 items'; Invoke-Control Nav.Favorites; Assert-Photo $held[0] # left and opened again
    Set-Demo hold-changes -Off; Assert-NoPhoto $held[0]

    Invoke-Control Nav.Library; Assert-Text '20,000 items'; Set-Demo hold-changes # a sync that ends meanwhile
    Start-Change $held[0] Selected.Favorite; Assert-Toast 'Adding to Favorites...'; Clear-Selection; Assert-Text '20,000 items'
    Set-Demo new-photo; Invoke-Control Sync
    [void](Wait-For 'the sync' { -not (Test-Path (Join-Path $data 'cache\new-photo')) }); Start-Sleep -Seconds 1; Assert-Text '20,000 items'
    Set-Demo hold-changes -Off; Assert-Text '20,001 items'
    $new = Get-Name 0; if ($new -notlike '*NEW_0001*') { $new = Wait-For 'the new photo' { @(Find-Photos) | ForEach-Object { $_.Current.Name } | Where-Object { $_ -like '*NEW_0001*' } | Select-Object -First 1 } }
    Set-Demo hold-changes; Select-Named $new; Invoke-Control Delete; [void](Find-Id CloseButton)
    Close-Dialog PrimaryButton; Assert-Toast 'Deleting...'; Set-Demo hold-changes -Off; Assert-Text '20,000 items'; Assert-Toast '1 item deleted'

    Set-Focus; Set-Demo hold-changes # the last delete could be undone, but not now
    Start-Change $held[1] Selected.AddToAlbum; Set-Text Album.Name 'Filling'
    Invoke-Control Delete; Start-Sleep -Milliseconds 500 # the open question says enough
    if (Find-Text $wait) { throw 'A message about a running change while a dialog asks.' }; $script:checks++
    Close-Dialog PrimaryButton; Assert-Toast 'Adding to the album...'
    Send-Key 0x5A -Control; Assert-Toast $wait
    Invoke-Control Nav.Albums; Assert-Name 'Filling, 0 items'; Invoke-Control (Get-Tile 'Filling'); Assert-Text 'No photos'
    Set-Demo hold-changes -Off; Assert-Photo $held[1]; Assert-Text '1 item'
    foreach ($place in 'album', 'albums') { # an album that was there before, opened or listed during the change
        $count, $photo = $(if ($place -eq 'album') { 2, $held[2] } else { 3, $held[3] })
        Invoke-Control Nav.Library; Assert-Text '20,000 items'; Set-Demo hold-changes; Start-Change $photo Selected.AddToAlbum
        (Get-Pattern (Get-Tile 'Filling') ([System.Windows.Automation.SelectionItemPattern]::Pattern)).Select(); Close-Dialog PrimaryButton
        if ($place -eq 'album') { Open-Tile 'Filling'; Assert-NoPhoto $photo } else { Invoke-Control Nav.Albums; Assert-Name 'Filling, 2 items' }
        Set-Demo hold-changes -Off
        if ($place -eq 'album') { Assert-Photo $photo } else { Assert-Name 'Filling, 3 items' }
    }
    Open-Tile 'Filling'; Set-Demo hold-changes; Start-Change $held[1] Selected.RemoveFromAlbum; Assert-Toast 'Removing from the album...'
    Open-Tile 'Filling'; Assert-Photo $held[1]; Set-Demo hold-changes -Off; Assert-NoPhoto $held[1]; Assert-Photo $held[2]

    Invoke-Control (Find-Named $held[2]); Set-Demo hold-changes; Use-More Viewer.More Viewer.Favorite
    $viewer = @{ Close = { Invoke-Control Viewer.Close }; Escape = { Send-Key 0x1B }; Next = { Invoke-Control Viewer.Next }; Delete = { Invoke-Control Viewer.Delete }; Edit = { Invoke-Control Viewer.Edit }
        Favorite = { Use-More Viewer.More Viewer.Favorite } }
    foreach ($action in $viewer.Keys) {
        Set-Demo hold-changes -Off; Assert-Toast '1 item added to Favorites'
        Set-Demo hold-changes; Use-More Viewer.More Viewer.Favorite; Assert-Toast 'Adding to Favorites...'
        & $viewer[$action]; Assert-Toast $wait; [void](Find-Id Viewer.Close); Assert-Missing Editor.Save; Assert-Missing PrimaryButton
    }
    Set-Demo hold-changes -Off; Assert-Toast '1 item added to Favorites'; Invoke-Control Viewer.Close; Assert-Gone Viewer.Close
    Set-Demo hold-changes; Invoke-Control Nav.Albums; Use-Menu { Open-Menu (Get-Tile 'Filling') } Albums.Delete; [void](Find-Id CloseButton); Close-Dialog PrimaryButton
    Assert-Toast 'Deleting the album...'; Set-Demo hold-changes -Off; Assert-Toast 'Album "Filling" deleted*'
    [void](Wait-For 'the album to go' { -not @(Find-All $element::NameProperty 'Filling, 2 items').Count }); $script:checks++

    Write-Step 'Progress before a question, and Cancel'
    function Select-Unloaded { # a sync loads the list again, so its pages are missing again
        Set-Demo hold-pages; Invoke-Control Sync; Start-Sleep -Seconds 1; [void](Wait-For 'the sync' { (Find-Id Sync).Current.IsEnabled }); Set-Focus; Send-SelectAll; Assert-Text '20,000 of 20,000 items selected'
    }
    function Find-Picker { foreach ($in in $element::RootElement, (Get-Window)) { $in.FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.PropertyCondition]::new($element::ClassNameProperty, '#32770')) | Where-Object { $_.Current.ProcessId -eq $app.Id } | Select-Object -First 1 } }
    function Assert-NoPicker { if (Find-Picker) { throw 'Windows asks where to save.' }; $script:checks++ }
    $file = { param($Photo) $Photo -replace '^\w+ ([^,]+),.*', '$1' }
    Invoke-Control Nav.Library; Assert-Text '20,000 items'; $asked, $other = (Get-Name 0), (Get-Name 2)
    Select-Named $asked; Set-Demo hold-bin
    Invoke-Control Delete; Assert-Toast 'Preparing to delete...'; Assert-Missing PrimaryButton
    Invoke-Control Toast.Action; Assert-Gone Toast; Set-Demo hold-bin -Off; Start-Sleep -Seconds 1 # the answer comes, and nobody wants it any more
    Assert-Missing PrimaryButton; Assert-Text '1 of 20,000 items selected'; Assert-Photo $asked
    Set-Demo hold-bin; Invoke-Control Delete; Assert-Toast 'Preparing to delete...'
    Invoke-Control Delete; Assert-Toast $wait; Start-Sleep -Seconds 13; Assert-Toast 'Preparing to delete...' # back after the other message
    Clear-Selection; Select-Named $other; Set-Demo hold-bin -Off # the question is about what was selected when the user asked
    Assert-Text "Delete ""$(& $file $asked)""?*"; Assert-Missing Toast; Close-Dialog CloseButton; Assert-Photo $asked; Assert-Photo $other
    Clear-Selection; Set-Focus; Send-SelectAll; Assert-Text '20,000 of 20,000 items selected'; Set-Demo hold-pages
    Use-More More Selected.AddToAlbum; Assert-Toast 'Loading the selected photos...'; Assert-Missing Album.Name
    Invoke-Control Toast.Action; Assert-Gone Toast; Set-Demo hold-pages -Off; Start-Sleep -Seconds 1; Assert-Missing Album.Name; Assert-Missing Toast
    Clear-Selection; Select-Unloaded
    Use-More More Selected.AddToAlbum; Assert-Toast 'Loading the selected photos...'
    Set-Demo hold-pages -Off; Assert-Text 'Add 20,000 items to an album'; Assert-Missing Toast; Close-Dialog CloseButton; Clear-Selection
    Select-Unloaded; Set-Demo hold-bin; Invoke-Control Delete; Assert-Toast 'Preparing to delete...' # while the photos load
    Set-Demo hold-pages -Off; Start-Sleep -Seconds 3; if (-not (Find-Text 'Preparing to delete...')) { throw 'The message is gone while the recycle bin is checked.' }; $script:checks++; Assert-Missing PrimaryButton
    Invoke-Control Toast.Action; Assert-Gone Toast; Set-Demo hold-bin -Off; Start-Sleep -Seconds 1; Assert-Missing PrimaryButton; Clear-Selection
    Select-Unloaded; Invoke-Control Delete; Assert-Toast 'Preparing to delete...'
    Invoke-Control Toast.Action; Assert-Gone Toast; Set-Demo hold-pages -Off; Start-Sleep -Seconds 2; Assert-Missing PrimaryButton; Assert-Missing Toast; Clear-Selection
    Select-Unloaded; Invoke-Control Delete; Assert-Toast 'Preparing to delete...'; Clear-Selection; Select-Named $other
    Set-Demo hold-pages -Off; Assert-Text 'Delete 20,000 items?*'; Assert-Missing Toast; Close-Dialog CloseButton; Clear-Selection; Assert-Text '20,000 items'
    Select-Unloaded; Invoke-Control SaveCopy; Assert-Toast 'Loading the selected photos...'
    Invoke-Control Toast.Action; Assert-Gone Toast; Set-Demo hold-pages -Off; Start-Sleep -Seconds 2; Assert-NoPicker; Assert-Missing Toast; Clear-Selection
    Select-Unloaded; Invoke-Control SaveCopy; Assert-Toast 'Loading the selected photos...'; Clear-Selection
    Set-Demo hold-changes; Start-Change $asked Selected.Favorite; Assert-Toast 'Adding to Favorites...' # a change can run beside it
    Set-Demo hold-pages -Off; $picker = Wait-For 'the question where to save' { Find-Picker }; $script:checks++
    Assert-Toast 'Adding to Favorites...' # the end of the loading takes only its own message away
    (Get-Pattern $picker ([System.Windows.Automation.WindowPattern]::Pattern)).Close(); [void](Wait-For 'the question to close' { -not (Find-Picker) })
    Set-Demo hold-changes -Off; Assert-Toast '1 item added to Favorites'; Clear-Selection

    Write-Step 'A sign out while the photos for a delete load'
    Select-Unloaded; Invoke-Control SaveCopy; Assert-Toast 'Loading the selected photos...'; Invoke-Control Delete; Assert-Toast 'Preparing to delete...'
    Invoke-Control SettingsItem; Invoke-Control SignOut; Assert-Text 'Sign in to your NAS'
    Set-Text Password 'secret'; Invoke-Control SignIn # the device is known, so without a code
    Assert-Text '20,000 items'; Assert-Missing Toast; Set-Demo hold-pages -Off; Start-Sleep -Seconds 3
    Assert-Missing PrimaryButton; Assert-NoPicker; Assert-Missing Toast; Assert-Text '20,000 items'
    Open-Photo 0; Start-Sleep -Seconds 2; Invoke-Control Viewer.Close; Assert-Gone Viewer.Close # the sign out removed the originals, and the next step wants one

    Write-Step 'A list that receives a photo while another one is selected'
    Invoke-Control Nav.Favorites; [void](Wait-For 'the favorites' { (Find-Id Title).Current.Name -eq 'Favorites' -and @(Find-Photos).Count -gt 0 })
    $inside = @(Find-Photos | ForEach-Object { $_.Current.Name })
    Invoke-Control Nav.Library; Assert-Text '20,000 items'; [void](Get-Name 5)
    $comes = @(Find-Photos | ForEach-Object { $_.Current.Name } | Where-Object { $_ -notin $inside })[0]
    Set-Demo hold-changes; Start-Change $comes Selected.Favorite; Assert-Toast 'Adding to Favorites...'
    Invoke-Control Nav.Favorites; [void](Wait-For 'the favorites' { (Find-Id Title).Current.Name -eq 'Favorites' -and @(Find-Photos).Count -gt 0 })
    $stays = Get-Name 1; Select-Named $stays; Set-Demo hold-changes -Off; Assert-Toast '1 item added to Favorites'; Start-Sleep -Seconds 1
    Assert-Text '1 of * selected'; Assert-NoPhoto $comes # the places must not move under the selection
    if ((Find-Named $stays).Current.Name -notlike '*, selected') { throw 'Another photo is selected now.' }; $script:checks++
    Clear-Selection; Assert-Photo $comes; Assert-Photo $stays

    Write-Step 'Settings and sign out'
    Invoke-Control Nav.Library; Assert-Text '20,000 items'; Set-Demo hold-changes # hangs on into the next session
    Start-Change $held[4] Selected.Favorite; Assert-Toast 'Adding to Favorites...'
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
    Select-Photo 0; Use-More More Selected.AddToAlbum; Assert-Text 'Add 1 item to an album'; Close-Dialog CloseButton # the change of the last user holds nobody up
    Set-Demo hold-changes -Off; Start-Sleep -Milliseconds 500; Clear-Selection; Assert-Text '20,000 items'
    Assert-Missing Toast # nor does it tell this one how it went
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
    Write-Step ("UI test passed: {0} checks in {1:0} s, menus opened again: {2}" -f $script:checks, $watch.Elapsed.TotalSeconds, $script:reopened)
}
catch {
    Write-Host "UI test failed after $($script:checks) checks: $_"
    if (-not $app.HasExited) { Write-Host 'On screen:'; (Get-Window).FindAll($below, [System.Windows.Automation.Condition]::TrueCondition) | Where-Object { $_.Current.Name } | Select-Object -First 80 | ForEach-Object { Write-Host "  $($_.Current.AutomationId) | $($_.Current.Name)" } }
    throw
}
finally { if (-not $app.HasExited) { Stop-Process -Id $app.Id } }
