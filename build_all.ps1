<#
.SYNOPSIS
    One-click build, test, and archive script for moshu-writer-assistant (Web + Desktop + Android).

.EXAMPLE
    .\build_all.ps1                  # Build all targets (Web -> Desktop -> Android)
    .\build_all.ps1 -Web             # Build Web frontend only
    .\build_all.ps1 -Desktop         # Build Web frontend + Windows Desktop (.exe)
    .\build_all.ps1 -Android         # Build Android Release APK only
    .\build_all.ps1 -Test            # Run offline backend unit tests before building
    .\build_all.ps1 -Archive         # Copy built artifacts into releases/<timestamp>/
    .\build_all.ps1 -PruneLegacy     # Remove legacy desktop_dist_v* folders before building
    .\build_all.ps1 -Clean           # Clean previous build caches before building
#>

[CmdletBinding()]
param(
    [switch]$Web,
    [switch]$Desktop,
    [switch]$Android,
    [switch]$Test,
    [switch]$Archive,
    [switch]$PruneLegacy,
    [switch]$Clean
)

$ErrorActionPreference = "Stop"

$RootDir     = Split-Path -Parent $MyInvocation.MyCommand.Path
$FrontendDir = Join-Path $RootDir "frontend"
$BackendDir  = Join-Path $RootDir "backend"
$MobileDir   = Join-Path $RootDir "mobile_app"

# Pure-ASCII Unicode string builders so Windows PowerShell 5.1 (CP936) never misparses UTF-8 without BOM
$AppNameZh       = -join ([char[]]@(0x58A8, 0x67A2, 0x4F5C, 0x5BB6, 0x52A9, 0x624B))                         # MoShu ZuoJia ZhuShou
$InstallerWordZh = -join ([char[]]@(0x5B89, 0x88C5, 0x7A0B, 0x5E8F))                                         # AnZhuang ChengXu
$DescSuffixZh    = -join ([char[]]@(0x957F, 0x7BC7, 0x7F51, 0x6587, 0x521B, 0x4F5C, 0x53F0))                 # ChangPian WangWen ChuangZuoTai

# Default to building all targets if no specific build target switch is provided
$NoTargetSwitch = (-not $Web) -and (-not $Desktop) -and (-not $Android)
$BuildAll  = $NoTargetSwitch -and (-not $Test -or $Archive)
if ($NoTargetSwitch -and (-not $Test) -and (-not $PruneLegacy)) {
    $BuildAll = $true
}
$DoWeb     = $BuildAll -or $Web -or $Desktop   # Desktop embeds frontend/dist
$DoDesktop = $BuildAll -or $Desktop
$DoAndroid = $BuildAll -or $Android

$Results = [System.Collections.Generic.List[object]]::new()

function Write-Step([string]$Title) {
    Write-Host ""
    Write-Host "============================================================" -ForegroundColor DarkGray
    Write-Host "  $Title" -ForegroundColor Cyan
    Write-Host "============================================================" -ForegroundColor DarkGray
}

function Invoke-Native([string]$FilePath, [string[]]$Arguments, [string]$WorkingDirectory) {
    Push-Location $WorkingDirectory
    try {
        Write-Host "> $FilePath $($Arguments -join ' ')" -ForegroundColor DarkGray
        & $FilePath @Arguments
        if ($LASTEXITCODE -ne 0) {
            throw "Command failed with exit code ${LASTEXITCODE}: $FilePath $($Arguments -join ' ')"
        }
    } finally {
        Pop-Location
    }
}

function New-InkSealBitmap([int]$Size, [bool]$RoundedCorners) {
    $bmp = New-Object System.Drawing.Bitmap($Size, $Size, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAliasGridFit
    $g.Clear([System.Drawing.Color]::Transparent)

    $inkBg = [System.Drawing.Color]::FromArgb(255, 20, 20, 19)       # #141413 editorial ink background
    $hairline = [System.Drawing.Color]::FromArgb(255, 46, 46, 44)   # #2E2E2C hairline border
    $paperFg = [System.Drawing.Color]::FromArgb(255, 249, 249, 248) # #F9F9F8 warm paper foreground

    $bgBrush = New-Object System.Drawing.SolidBrush($inkBg)
    if ($RoundedCorners) {
        $pad = [Math]::Max(1, [int][Math]::Round($Size * 0.03))
        $w = $Size - ($pad * 2)
        $r = [Math]::Max(4, [int][Math]::Round($w * 0.22))
        $d = $r * 2
        $path = New-Object System.Drawing.Drawing2D.GraphicsPath
        $path.AddArc($pad, $pad, $d, $d, 180, 90)
        $path.AddArc($pad + $w - $d, $pad, $d, $d, 270, 90)
        $path.AddArc($pad + $w - $d, $pad + $w - $d, $d, $d, 0, 90)
        $path.AddArc($pad, $pad + $w - $d, $d, $d, 90, 90)
        $path.CloseFigure()
        $g.FillPath($bgBrush, $path)
        if ($Size -ge 24) {
            $pen = New-Object System.Drawing.Pen($hairline, [Math]::Max(1.0, [float]($Size / 64.0)))
            $g.DrawPath($pen, $path)
            $pen.Dispose()
        }
        $path.Dispose()
    } else {
        $g.FillRectangle($bgBrush, 0, 0, $Size, $Size)
    }

    $fontRatio = if ($RoundedCorners) { 0.56 } else { 0.52 }
    $fontSize = [float]($Size * $fontRatio)
    $font = New-Object System.Drawing.Font("Microsoft YaHei", $fontSize, [System.Drawing.FontStyle]::Bold, [System.Drawing.GraphicsUnit]::Pixel)
    $fgBrush = New-Object System.Drawing.SolidBrush($paperFg)
    $sf = New-Object System.Drawing.StringFormat
    $sf.Alignment = [System.Drawing.StringAlignment]::Center
    $sf.LineAlignment = [System.Drawing.StringAlignment]::Center
    $rect = New-Object System.Drawing.RectangleF(0, [float](-$Size * 0.02), [float]$Size, [float]$Size)
    $glyph = [string][char]0x58A8
    $g.DrawString($glyph, $font, $fgBrush, $rect, $sf)

    $sf.Dispose()
    $fgBrush.Dispose()
    $font.Dispose()
    $bgBrush.Dispose()
    $g.Dispose()
    return $bmp
}

function Convert-BitmapToIcoDibBytes([System.Drawing.Bitmap]$bmp) {
    $w = $bmp.Width
    $h = $bmp.Height
    $rect = New-Object System.Drawing.Rectangle(0, 0, $w, $h)
    $data = $bmp.LockBits($rect, [System.Drawing.Imaging.ImageLockMode]::ReadOnly, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    try {
        $stride = $data.Stride
        $raw = New-Object byte[] ($stride * $h)
        [System.Runtime.InteropServices.Marshal]::Copy($data.Scan0, $raw, 0, $raw.Length)
    } finally {
        $bmp.UnlockBits($data)
    }

    $maskRowBytes = [int]([Math]::Floor(($w + 31) / 32) * 4)
    $xorBytesLen = $w * $h * 4
    $andBytesLen = $maskRowBytes * $h

    $ms = New-Object System.IO.MemoryStream
    $bw = New-Object System.IO.BinaryWriter($ms)
    # BITMAPINFOHEADER (40 bytes) - height is 2*h for XOR + AND masks in ICO format
    $bw.Write([uint32]40)
    $bw.Write([int32]$w)
    $bw.Write([int32]($h * 2))
    $bw.Write([uint16]1)
    $bw.Write([uint16]32)
    $bw.Write([uint32]0)
    $bw.Write([uint32]($xorBytesLen + $andBytesLen))
    $bw.Write([int32]0)
    $bw.Write([int32]0)
    $bw.Write([uint32]0)
    $bw.Write([uint32]0)

    # Bottom-up BGRA pixel rows
    for ($y = $h - 1; $y -ge 0; $y--) {
        $rowOff = $y * $stride
        $bw.Write($raw, $rowOff, $w * 4)
    }

    # Bottom-up 1bpp AND mask (1 = transparent pixel where alpha == 0)
    $maskRow = New-Object byte[] $maskRowBytes
    for ($y = $h - 1; $y -ge 0; $y--) {
        [Array]::Clear($maskRow, 0, $maskRowBytes)
        $rowOff = $y * $stride
        for ($x = 0; $x -lt $w; $x++) {
            $alpha = $raw[$rowOff + ($x * 4) + 3]
            if ($alpha -lt 16) {
                $maskRow[$x -shr 3] = [byte]($maskRow[$x -shr 3] -bor (1 -shl (7 - ($x -band 7))))
            }
        }
        $bw.Write($maskRow)
    }
    $bw.Flush()
    $out = $ms.ToArray()
    $bw.Dispose()
    $ms.Dispose()
    return $out
}

function Sync-UnifiedWebInkIcons {
    try {
        Add-Type -AssemblyName System.Drawing -ErrorAction Stop
    } catch {
        Write-Host "System.Drawing unavailable; skipping native icon rasterization." -ForegroundColor Yellow
        return
    }

    # 1. Windows Desktop multi-resolution .ico (16..128 as standard 32bpp DIB BMP frames so Desktop shortcuts NEVER fall back; 256 as PNG)
    $icoPath = Join-Path $BackendDir "app_icon.ico"
    $icoSizes = @(16, 24, 32, 48, 64, 128, 256)
    $frameBlobs = [System.Collections.Generic.List[byte[]]]::new()
    foreach ($sz in $icoSizes) {
        $bmp = New-InkSealBitmap -Size $sz -RoundedCorners $true
        if ($sz -ge 256) {
            $ms = New-Object System.IO.MemoryStream
            $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
            $frameBlobs.Add($ms.ToArray())
            $ms.Dispose()
        } else {
            $frameBlobs.Add((Convert-BitmapToIcoDibBytes -bmp $bmp))
        }
        $bmp.Dispose()
    }
    $fs = [System.IO.File]::Open($icoPath, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write)
    $bw = New-Object System.IO.BinaryWriter($fs)
    $bw.Write([uint16]0)
    $bw.Write([uint16]1)
    $bw.Write([uint16]$icoSizes.Count)
    $offset = 6 + (16 * $icoSizes.Count)
    for ($i = 0; $i -lt $icoSizes.Count; $i++) {
        $sz = $icoSizes[$i]
        $blob = $frameBlobs[$i]
        $dimByte = if ($sz -ge 256) { [byte]0 } else { [byte]$sz }
        $bw.Write($dimByte)
        $bw.Write($dimByte)
        $bw.Write([byte]0)
        $bw.Write([byte]0)
        $bw.Write([uint16]1)
        $bw.Write([uint16]32)
        $bw.Write([uint32]$blob.Length)
        $bw.Write([uint32]$offset)
        $offset += $blob.Length
    }
    foreach ($blob in $frameBlobs) {
        $bw.Write($blob)
    }
    $bw.Flush()
    $bw.Dispose()
    $fs.Dispose()

    # 2. Windows Flutter runner .ico
    $winRunnerIco = Join-Path $MobileDir "windows\runner\resources\app_icon.ico"
    if (Test-Path (Split-Path -Parent $winRunnerIco)) {
        Copy-Item -Force $icoPath $winRunnerIco
    }

    # 3. Android mipmap launcher icons (full-bleed square so Android system mask shapes cleanly)
    $resRoot = Join-Path $MobileDir "android\app\src\main\res"
    if (Test-Path $resRoot) {
        $mipmaps = @{
            "mipmap-mdpi"    = 48
            "mipmap-hdpi"    = 72
            "mipmap-xhdpi"   = 96
            "mipmap-xxhdpi"  = 144
            "mipmap-xxxhdpi" = 192
        }
        foreach ($kv in $mipmaps.GetEnumerator()) {
            $dir = Join-Path $resRoot $kv.Key
            if (Test-Path $dir) {
                $targetPng = Join-Path $dir "ic_launcher.png"
                $bmp = New-InkSealBitmap -Size $kv.Value -RoundedCorners $false
                $bmp.Save($targetPng, [System.Drawing.Imaging.ImageFormat]::Png)
                $bmp.Dispose()
            }
        }
    }

    # 4. Flutter Web favicon & PWA icons
    $webDir = Join-Path $MobileDir "web"
    if (Test-Path $webDir) {
        $favPng = Join-Path $webDir "favicon.png"
        $bmpFav = New-InkSealBitmap -Size 32 -RoundedCorners $true
        $bmpFav.Save($favPng, [System.Drawing.Imaging.ImageFormat]::Png)
        $bmpFav.Dispose()

        $webIconsDir = Join-Path $webDir "icons"
        if (Test-Path $webIconsDir) {
            $webIcons = @(
                @{ File = "Icon-192.png"; Size = 192; Rounded = $true },
                @{ File = "Icon-512.png"; Size = 512; Rounded = $true },
                @{ File = "Icon-maskable-192.png"; Size = 192; Rounded = $false },
                @{ File = "Icon-maskable-512.png"; Size = 512; Rounded = $false }
            )
            foreach ($spec in $webIcons) {
                $bmp = New-InkSealBitmap -Size $spec.Size -RoundedCorners $spec.Rounded
                $bmp.Save((Join-Path $webIconsDir $spec.File), [System.Drawing.Imaging.ImageFormat]::Png)
                $bmp.Dispose()
            }
        }
    }

    # 5. macOS AppIcon.appiconset
    $macIconDir = Join-Path $MobileDir "macos\Runner\Assets.xcassets\AppIcon.appiconset"
    if (Test-Path $macIconDir) {
        foreach ($sz in @(16, 32, 64, 128, 256, 512, 1024)) {
            $bmp = New-InkSealBitmap -Size $sz -RoundedCorners $true
            $bmp.Save((Join-Path $macIconDir "app_icon_$sz.png"), [System.Drawing.Imaging.ImageFormat]::Png)
            $bmp.Dispose()
        }
    }

    # 6. iOS AppIcon.appiconset (opaque full-bleed square per Apple HIG)
    $iosIconDir = Join-Path $MobileDir "ios\Runner\Assets.xcassets\AppIcon.appiconset"
    if (Test-Path $iosIconDir) {
        $iosIcons = @{
            "Icon-App-20x20@1x.png"      = 20
            "Icon-App-20x20@2x.png"      = 40
            "Icon-App-20x20@3x.png"      = 60
            "Icon-App-29x29@1x.png"      = 29
            "Icon-App-29x29@2x.png"      = 58
            "Icon-App-29x29@3x.png"      = 87
            "Icon-App-40x40@1x.png"      = 40
            "Icon-App-40x40@2x.png"      = 80
            "Icon-App-40x40@3x.png"      = 120
            "Icon-App-60x60@2x.png"      = 120
            "Icon-App-60x60@3x.png"      = 180
            "Icon-App-76x76@1x.png"      = 76
            "Icon-App-76x76@2x.png"      = 152
            "Icon-App-83.5x83.5@2x.png"  = 167
            "Icon-App-1024x1024@1x.png"  = 1024
        }
        foreach ($kv in $iosIcons.GetEnumerator()) {
            $bmp = New-InkSealBitmap -Size $kv.Value -RoundedCorners $false
            $bmp.Save((Join-Path $iosIconDir $kv.Key), [System.Drawing.Imaging.ImageFormat]::Png)
            $bmp.Dispose()
        }
    }
    Write-Host "Synced unified Web editorial ink icon -> Desktop, Android, Web, macOS & iOS." -ForegroundColor DarkGray
}

function Invoke-ShellIconRefresh {
    try {
        if (-not ("MoshuShellNotify" -as [type])) {
            Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class MoshuShellNotify {
    [DllImport("shell32.dll")]
    public static extern void SHChangeNotify(int wEventId, uint uFlags, IntPtr dwItem1, IntPtr dwItem2);
}
"@
        }
        [MoshuShellNotify]::SHChangeNotify(0x08000000, 0x0000, [IntPtr]::Zero, [IntPtr]::Zero)
    } catch {}
    if (Get-Command ie4uinit.exe -ErrorAction SilentlyContinue) {
        Start-Process -FilePath "ie4uinit.exe" -ArgumentList "-show" -WindowStyle Hidden -ErrorAction SilentlyContinue
    }
}

function Build-DesktopInstaller([string]$DesktopDistDir, [string]$IconPath, [string]$OutInstallerExe) {
    $csPath = Join-Path $RootDir "installer\MoshuInstaller.cs"
    if (-not (Test-Path $csPath)) {
        Write-Host "Installer source not found at $csPath; skipping installer build." -ForegroundColor Yellow
        return $null
    }
    $cscCandidates = @(
        "C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe",
        "C:\Windows\Microsoft.NET\Framework\v4.0.30319\csc.exe"
    )
    $cscBin = $cscCandidates | Where-Object { Test-Path $_ } | Select-Object -First 1
    if (-not $cscBin) {
        Write-Host ".NET Framework csc.exe not found; skipping standalone GUI installer build." -ForegroundColor Yellow
        return $null
    }

    $tmpPayloadZip = Join-Path ([System.IO.Path]::GetTempPath()) ("moshu_payload_" + [Guid]::NewGuid().ToString("N").Substring(0, 8) + ".zip")
    try {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        if (Test-Path $tmpPayloadZip) { Remove-Item -Force $tmpPayloadZip }
        [System.IO.Compression.ZipFile]::CreateFromDirectory($DesktopDistDir, $tmpPayloadZip, [System.IO.Compression.CompressionLevel]::Optimal, $false)

        $outDir = Split-Path -Parent $OutInstallerExe
        if (-not (Test-Path $outDir)) { New-Item -ItemType Directory -Path $outDir -Force | Out-Null }
        if (Test-Path $OutInstallerExe) { Remove-Item -Force $OutInstallerExe }

        $cscArgs = @(
            "/nologo",
            "/target:winexe",
            "/optimize+",
            "/codepage:65001",
            "/utf8output",
            "/out:$OutInstallerExe",
            "/win32icon:$IconPath",
            "/resource:$tmpPayloadZip,payload.zip",
            "/r:System.dll",
            "/r:System.Core.dll",
            "/r:System.Drawing.dll",
            "/r:System.Windows.Forms.dll",
            "/r:System.IO.Compression.dll",
            "/r:System.IO.Compression.FileSystem.dll",
            $csPath
        )
        Invoke-Native $cscBin $cscArgs $RootDir
        if (Test-Path $OutInstallerExe) {
            return $OutInstallerExe
        }
        return $null
    } finally {
        if (Test-Path $tmpPayloadZip) { Remove-Item -Force $tmpPayloadZip -ErrorAction SilentlyContinue }
    }
}

$TotalWatch = [System.Diagnostics.Stopwatch]::StartNew()

# ----------------------------------------------------------------------
# Optional: Prune Legacy desktop_dist_* Directories
# ----------------------------------------------------------------------
if ($PruneLegacy) {
    Write-Step "[Maintenance] Pruning legacy desktop_dist_v* directories"
    $legacyDirs = Get-ChildItem -Path $RootDir -Directory -Filter "desktop_dist_v*"
    foreach ($d in $legacyDirs) {
        Write-Host "Removing $($d.FullName) ..." -ForegroundColor Yellow
        Remove-Item -Recurse -Force $d.FullName
    }
    $Results.Add([PSCustomObject]@{
        Target   = "PruneLegacy"
        Status   = "OK ($($legacyDirs.Count) removed)"
        Duration = "0.0s"
        Output   = $RootDir
    })
}

# ----------------------------------------------------------------------
# Optional: Unified Multi-Platform Quality Gate (Backend + Eval + Frontend + Mobile)
# ----------------------------------------------------------------------
if ($Test) {
    $PyBin = Join-Path $BackendDir ".venv\Scripts\python.exe"
    if (-not (Test-Path $PyBin)) {
        throw "Python venv not found at: $PyBin"
    }
    $verifySeamsScript = Join-Path $RootDir "scripts\verify_seams.py"
    if (Test-Path $verifySeamsScript) {
        Write-Step "[Test 1/5] Running Seam Verification Gate (verify_seams.py --mode full)"
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        Invoke-Native $PyBin @($verifySeamsScript, "--mode", "full") $RootDir
        $sw.Stop()
        $Results.Add([PSCustomObject]@{
            Target   = "VerifySeams"
            Status   = "PASS"
            Duration = "{0:N1}s" -f $sw.Elapsed.TotalSeconds
            Output   = $verifySeamsScript
        })
    }

    Write-Step "[Test 2/5] Running offline backend unit tests"
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    Invoke-Native $PyBin @("-m", "unittest", "discover", "-s", "tests", "-v") $BackendDir
    $sw.Stop()
    $Results.Add([PSCustomObject]@{
        Target   = "BackendTests"
        Status   = "PASS"
        Duration = "{0:N1}s" -f $sw.Elapsed.TotalSeconds
        Output   = (Join-Path $BackendDir "tests")
    })

    $evalScript = Join-Path $BackendDir "tests\eval_benchmark.py"
    if (Test-Path $evalScript) {
        Write-Step "[Test 3/5] Running Evolution Quality Benchmark (eval_benchmark.py)"
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        Invoke-Native $PyBin @("tests\eval_benchmark.py") $BackendDir
        $sw.Stop()
        $Results.Add([PSCustomObject]@{
            Target   = "EvalBenchmark"
            Status   = "PASS"
            Duration = "{0:N1}s" -f $sw.Elapsed.TotalSeconds
            Output   = $evalScript
        })
    }

    if (Get-Command npm -ErrorAction SilentlyContinue) {
        Write-Step "[Test 4/5] Running Frontend TypeScript Check (npx tsc -b --noEmit)"
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        Invoke-Native "npx" @("tsc", "-b", "--noEmit") $FrontendDir
        $sw.Stop()
        $Results.Add([PSCustomObject]@{
            Target   = "FrontendTsc"
            Status   = "PASS"
            Duration = "{0:N1}s" -f $sw.Elapsed.TotalSeconds
            Output   = $FrontendDir
        })
    }

    if (Get-Command flutter -ErrorAction SilentlyContinue) {
        # Ensure embedded Desktop Web frontend bundle is synced into mobile_app/assets/web_dist for large-screen parity
        $distSrc = Join-Path $FrontendDir "dist"
        $mobileWebDst = Join-Path $MobileDir "assets\web_dist"
        if (-not (Test-Path (Join-Path $distSrc "index.html"))) {
            if (Get-Command npm -ErrorAction SilentlyContinue) {
                Write-Host "frontend/dist missing, building Web bundle before Flutter tests..." -ForegroundColor Yellow
                Invoke-Native "npm" @("run", "build") $FrontendDir
            }
        }
        if (Test-Path (Join-Path $distSrc "index.html")) {
            if (Test-Path $mobileWebDst) { Remove-Item -Recurse -Force $mobileWebDst }
            New-Item -ItemType Directory -Path $mobileWebDst -Force | Out-Null
            Copy-Item -Recurse -Force (Join-Path $distSrc "*") $mobileWebDst
        }
        $sharedRulesSrc = Join-Path $RootDir "shared\engine_rules.json"
        if (Test-Path $sharedRulesSrc) {
            $mobileRulesDst = Join-Path $MobileDir "assets\engine_rules.json"
            New-Item -ItemType Directory -Path (Split-Path -Parent $mobileRulesDst) -Force | Out-Null
            Copy-Item -Force $sharedRulesSrc $mobileRulesDst
        }
        Write-Step "[Test 5/5] Running Flutter Analyze & Unit Tests (mobile_app)"
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $analyzeArgs = if (Test-Path (Join-Path $MobileDir ".dart_tool\package_config.json")) { @("analyze", "--no-pub") } else { @("analyze") }
        Invoke-Native "flutter" $analyzeArgs $MobileDir
        Invoke-Native "flutter" @("test", "--no-pub") $MobileDir
        $sw.Stop()
        $Results.Add([PSCustomObject]@{
            Target   = "MobileTests"
            Status   = "PASS"
            Duration = "{0:N1}s" -f $sw.Elapsed.TotalSeconds
            Output   = $MobileDir
        })
    }
}

# Pre-packaging mandatory offline seam verification gate (when packaging without -Test)
if ((-not $Test) -and ($DoDesktop -or $DoAndroid)) {
    $PyBin = Join-Path $BackendDir ".venv\Scripts\python.exe"
    $verifySeamsScript = Join-Path $RootDir "scripts\verify_seams.py"
    if ((Test-Path $PyBin) -and (Test-Path $verifySeamsScript)) {
        Write-Step "[Pre-Package Gate] Running Seam Verification (verify_seams.py --mode fast)"
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        Invoke-Native $PyBin @($verifySeamsScript, "--mode", "fast") $RootDir
        $sw.Stop()
        $Results.Add([PSCustomObject]@{
            Target   = "PrePackageGate"
            Status   = "PASS"
            Duration = "{0:N1}s" -f $sw.Elapsed.TotalSeconds
            Output   = $verifySeamsScript
        })
    }
}

# ----------------------------------------------------------------------
# 1. Web Frontend (React + Vite)
# ----------------------------------------------------------------------
if ($DoWeb) {
    Write-Step "[1/3] Building Web Frontend (frontend)"
    $sw = [System.Diagnostics.Stopwatch]::StartNew()

    if (-not (Get-Command npm -ErrorAction SilentlyContinue)) {
        throw "npm not found. Please install Node.js and add it to PATH."
    }

    if ($Clean) {
        $distDir = Join-Path $FrontendDir "dist"
        if (Test-Path $distDir) {
            Remove-Item -Recurse -Force $distDir
        }
    }

    if (-not (Test-Path (Join-Path $FrontendDir "node_modules"))) {
        Write-Host "node_modules missing, running npm install..." -ForegroundColor Yellow
        Invoke-Native "npm" @("install") $FrontendDir
    }

    Invoke-Native "npm" @("run", "build") $FrontendDir
    $sw.Stop()

    $webOut = Join-Path $FrontendDir "dist"
    $Results.Add([PSCustomObject]@{
        Target   = "Web"
        Status   = "OK"
        Duration = "{0:N1}s" -f $sw.Elapsed.TotalSeconds
        Output   = $webOut
    })
}

# ----------------------------------------------------------------------
# 2. Windows Desktop App (PyWebView + PyInstaller)
# ----------------------------------------------------------------------
$DesktopExePath = $null
$DesktopInstallerPath = $null
if ($DoDesktop) {
    Write-Step "[2/3] Building Windows Desktop App (PyInstaller + GUI Installer)"
    $sw = [System.Diagnostics.Stopwatch]::StartNew()

    $VenvPython = Join-Path $BackendDir ".venv\Scripts\python.exe"
    if (-not (Test-Path $VenvPython)) {
        throw "Backend Python venv not found at: $VenvPython (run: python -m venv backend\.venv && backend\.venv\Scripts\python.exe -m pip install -r backend\requirements.txt)"
    }
    $PyInstaller = Join-Path $BackendDir ".venv\Scripts\pyinstaller.exe"
    & $VenvPython -c "import importlib.util, sys; sys.exit(0 if (importlib.util.find_spec('webview') and importlib.util.find_spec('PyInstaller') and importlib.util.find_spec('psycopg') and importlib.util.find_spec('fontTools')) else 1)"
    $hasDesktopDeps = ($LASTEXITCODE -eq 0)
    if ((-not (Test-Path $PyInstaller)) -or (-not $hasDesktopDeps)) {
        Write-Host "Desktop build dependencies missing in backend\.venv, installing from requirements.txt..." -ForegroundColor Yellow
        Invoke-Native $VenvPython @("-m", "pip", "install", "-r", "requirements.txt") $BackendDir
    }
    if (-not (Test-Path $PyInstaller)) {
        throw "PyInstaller not found at: $PyInstaller"
    }

    $indexHtml = Join-Path $FrontendDir "dist\index.html"
    if (-not (Test-Path $indexHtml)) {
        throw "Missing frontend/dist/index.html. Build Web frontend first."
    }

    $exeBaseName = $AppNameZh
    $specPath = Join-Path $BackendDir "$exeBaseName.spec"
    $runningDesktop = Get-Process -Name $AppNameZh -ErrorAction SilentlyContinue
    if ($runningDesktop) {
        Write-Host "Stopping running desktop instance ($AppNameZh.exe) to release file locks..." -ForegroundColor Yellow
        $runningDesktop | Stop-Process -Force -ErrorAction SilentlyContinue
        Start-Sleep -Milliseconds 800
    }

    Sync-UnifiedWebInkIcons

    # Always write clean UTF-8 PyInstaller spec with app_icon.ico bundled in datas & PE resources
    $specContent = @"
# -*- mode: python ; coding: utf-8 -*-
from PyInstaller.utils.hooks import collect_all

datas = [('../frontend/dist', 'frontend_dist'), ('../init_pg.sql', '.'), ('../shared/engine_rules.json', 'shared'), ('app_icon.ico', '.')]
binaries = []
hiddenimports = []
tmp_ret = collect_all('jieba')
datas += tmp_ret[0]; binaries += tmp_ret[1]; hiddenimports += tmp_ret[2]
tmp_ret = collect_all('ebooklib')
datas += tmp_ret[0]; binaries += tmp_ret[1]; hiddenimports += tmp_ret[2]


a = Analysis(
    ['desktop_app.py'],
    pathex=[],
    binaries=binaries,
    datas=datas,
    hiddenimports=hiddenimports,
    hookspath=[],
    hooksconfig={},
    runtime_hooks=[],
    excludes=[],
    noarchive=False,
    optimize=0,
)
pyz = PYZ(a.pure)

exe = EXE(
    pyz,
    a.scripts,
    [],
    exclude_binaries=True,
    name='$exeBaseName',
    debug=False,
    bootloader_ignore_signals=False,
    strip=False,
    upx=True,
    console=False,
    disable_windowed_traceback=False,
    argv_emulation=False,
    target_arch=None,
    codesign_identity=None,
    icon='app_icon.ico',
    entitlements_file=None,
)
coll = COLLECT(
    exe,
    a.binaries,
    a.datas,
    strip=False,
    upx=True,
    upx_exclude=[],
    name='$exeBaseName',
)
"@
    [System.IO.File]::WriteAllText($specPath, $specContent, [System.Text.UTF8Encoding]::new($false))

    # Remove cached EXE stub so PyInstaller always embeds the latest app_icon.ico into PE resources
    $buildWorkDir = Join-Path $BackendDir "build\$exeBaseName"
    if (Test-Path $buildWorkDir) {
        Get-ChildItem -Path $buildWorkDir -Filter "*.exe" -File -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
        Get-ChildItem -Path $buildWorkDir -Filter "EXE-*.toc" -File -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
    }

    $pyArgs = @("--noconfirm")
    if ($Clean) {
        $pyArgs += "--clean"
    }
    $pyArgs += "$exeBaseName.spec"

    $distAppDir = Join-Path $BackendDir "dist\$exeBaseName"
    $distDataDir = Join-Path $distAppDir "data"
    $dataBackupDir = $null
    if (Test-Path $distDataDir) {
        $stamp = (Get-Date -Format "yyyyMMdd_HHmmss")
        $dataBackupDir = Join-Path $env:TEMP ("moshu_dist_data_backup_" + $stamp)
        Write-Host "Backing up existing desktop data/ -> $dataBackupDir" -ForegroundColor Yellow
        Move-Item -Path $distDataDir -Destination $dataBackupDir -Force
    }
    try {
        Invoke-Native $PyInstaller $pyArgs $BackendDir
    } finally {
        if ($dataBackupDir -and (Test-Path $dataBackupDir)) {
            if (-not (Test-Path $distAppDir)) {
                New-Item -ItemType Directory -Path $distAppDir -Force | Out-Null
            }
            if (Test-Path $distDataDir) {
                Get-ChildItem -Path $dataBackupDir -Force | Move-Item -Destination $distDataDir -Force
                Remove-Item -Path $dataBackupDir -Recurse -Force -ErrorAction SilentlyContinue
            } else {
                Move-Item -Path $dataBackupDir -Destination $distDataDir -Force
            }
            Write-Host "Restored desktop data/ -> $distDataDir" -ForegroundColor Green
        }
    }
    $exeFullPath = Join-Path $distAppDir "$exeBaseName.exe"
    $desktopStatus = "Check dist folder"
    $desktopOutput = $distAppDir
    if (Test-Path $exeFullPath) {
        $desktopStatus = "OK"
        $desktopOutput = $exeFullPath
        $DesktopExePath = $distAppDir
        $icoSrc = Join-Path $BackendDir "app_icon.ico"
        $icoDst = Join-Path $distAppDir "app_icon.ico"
        if (Test-Path $icoSrc) {
            Copy-Item -Force $icoSrc $icoDst -ErrorAction SilentlyContinue
        }

        # Update/create clean Desktop shortcut with explicit DIB+PNG app_icon.ico so icon displays immediately
        try {
            $deskDir = [Environment]::GetFolderPath("Desktop")
            $wsh = New-Object -ComObject WScript.Shell
            $newLnk = Join-Path $deskDir "$exeBaseName.lnk"
            $sc = $wsh.CreateShortcut($newLnk)
            $sc.TargetPath = $exeFullPath
            $sc.WorkingDirectory = $distAppDir
            $sc.Description = "$AppNameZh - $DescSuffixZh"
            $sc.IconLocation = "$icoDst,0"
            $sc.Save()
        } catch {}

        # Build single-file redistributable GUI installer
        $installerOut = Join-Path $BackendDir "dist\${exeBaseName}_${InstallerWordZh}.exe"
        $builtInstaller = Build-DesktopInstaller -DesktopDistDir $distAppDir -IconPath $icoSrc -OutInstallerExe $installerOut
        if ($builtInstaller) {
            $DesktopInstallerPath = $builtInstaller
            $instMB = [Math]::Round((Get-Item $builtInstaller).Length / 1MB, 1)
            $Results.Add([PSCustomObject]@{
                Target   = "DesktopInstaller"
                Status   = "OK ($instMB MB)"
                Duration = "included"
                Output   = $builtInstaller
            })
        }

        Invoke-ShellIconRefresh
    }
    $sw.Stop()

    $Results.Add([PSCustomObject]@{
        Target   = "Desktop"
        Status   = $desktopStatus
        Duration = "{0:N1}s" -f $sw.Elapsed.TotalSeconds
        Output   = $desktopOutput
    })
}

# ----------------------------------------------------------------------
# 3. Android App (Flutter Release APK)
# ----------------------------------------------------------------------
$ApkFilePath = $null
if ($DoAndroid) {
    Write-Step "[3/3] Building Android App (mobile_app / Flutter APK)"
    $sw = [System.Diagnostics.Stopwatch]::StartNew()

    if (-not (Get-Command flutter -ErrorAction SilentlyContinue)) {
        throw "flutter command not found. Please install Flutter SDK and add it to PATH."
    }

    Sync-UnifiedWebInkIcons

    # Sync latest Web frontend dist into mobile_app/assets/web_dist so Android tablet (>=840dp) runs the exact Desktop UI offline
    $distSrcForApk = Join-Path $FrontendDir "dist"
    $mobileWebDstForApk = Join-Path $MobileDir "assets\web_dist"
    if (-not (Test-Path (Join-Path $distSrcForApk "index.html"))) {
        if (Get-Command npm -ErrorAction SilentlyContinue) {
            Write-Host "frontend/dist missing, building Web bundle for Android large-screen parity..." -ForegroundColor Yellow
            Invoke-Native "npm" @("run", "build") $FrontendDir
        }
    }
    if (Test-Path (Join-Path $distSrcForApk "index.html")) {
        if (Test-Path $mobileWebDstForApk) { Remove-Item -Recurse -Force $mobileWebDstForApk }
        New-Item -ItemType Directory -Path $mobileWebDstForApk -Force | Out-Null
        Copy-Item -Recurse -Force (Join-Path $distSrcForApk "*") $mobileWebDstForApk
        Write-Host "Synced frontend/dist -> mobile_app/assets/web_dist (1:1 Desktop parity on Android tablets)." -ForegroundColor DarkGray
    }
    $sharedRulesSrcApk = Join-Path $RootDir "shared\engine_rules.json"
    if (Test-Path $sharedRulesSrcApk) {
        $mobileRulesDstApk = Join-Path $MobileDir "assets\engine_rules.json"
        New-Item -ItemType Directory -Path (Split-Path -Parent $mobileRulesDstApk) -Force | Out-Null
        Copy-Item -Force $sharedRulesSrcApk $mobileRulesDstApk
    }

    if ($Clean) {
        Invoke-Native "flutter" @("clean") $MobileDir
    }
    $pkgCfg = Join-Path $MobileDir ".dart_tool\package_config.json"
    $devModeOn = $false
    try {
        $regVal = Get-ItemPropertyValue -Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\AppModelUnlock" -Name "AllowDevelopmentWithoutDevLicense" -ErrorAction Stop
        $devModeOn = ($regVal -eq 1)
    } catch {}
    if ((-not $Clean) -and (Test-Path $pkgCfg) -and (-not $devModeOn)) {
        Write-Host "Windows Developer Mode is OFF; reusing existing .dart_tool/package_config.json and building APK with --no-pub." -ForegroundColor Yellow
        Invoke-Native "flutter" @("build", "apk", "--release", "--no-pub") $MobileDir
    } else {
        if (-not $devModeOn) {
            Write-Host "HINT: Flutter pub get needs Windows Developer Mode for plugin symlinks (run: start ms-settings:developers)." -ForegroundColor Yellow
        }
        Invoke-Native "flutter" @("pub", "get") $MobileDir
        Invoke-Native "flutter" @("build", "apk", "--release", "--no-pub") $MobileDir
    }
    $sw.Stop()

    $apkPath = Join-Path $MobileDir "build\app\outputs\flutter-apk\app-release.apk"
    $apkStatus = "Check build folder"
    $apkInfo = $apkPath
    if (Test-Path $apkPath) {
        $apkStatus = "OK"
        $ApkFilePath = $apkPath
        $sizeMB = [Math]::Round((Get-Item $apkPath).Length / 1MB, 2)
        $apkInfo = "$apkPath ($sizeMB MB)"
    }

    $Results.Add([PSCustomObject]@{
        Target   = "Android"
        Status   = $apkStatus
        Duration = "{0:N1}s" -f $sw.Elapsed.TotalSeconds
        Output   = $apkInfo
    })
}

# ----------------------------------------------------------------------
# Optional: Archive Outputs into releases/<timestamp>/
# ----------------------------------------------------------------------
if ($Archive) {
    Write-Step "[Archive] Copying build artifacts to releases/"
    $stamp = Get-Date -Format "yyyyMMdd_HHmm"
    $archiveDir = Join-Path $RootDir "releases\$stamp"
    New-Item -ItemType Directory -Path $archiveDir -Force | Out-Null

    if ($DoWeb -and (Test-Path (Join-Path $FrontendDir "dist"))) {
        Copy-Item -Recurse -Force (Join-Path $FrontendDir "dist") (Join-Path $archiveDir "web_dist")
    }
    if ($DesktopExePath -and (Test-Path $DesktopExePath)) {
        Copy-Item -Recurse -Force $DesktopExePath (Join-Path $archiveDir "desktop_app")
    }
    if ($DesktopInstallerPath -and (Test-Path $DesktopInstallerPath)) {
        Copy-Item -Force $DesktopInstallerPath (Join-Path $archiveDir "${AppNameZh}_${InstallerWordZh}.exe")
    }
    if ($ApkFilePath -and (Test-Path $ApkFilePath)) {
        Copy-Item -Force $ApkFilePath (Join-Path $archiveDir "${AppNameZh}_Android.apk")
    }
    $Results.Add([PSCustomObject]@{
        Target   = "Archive"
        Status   = "OK"
        Duration = "0.0s"
        Output   = $archiveDir
    })
}

$TotalWatch.Stop()

Write-Host ""
Write-Host "============================================================" -ForegroundColor Green
Write-Host ("  Build finished in {0:N1}s" -f $TotalWatch.Elapsed.TotalSeconds) -ForegroundColor Green
Write-Host "============================================================" -ForegroundColor Green
$Results | Format-Table -AutoSize
