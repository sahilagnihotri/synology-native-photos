<#
Uses the Windows app with REAL mouse and keyboard input, for what UI Automation
cannot do: dragging photos out, shortcuts, menus, moving an enlarged photo and
the crop. Runs on the made up library of the Debug build only (argument "demo").

It takes over the mouse and the keyboard for about a minute, so it starts only
after nobody has used the PC for -IdleSeconds, and stops at once when somebody
does. Before every click it checks that the window under the mouse is one of
its own, and before every key that the app has the focus.
Usage: scripts/windows/test-input.ps1 [-NoBuild] [-IdleSeconds 120] [-WaitMinutes 60]
Ends with code 0 (passed), 1 (failed) or 3 (the PC was in use).
#>
param([switch]$NoBuild, [int]$IdleSeconds = 120, [int]$WaitMinutes = 60)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\common.ps1"
if (-not $NoBuild) { & "$PSScriptRoot\build-app.ps1" -Configuration Debug }
. "$PSScriptRoot\ui-common.ps1"
Add-Type -AssemblyName System.Windows.Forms
Add-Type @'
using System; using System.Runtime.InteropServices; using System.Threading;
public sealed class InUseException : Exception { public InUseException(string m) : base(m) { } }
public static class Hand {
  [StructLayout(LayoutKind.Sequential)] struct Mouse { public int X, Y; public uint Data, Flags, Time; public IntPtr Extra; }
  [StructLayout(LayoutKind.Sequential)] struct Keys { public ushort Vk, Scan; public uint Flags, Time; public IntPtr Extra; }
  [StructLayout(LayoutKind.Explicit)] struct Any { [FieldOffset(0)] public Mouse M; [FieldOffset(0)] public Keys K; }
  [StructLayout(LayoutKind.Sequential)] struct Input { public uint Type; public Any A; }
  [StructLayout(LayoutKind.Sequential)] struct Last { public uint Size, Tick; }
  [StructLayout(LayoutKind.Sequential)] public struct P { public int X, Y; }
  [DllImport("user32.dll", SetLastError = true)] static extern uint SendInput(uint n, Input[] i, int size);
  [DllImport("user32.dll")] static extern bool GetLastInputInfo(ref Last l);
  [DllImport("user32.dll")] static extern int GetSystemMetrics(int i);
  [DllImport("user32.dll")] static extern IntPtr WindowFromPoint(P p);
  [DllImport("user32.dll")] static extern IntPtr GetAncestor(IntPtr h, uint f);
  [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll")] static extern uint MapVirtualKey(uint c, uint t);
  [DllImport("user32.dll")] static extern IntPtr OpenInputDesktop(uint f, bool i, uint a);
  [DllImport("user32.dll")] static extern bool CloseDesktop(IntPtr h);
  [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr c);
  [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int w, int b, uint f);
  static uint mark; static bool down;
  static uint LastTick() { var l = new Last { Size = 8 }; GetLastInputInfo(ref l); return l.Tick; }
  public static double Idle() { return unchecked((uint)Environment.TickCount - LastTick()) / 1000.0; }
  public static bool Locked() { var d = OpenInputDesktop(0, false, 0x100); if (d == IntPtr.Zero) return true; CloseDesktop(d); return false; }
  public static void Begin() { mark = LastTick(); }
  public static void Guard() { if (LastTick() != mark) throw new InUseException("Somebody is using the PC."); if (Locked()) throw new InUseException("The PC is locked."); }
  static void Send(Input i) { Guard(); Raw(i); }
  [DllImport("user32.dll")] static extern bool GetCursorPos(out P p);
  // While Windows drags, it makes input of its own. So there the place of the mouse tells whether somebody moved it.
  static P at;
  static void During(int x, int y, uint flags) {
    P now; GetCursorPos(out now); if (Math.Abs(now.X - at.X) > 3 || Math.Abs(now.Y - at.Y) > 3) throw new InUseException("Somebody moved the mouse.");
    if (Locked()) throw new InUseException("The PC is locked.");
    Raw(M(x, y, flags)); at = new P { X = x, Y = y }; }
  static void Raw(Input i) { if (SendInput(1, new[] { i }, Marshal.SizeOf(typeof(Input))) != 1) throw new InUseException("Windows refused the input."); Thread.Sleep(15); mark = LastTick(); }
  static Input M(int x, int y, uint flags) {
    int l = GetSystemMetrics(76), t = GetSystemMetrics(77), w = GetSystemMetrics(78), h = GetSystemMetrics(79);
    var i = new Input(); i.A.M.X = (int)Math.Round((x - l) * 65535.0 / (w - 1)); i.A.M.Y = (int)Math.Round((y - t) * 65535.0 / (h - 1)); i.A.M.Flags = flags | 0xC001; return i; }
  static Input K(int vk, bool up) { var i = new Input { Type = 1 }; i.A.K.Vk = (ushort)vk; i.A.K.Scan = (ushort)MapVirtualKey((uint)vk, 0);
    bool ext = vk >= 0x21 && vk <= 0x2E || vk == 0x5D; i.A.K.Flags = (up ? 2u : 0) | (ext ? 1u : 0); return i; }
  static uint PidOf(IntPtr h) { uint p; GetWindowThreadProcessId(h, out p); return p; }
  static void Own(int x, int y, int pid, IntPtr window) {
    var h = GetAncestor(WindowFromPoint(new P { X = x, Y = y }), 2);
    if (h != window && PidOf(h) != (uint)pid) throw new InvalidOperationException("Another window is under the mouse at " + x + "," + y + ". Nothing was clicked."); }
  public static void Move(int x, int y) { Send(M(x, y, 0)); }
  public static void Click(int x, int y, bool right, int pid) { Move(x, y); Thread.Sleep(60); Own(x, y, pid, IntPtr.Zero); Send(M(x, y, right ? 8u : 2u)); Send(M(x, y, right ? 16u : 4u)); }
  public static void Drag(int x, int y, int tx, int ty, int pid, IntPtr target) {
    Move(x, y); Thread.Sleep(60); Own(x, y, pid, IntPtr.Zero); Send(M(x, y, 2)); down = true; at = new P { X = x, Y = y };
    for (int i = 1; i <= 25; i++) { During(x + (tx - x) * i / 25, y + (ty - y) * i / 25, 0); Thread.Sleep(20); }
    Thread.Sleep(400); Own(tx, ty, pid, target); During(tx, ty, 0); During(tx, ty, 4); down = false; Thread.Sleep(600); mark = LastTick(); }
  public static void Press(int pid, params int[] keys) {
    if (PidOf(GetForegroundWindow()) != (uint)pid) throw new InvalidOperationException("The app does not have the focus. No key was sent.");
    int n = 0; try { foreach (var k in keys) { Send(K(k, false)); n++; } }
    finally { while (n-- > 0) Raw(K(keys[n], true)); } }
  // A drag that is cut short must drop nothing: Escape first, then the button.
  public static void Release() { if (!down) return; down = false; Raw(K(0x1B, false)); Raw(K(0x1B, true)); var i = new Input(); i.A.M.Flags = 4; Raw(i); }
}
'@
[void][Hand]::SetProcessDpiAwarenessContext([IntPtr]-4)
$Ctrl, $Shift, $Tab, $Esc, $Space, $Left, $Up, $Right, $Down, $Del, $Menu, $F10, $Plus, $Minus = 0x11, 0x10, 0x09, 0x1B, 0x20, 0x25, 0x26, 0x27, 0x28, 0x2E, 0x5D, 0x79, 0xBB, 0xBD

function Send-Keys([int[]]$Keys) { [Hand]::Press($app.Id, $Keys); Start-Sleep -Milliseconds 120 }
function Get-Middle($Control) { $r = $Control.Current.BoundingRectangle; [int]($r.X + $r.Width / 2), [int]($r.Y + $r.Height / 2) }
function Send-Click($Control, [switch]$RightButton) { $x, $y = Get-Middle $Control; [Hand]::Click($x, $y, $RightButton, $app.Id); Start-Sleep -Milliseconds 150 }
function Get-Photo([int]$Number) { @(Wait-For "photo $Number" { $all = @(Find-Photos | Where-Object { -not $_.Current.IsOffscreen }); if ($all.Count -gt $Number) { $all } })[$Number] }
function Get-MenuItem([string]$Name) { @(Find-All $element::NameProperty $Name) | Where-Object { $_.Current.ControlType -eq [System.Windows.Automation.ControlType]::MenuItem -and -not $_.Current.IsOffscreen } | Select-Object -First 1 }
$failed = [System.Collections.Generic.List[string]]::new()
# One failure does not hide the others.
function Test-Step([string]$Name, [scriptblock]$Body) {
    try { & $Body; $script:checks++; Write-Host "  ok      $Name" }
    catch {
        if ($_.Exception -is [InUseException] -or $_.Exception.InnerException -is [InUseException]) { throw }
        $failed.Add($Name); Write-Host "  FAILED  $Name : $($_.Exception.Message)"
        try {
            $f = $element::FocusedElement.Current
            if ($f.ProcessId -eq $app.Id) { Write-Host "          focus: $($f.ControlType.ProgrammaticName) $($f.ClassName) '$($f.AutomationId)' '$($f.Name)' at $($f.BoundingRectangle)" } else { Write-Host '          focus: another program' }
            $texts = @(Find-All $element::ControlTypeProperty ([System.Windows.Automation.ControlType]::Text)) | Where-Object { -not $_.Current.IsOffscreen } | ForEach-Object { $_.Current.Name }
            Write-Host "          on screen: $(($texts | Select-Object -First 25) -join ' | ')"
        } catch { Write-Host "          no details: $($_.Exception.Message)" }
    }
}
function Expect([string]$What, [scriptblock]$Test) { [void](Wait-For $What $Test 6) }

$limit = (Get-Date).AddMinutes($WaitMinutes)
while ([Hand]::Idle() -lt $IdleSeconds -or [Hand]::Locked()) {
    if ((Get-Date) -gt $limit) { Write-Host 'The PC was in use the whole time. Nothing was tried.'; exit 3 }
    Start-Sleep -Seconds 2
}

$drop = Join-Path ([System.IO.Path]::GetTempPath()) "MySynologyPhotos-drop-$PID"
$received = "$drop.txt"
New-Item $drop -ItemType Directory | Out-Null
$form = $folder = $app = $null
$code = 0
if (Test-Path $data) { Remove-Item $data -Recurse -Force } # only ever holds the made up library
[Hand]::Begin()
try {
    $app = Start-Process (Join-Path $RepoRoot 'build\windows\dotnet\bin\MySynologyPhotos.App\debug_win-x64\MySynologyPhotos.exe') -ArgumentList 'demo', 'away' -PassThru
    [void](Wait-For 'the window' { $app.Refresh(); $app.MainWindowHandle -ne 0 } 30)
    $screen = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
    $half = [int]($screen.Width * .62)
    [void][Hand]::SetWindowPos($app.MainWindowHandle, [IntPtr]-1, $screen.X, $screen.Y, $half, $screen.Height, 0) # on top, so clicks reach it

    Write-Step 'Start without the NAS'
    Test-Step 'click "Try again"' { Assert-Text '*The made up NAS is away.*'; Send-Click (Find-Id RetryRestore); Assert-Text '20,000 items' }

    Write-Step 'Shortcuts in the library'
    Test-Step 'Ctrl with an arrow and Space adds a photo' { Send-Click (Get-Photo 0); Assert-Text '1 of 20,000 items selected'; Send-Keys $Ctrl, $Right; Send-Keys $Ctrl, $Right; Send-Keys $Ctrl, $Space; if (@(Find-All $element::AutomationIdProperty 'Viewer.Close').Count) { throw 'Ctrl+Space opened the photo.' }; Assert-Text '2 of 20,000 items selected' }
    Test-Step 'Shift with an arrow extends, Escape clears' { Send-Click (Get-Photo 0); Send-Keys $Shift, $Right; Send-Keys $Shift, $Right; Assert-Text '3 of 20,000 items selected'; Send-Keys $Esc; Assert-Text '20,000 items' }
    Test-Step 'Ctrl+B closes and opens the sidebar' {
        $wide = (Get-Photo 0).Current.BoundingRectangle.X
        Send-Keys $Ctrl, 0x42; Expect 'the sidebar to close' { (Get-Photo 0).Current.BoundingRectangle.X -lt $wide - 50 }
        Send-Keys $Ctrl, 0x42; Expect 'the sidebar to open' { [Math]::Abs((Get-Photo 0).Current.BoundingRectangle.X - $wide) -lt 5 }
    }
    Test-Step 'Ctrl with plus and minus zooms' {
        $size = (Get-Photo 0).Current.BoundingRectangle.Width
        Send-Keys $Ctrl, $Plus; Send-Keys $Ctrl, $Plus; Expect 'larger photos' { (Get-Photo 0).Current.BoundingRectangle.Width -gt $size * 1.1 }
        1..4 | ForEach-Object { Send-Keys $Ctrl, $Minus }; Expect 'smaller photos' { (Get-Photo 0).Current.BoundingRectangle.Width -lt $size * .95 }
        Send-Keys $Ctrl, $Plus; Send-Keys $Ctrl, $Plus
    }
    Test-Step 'Delete, confirm, Ctrl+Z' {
        Send-Click (Get-Photo 0); Send-Keys $Del; Assert-Text 'Delete "*"?*'; Close-Dialog PrimaryButton; Assert-Text '19,999 items'
        Send-Keys $Ctrl, 0x5A; Assert-Text '20,000 items'
    }

    Write-Step 'Menus'
    foreach ($way in 'the right button', 'the menu key', 'Shift+F10') {
        Test-Step "menu of a photo with $way" {
            Send-Click (Get-Photo 1)
            if ($way -eq 'the right button') { Send-Click (Get-Photo 1) -RightButton } elseif ($way -eq 'the menu key') { Send-Keys $Menu } else { Send-Keys $Shift, $F10 }
            Expect 'the menu' { Get-MenuItem 'Open' }; Send-Keys $Esc; Expect 'the menu to close' { -not (Get-MenuItem 'Open') }
        }
    }

    Write-Step 'Drag to Explorer and to another program'
    $before = @((New-Object -ComObject Shell.Application).Windows() | ForEach-Object { $_.HWND })
    Start-Process explorer.exe "`"$drop`""
    $folder = Wait-For 'the Explorer window' { (New-Object -ComObject Shell.Application).Windows() | Where-Object { $_.Document.Folder.Self.Path -eq $drop } | Select-Object -First 1 }
    $side = $screen.X + $half; $width = $screen.Width - $half; $middle = [int]($screen.Height / 2)
    if ($before -contains $folder.HWND) { throw 'Explorer opened the test folder in a window that was open before.' }
    [void][Hand]::SetWindowPos([IntPtr]$folder.HWND, [IntPtr]-1, $side, $screen.Y, $width, $middle, 0x10)
    $target = "Add-Type -AssemblyName System.Windows.Forms; `$f=New-Object Windows.Forms.Form -Property @{Text='Drop here';TopMost=`$true;AllowDrop=`$true;ShowInTaskbar=`$false;StartPosition='Manual'}; `$f.add_DragEnter({`$_.Effect='Copy'}); `$f.add_DragDrop({[IO.File]::WriteAllLines('$received',[string[]]`$_.Data.GetData('FileDrop'))}); [void]`$f.ShowDialog()"
    $form = Start-Process powershell.exe -ArgumentList '-NoProfile', '-STA', '-EncodedCommand', ([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($target))) -WindowStyle Hidden -PassThru
    $formWindow = Wait-For 'the drop window' { $element::RootElement.FindFirst([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.AndCondition]::new([System.Windows.Automation.PropertyCondition]::new($element::ProcessIdProperty, $form.Id), [System.Windows.Automation.PropertyCondition]::new($element::NameProperty, 'Drop here'))) }
    $formHandle = [IntPtr]$formWindow.Current.NativeWindowHandle
    [void][Hand]::SetWindowPos($formHandle, [IntPtr]-1, $side, $screen.Y + $middle, $width, $screen.Height - $middle, 0x10)
    [Hand]::Begin()
    $explorerX, $explorerY = [int]($side + $width * .65), [int]($screen.Y + $middle * .7)
    function Send-Drag([int]$Photo, [int]$X, [int]$Y, [IntPtr]$To) { $px, $py = Get-Middle (Get-Photo $Photo); Start-Sleep -Milliseconds 700 <# or a click before makes it a double click #>; [Hand]::Drag($px, $py, $X, $Y, $app.Id, $To) }
    Test-Step 'the first drag loads the original' { Send-Click (Get-Photo 0); Send-Drag 0 $explorerX $explorerY $folder.HWND; Assert-Text 'Ready to drag' }
    Test-Step 'one photo to Explorer' {
        Send-Drag 0 $explorerX $explorerY $folder.HWND
        Expect 'the file in the folder' { @(Get-ChildItem $drop -File).Count -eq 1 }
        $file = Get-ChildItem $drop -File; Write-Host "          $($file.Name), $($file.Length) bytes, read only: $($file.IsReadOnly)"
        if ($file.Length -ne 36578358 -or $file.Name -notlike 'IMG_*') { throw 'The file is not the original.' }
    }
    Test-Step 'two photos to another program' {
        Send-Click (Get-Photo 0); Send-Keys $Shift, $Right; Assert-Text '2 of 20,000 items selected'
        $x, $y = [int]($side + $width / 2), [int]($screen.Y + $middle * 1.5)
        Send-Drag 0 $x $y $formHandle; Assert-Text '2 originals are ready to drag'
        Send-Drag 0 $x $y $formHandle; Expect 'two files' { (Test-Path $received) -and @(Get-Content $received | Where-Object { Test-Path $_ }).Count -eq 2 }
    }

    Write-Step 'Viewer'
    Test-Step 'Space opens and closes a photo' { Send-Click (Get-Photo 0); Send-Keys $Space; [void](Find-Id Viewer.Close); Start-Sleep -Milliseconds 700; Send-Keys $Space; Assert-Gone Viewer.Close }
    Test-Step 'plus enlarges, the mouse moves the photo' {
        Send-Keys $Space; [void](Find-Id Viewer.Close); Start-Sleep -Milliseconds 700
        1..5 | ForEach-Object { Send-Keys $Plus }
        $scroll = Wait-For 'the enlarged photo' { @((Find-Id Viewer).FindAll($below, [System.Windows.Automation.PropertyCondition]::new($element::ClassNameProperty, 'ScrollViewer'))) | Where-Object { $p = Get-Pattern $_ ([System.Windows.Automation.ScrollPattern]::Pattern); $p -and $p.Current.HorizontallyScrollable -and $p.Current.HorizontalViewSize -lt 50 } | Select-Object -First 1 }
        $p = Get-Pattern $scroll ([System.Windows.Automation.ScrollPattern]::Pattern); $from = $p.Current.HorizontalScrollPercent
        $x, $y = Get-Middle $scroll; [Hand]::Drag($x, $y, $x - [int]($scroll.Current.BoundingRectangle.Width / 3), $y, $app.Id, [IntPtr]::Zero)
        Expect 'the photo to follow the mouse' { $p.Current.HorizontalScrollPercent -gt $from + 5 }
    }
    Test-Step 'keys work after a click on the photo' {
        Start-Sleep -Milliseconds 700; Send-Click (Find-Id Viewer.Picture); Send-Keys 0x49; Assert-Text 'Demo Camera'
        Send-Keys 0x49; Expect 'the details to close' { -not (Find-Text 'Demo Camera') -or (Find-Text 'Demo Camera').Current.IsOffscreen }
    }
    Test-Step 'crop with Tab and the arrow keys' {
        Send-Keys 0x30 # the focus stays in the viewer
        Invoke-Control Viewer.Edit; [void](Find-Id Editor.Save); Start-Sleep -Milliseconds 500
        $corner = { @(Find-All $element::NameProperty 'Upper left corner of the crop')[0] }
        for ($i = 0; $i -lt 12 -and -not (& $corner).Current.HasKeyboardFocus; $i++) { Send-Keys $Tab }
        if (-not (& $corner).Current.HasKeyboardFocus) { throw 'Tab does not reach the corner.' }
        $at = (& $corner).Current.BoundingRectangle
        1..10 | ForEach-Object { Send-Keys $Right }; 1..5 | ForEach-Object { Send-Keys $Down }
        Expect 'the corner to move' { $now = (& $corner).Current.BoundingRectangle; $now.X -gt $at.X + 20 -and $now.Y -gt $at.Y + 5 }
        Expect 'Save to be on' { (Find-Id Editor.Save).Current.IsEnabled }
        Send-Keys $Esc; Assert-Text 'Your changes to this photo are not saved*'; Close-Dialog PrimaryButton; Assert-Gone Editor.Save
    }
    Test-Step 'Escape closes the viewer' { Invoke-Control Viewer.Info; Send-Keys $Esc; Assert-Gone Viewer.Close }
    Test-Step 'Space plays and pauses a video' {
        $video = Wait-For 'a video' { Find-Photos | Where-Object { $_.Current.Name -like 'Video *' -and -not $_.Current.IsOffscreen } | Select-Object -First 1 }
        Send-Click $video; Send-Keys $Space; [void](Find-Id Viewer.Close)
        $button = { (@(Find-All $element::AutomationIdProperty 'PlayPauseButton')[0]).Current.Name }
        $first = Wait-For 'the player' { & $button } 20; Start-Sleep -Milliseconds 700
        $first = & $button; Send-Keys $Space; Expect "another state than $first" { (& $button) -ne $first }
        Send-Keys $Space; Expect "the state $first again" { (& $button) -eq $first }
        [void](Find-Id Viewer.Close); Send-Keys $Esc; Assert-Gone Viewer.Close
    }
    $log = Join-Path $data 'last-error.txt'
    if (Test-Path $log) { $failed.Add('no error in the log'); Get-Content $log -TotalCount 12 }
    if ($failed.Count) { Write-Host "FAILED: $($failed -join '; ')"; $code = 1 } else { Write-Step 'Input test passed' }
}
catch {
    if ($_.Exception -is [InUseException] -or $_.Exception.InnerException -is [InUseException]) { Write-Host "Stopped: $($_.Exception.Message)"; $code = 3 }
    else { Write-Host "FAILED: $_"; $code = 1 }
}
finally {
    [Hand]::Release()
    if ($folder) { try { $folder.Quit() } catch { } }
    foreach ($p in $form, $app) { if ($p -and -not $p.HasExited) { Stop-Process -Id $p.Id } }
    # Only what this script made. The dropped copies are read only.
    Get-ChildItem $drop -File | ForEach-Object { $_.IsReadOnly = $false; Remove-Item $_.FullName }
    Remove-Item $drop; if (Test-Path $received) { Remove-Item $received }
}
exit $code
