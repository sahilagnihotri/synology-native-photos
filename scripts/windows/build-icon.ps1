<#
Draws the icon of the Windows app: Assets\AppIcon.png (256) and AppIcon.ico.
Both files are tracked, so this is needed only to change the drawing.
Usage: scripts/windows/build-icon.ps1
#>
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\common.ps1"
Add-Type -AssemblyName System.Drawing
$assets = Join-Path $WindowsDir 'src\MySynologyPhotos.App\Assets'

function New-Picture([int]$Size) {
    $bitmap = [System.Drawing.Bitmap]::new($Size, $Size)
    $g = [System.Drawing.Graphics]::FromImage($bitmap)
    $g.SmoothingMode = 'AntiAlias'
    $g.ScaleTransform($Size / 256, $Size / 256)
    $card = [System.Drawing.Drawing2D.GraphicsPath]::new()
    foreach ($corner in @(8, 8, 180), @(148, 8, 270), @(148, 148, 0), @(8, 148, 90)) { $card.AddArc($corner[0], $corner[1], 100, 100, $corner[2], 90) }
    $card.CloseFigure()
    $sky = [System.Drawing.Drawing2D.LinearGradientBrush]::new([System.Drawing.Point]::new(0, 0), [System.Drawing.Point]::new(0, 256),
        [System.Drawing.Color]::FromArgb(255, 34, 116, 214), [System.Drawing.Color]::FromArgb(255, 122, 205, 240))
    $g.FillPath($sky, $card)
    $g.SetClip($card)
    $g.FillEllipse([System.Drawing.SolidBrush]::new([System.Drawing.Color]::FromArgb(255, 255, 209, 84)), 160, 44, 52, 52)
    $points = { param($xy) $p = @(); for ($i = 0; $i -lt $xy.Count; $i += 2) { $p += [System.Drawing.PointF]::new($xy[$i], $xy[$i + 1]) }; , [System.Drawing.PointF[]]$p }
    $g.FillPolygon([System.Drawing.SolidBrush]::new([System.Drawing.Color]::FromArgb(255, 32, 84, 128)), (& $points @(96, 256, 184, 122, 280, 256)))
    $g.FillPolygon([System.Drawing.SolidBrush]::new([System.Drawing.Color]::White), (& $points @(-20, 256, 96, 84, 214, 256)))
    $g.Dispose()
    $stream = [System.IO.MemoryStream]::new()
    $bitmap.Save($stream, [System.Drawing.Imaging.ImageFormat]::Png)
    $bitmap.Dispose()
    , $stream.ToArray()
}

$sizes = 16, 20, 24, 32, 40, 48, 64, 128, 256
$pictures = $sizes | ForEach-Object { , (New-Picture $_) }
[System.IO.File]::WriteAllBytes((Join-Path $assets 'AppIcon.png'), $pictures[-1])
$ico = [System.IO.BinaryWriter]::new([System.IO.File]::Create((Join-Path $assets 'AppIcon.ico')))
$ico.Write([uint16]0); $ico.Write([uint16]1); $ico.Write([uint16]$sizes.Count)
$offset = 6 + 16 * $sizes.Count
for ($i = 0; $i -lt $sizes.Count; $i++) {
    $side = [byte]($sizes[$i] % 256)
    $ico.Write($side); $ico.Write($side); $ico.Write([uint16]0); $ico.Write([uint16]1); $ico.Write([uint16]32)
    $ico.Write([uint32]$pictures[$i].Length); $ico.Write([uint32]$offset)
    $offset += $pictures[$i].Length
}
foreach ($picture in $pictures) { $ico.Write([byte[]]$picture) }
$ico.Dispose()
Write-Step "Wrote AppIcon.png and AppIcon.ico in $assets"
