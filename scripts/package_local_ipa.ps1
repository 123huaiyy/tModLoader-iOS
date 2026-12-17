<#
.SYNOPSIS
Combines CI build artifacts (tModLoader-iOS-Shell-unsigned.ipa + TMLMono-dotnet-base.zip),
official tModLoader release assets, and local vanilla Terraria 1.4.6.2 Content/ into a
sideload-ready iOS IPA (dist\tModLoader-1.4.4.9-iOS-unsigned.ipa).
#>
param(
    [string]$ShellIpa = "",
    [string]$DotnetBaseZip = "",
    [string]$TmlZip = "",
    [string]$TerrariaDir = "E:\移植5\Terraria\Terraria-1.4.6.2-portable\Terraria",
    [string]$OutIpa = "",
    [string]$DotnetExe = "",
    [string]$StageDir = ""
)

$ErrorActionPreference = "Stop"
$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path

if (-not $ShellIpa)      { $ShellIpa      = Join-Path $RepoRoot "out\ci\tModLoader-iOS-Shell-unsigned.ipa" }
if (-not $DotnetBaseZip) { $DotnetBaseZip = Join-Path $RepoRoot "out\ci\TMLMono-dotnet-base.zip" }
if (-not $OutIpa)        { $OutIpa        = Join-Path $RepoRoot "dist\tModLoader-1.4.4.9-iOS-unsigned.ipa" }

if (-not $DotnetExe) {
    $cmd = Get-Command dotnet -ErrorAction SilentlyContinue
    if ($cmd) {
        $DotnetExe = $cmd.Source
    } elseif (Test-Path "E:\移植2\边缘世界\RimWorld-iOS-1.7.5013\tools\dotnet\dotnet.exe") {
        $DotnetExe = "E:\移植2\边缘世界\RimWorld-iOS-1.7.5013\tools\dotnet\dotnet.exe"
    } else {
        throw "dotnet executable not found on PATH or fallback location."
    }
}

if (-not (Test-Path $ShellIpa))      { throw "Missing CI shell IPA: $ShellIpa" }
if (-not (Test-Path $DotnetBaseZip)) { throw "Missing CI dotnet base zip: $DotnetBaseZip" }
if (-not (Test-Path (Join-Path $TerrariaDir "Content")))    { throw "Missing Terraria Content dir: $TerrariaDir\Content" }
if (-not (Test-Path (Join-Path $TerrariaDir "Terraria.exe"))) { throw "Missing Terraria.exe: $TerrariaDir\Terraria.exe" }

if (-not $TmlZip) {
    $candidates = @(
        (Join-Path $RepoRoot "tModLoader.zip"),
        "C:\Users\Administrator\.gemini\antigravity\brain\fdbfbd17-56c2-4f4e-8e3c-82882a0da8d2\scratch\tml_probe\tModLoader.zip"
    )
    $TmlZip = $candidates | Where-Object { Test-Path $_ } | Select-Object -First 1
    if (-not $TmlZip) {
        $dl = Join-Path $RepoRoot "work\tModLoader.zip"
        New-Item -ItemType Directory -Force (Split-Path $dl) | Out-Null
        Write-Host "[1/6] Downloading official tModLoader v2026.10.3.1 release..."
        Invoke-WebRequest -Uri "https://github.com/tModLoader/tModLoader/releases/download/v2026.10.3.1/tModLoader.zip" -OutFile $dl
        $TmlZip = $dl
    }
}
if (-not (Test-Path $TmlZip)) { throw "tModLoader.zip not found: $TmlZip" }

$Stage = if ($StageDir) { $StageDir } else { Join-Path $RepoRoot "work\ipa_stage" }
if (Test-Path $Stage) { Remove-Item -Recurse -Force $Stage }
New-Item -ItemType Directory -Force $Stage | Out-Null

Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

Write-Host "[2/6] Extracting CI shell IPA & dotnet-base..."
$ShellDir = Join-Path $Stage "shell"
$BaseDir  = Join-Path $Stage "base"
$TmlDir   = Join-Path $Stage "tml"
$PatchedDir = Join-Path $Stage "patched"
[System.IO.Compression.ZipFile]::ExtractToDirectory($ShellIpa, $ShellDir)
[System.IO.Compression.ZipFile]::ExtractToDirectory($DotnetBaseZip, $BaseDir)

Write-Host "[3/6] Extracting tModLoader archive: $TmlZip"
[System.IO.Compression.ZipFile]::ExtractToDirectory($TmlZip, $TmlDir)

$AppDir = Join-Path $ShellDir "Payload\tModLoader.app"
$BundleDotnet = Join-Path $AppDir "dotnet"
New-Item -ItemType Directory -Force $BundleDotnet | Out-Null

# Sync base dotnet/ (CoreLib, BCL, MonoMod, Harmony, TMLMono.*)
Copy-Item -Path (Join-Path $BaseDir "dotnet\*") -Destination $BundleDotnet -Recurse -Force

Write-Host "[4/6] Running TMLMono.Patcher (Cecil IL adaptation for iOS Mono 9)..."
$PatcherDll = Join-Path $BaseDir "patcher\TMLMono.Patcher.dll"
$FixesDll   = Join-Path $BundleDotnet "TMLMono.GameFixes.dll"
& $DotnetExe $PatcherDll patch-all $TmlDir $FixesDll $PatchedDir
if ($LASTEXITCODE -ne 0) { throw "TMLMono.Patcher failed with exit code $LASTEXITCODE" }

# Copy tModLoader managed Libraries (excluding native Desktop/x64/osx/linux folders & localized satellite *.resources.dll)
$SkipNames = @(
    "tModLoader.dll", "FNA.dll", "ReLogic.dll", "Steamworks.NET.dll", "MonoMod.Core.dll",
    "Basic.Reference.Assemblies.Net80.dll"
)
Get-ChildItem -Recurse (Join-Path $TmlDir "Libraries") -Filter *.dll | Where-Object {
    $_.FullName -notmatch '\\Native\\' -and
    $_.FullName -notmatch '\\runtimes\\' -and
    $_.Name -notlike '*.resources.dll' -and
    ($SkipNames -notcontains $_.Name)
} | ForEach-Object {
    $dst = Join-Path $BundleDotnet $_.Name
    if (-not (Test-Path $dst) -or ($_.Name -like 'MonoMod.*') -or ($_.Name -like 'ReLogic*')) {
        Copy-Item $_.FullName $dst -Force
    }
}

# Preserve tModLoader runtimeconfig/deps if queried and overlay patched core DLLs
foreach ($extJson in @("tModLoader.deps.json", "tModLoader.runtimeconfig.json")) {
    $p = Join-Path $TmlDir $extJson
    if (Test-Path $p) { Copy-Item $p (Join-Path $BundleDotnet $extJson) -Force }
}
Copy-Item -Path (Join-Path $PatchedDir "*.dll") -Destination $BundleDotnet -Force

Write-Host "[5/6] Staging Content/, Vanilla/Content/, and App Icon..."
$TmlContentDst = Join-Path $AppDir "Content"
if (Test-Path $TmlContentDst) { Remove-Item -Recurse -Force $TmlContentDst }
Copy-Item -Path (Join-Path $TmlDir "Content") -Destination $TmlContentDst -Recurse -Force

$VanillaDir = Join-Path $AppDir "Vanilla"
New-Item -ItemType Directory -Force $VanillaDir | Out-Null
Copy-Item -Path (Join-Path $TerrariaDir "Content") -Destination (Join-Path $VanillaDir "Content") -Recurse -Force
Copy-Item -Path (Join-Path $TerrariaDir "Terraria.exe") -Destination (Join-Path $VanillaDir "Terraria.exe") -Force

$XnbCacheDir = Join-Path (Split-Path $Stage) "xnb_lz4_cache"
$FnaForLzx = Get-ChildItem -Path (Join-Path $TmlDir "Libraries") -Filter "FNA.dll" -Recurse | Select-Object -First 1 -ExpandProperty FullName
if (-not $FnaForLzx) { $FnaForLzx = Join-Path $BundleDotnet "FNA.dll" }
Write-Host "  Transcoding LZX .xnb assets -> native LZ4 (cache: $XnbCacheDir)..."
& $DotnetExe $PatcherDll transcode-xnb $FnaForLzx --cache $XnbCacheDir (Join-Path $VanillaDir "Content") $TmlContentDst
if ($LASTEXITCODE -ne 0) { throw "TMLMono.Patcher transcode-xnb failed with exit code $LASTEXITCODE" }

# Extract Terraria.exe icon -> AppIcon60x60@2x.png & @3x.png
try {
    Add-Type -AssemblyName System.Drawing
    $ico = [System.Drawing.Icon]::ExtractAssociatedIcon((Join-Path $TerrariaDir "Terraria.exe"))
    if ($ico) {
        $bmp = $ico.ToBitmap()
        foreach ($spec in @(@{ Name = "AppIcon60x60@2x.png"; Size = 120 }, @{ Name = "AppIcon60x60@3x.png"; Size = 180 })) {
            $dstBmp = New-Object System.Drawing.Bitmap($spec.Size, $spec.Size)
            $g = [System.Drawing.Graphics]::FromImage($dstBmp)
            $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::NearestNeighbor
            $g.DrawImage($bmp, 0, 0, $spec.Size, $spec.Size)
            $g.Dispose()
            $dstBmp.Save((Join-Path $AppDir $spec.Name), [System.Drawing.Imaging.ImageFormat]::Png)
            $dstBmp.Dispose()
        }
        $bmp.Dispose()
        $ico.Dispose()

        $plistPath = Join-Path $AppDir "Info.plist"
        $plist = Get-Content $plistPath -Raw -Encoding UTF8
        if ($plist -notmatch "CFBundleIconFiles") {
            $iconBlock = "`n    <key>CFBundleIconFiles</key>`n    <array>`n        <string>AppIcon60x60</string>`n    </array>"
            $plist = $plist -replace '(?s)(.*)</dict>', "`$1$iconBlock`n</dict>"
            [System.IO.File]::WriteAllText($plistPath, $plist, (New-Object System.Text.UTF8Encoding($false)))
        }
    }
} catch {
    Write-Warning "Icon extraction skipped: $($_.Exception.Message)"
}

$CodeSigDir = Join-Path $AppDir "_CodeSignature"
if (Test-Path $CodeSigDir) { Remove-Item -Recurse -Force $CodeSigDir }

Write-Host "[6/6] Packing final IPA with Unix 0100755 executable permissions..."
New-Item -ItemType Directory -Force (Split-Path $OutIpa) | Out-Null
if (Test-Path $OutIpa) { Remove-Item -Force $OutIpa }

$PackerCs = @"
using System;
using System.IO;
using System.IO.Compression;
using System.Text;

public static class UnixIpaPacker {
    public static int Pack(string rootDir, string outIpaPath) {
        int count = 0;
        using (FileStream fs = new FileStream(outIpaPath, FileMode.Create, FileAccess.ReadWrite)) {
            using (ZipArchive zip = new ZipArchive(fs, ZipArchiveMode.Create, true)) {
                string fullRoot = Path.GetFullPath(rootDir).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
                foreach (string file in Directory.EnumerateFiles(fullRoot, "*", SearchOption.AllDirectories)) {
                    string rel = file.Substring(fullRoot.Length + 1).Replace('\\', '/');
                    CompressionLevel lvl = rel.EndsWith(".xnb", StringComparison.OrdinalIgnoreCase)
                        ? CompressionLevel.Fastest
                        : CompressionLevel.Optimal;
                    zip.CreateEntryFromFile(file, rel, lvl);
                    count++;
                }
            }
            PatchCentralDirectoryUnixPerms(fs);
        }
        return count;
    }

    private static void PatchCentralDirectoryUnixPerms(FileStream fs) {
        long len = fs.Length;
        int tail = (int)Math.Min(66000L, len);
        byte[] buf = new byte[tail];
        fs.Seek(len - tail, SeekOrigin.Begin);
        int n = fs.Read(buf, 0, tail);

        int eocdOff = -1;
        for (int i = n - 22; i >= 0; i--) {
            if (buf[i] == 0x50 && buf[i + 1] == 0x4B && buf[i + 2] == 0x05 && buf[i + 3] == 0x06) {
                eocdOff = i;
                break;
            }
        }
        if (eocdOff < 0) throw new InvalidDataException("EOCD signature not found");
        uint cdOffset = BitConverter.ToUInt32(buf, eocdOff + 16);
        ushort entries = BitConverter.ToUInt16(buf, eocdOff + 10);

        fs.Seek(cdOffset, SeekOrigin.Begin);
        using (BinaryReader br = new BinaryReader(fs, Encoding.UTF8, true))
        using (BinaryWriter bw = new BinaryWriter(fs, Encoding.UTF8, true)) {
            for (int idx = 0; idx < entries; idx++) {
                long hdrPos = fs.Position;
                uint sig = br.ReadUInt32();
                if (sig != 0x02014B50) throw new InvalidDataException("Bad CDFH signature at " + hdrPos);
                fs.Seek(hdrPos + 28, SeekOrigin.Begin);
                ushort nameLen = br.ReadUInt16();
                ushort extraLen = br.ReadUInt16();
                ushort commentLen = br.ReadUInt16();
                fs.Seek(hdrPos + 46, SeekOrigin.Begin);
                byte[] nameBytes = br.ReadBytes(nameLen);
                string name = Encoding.UTF8.GetString(nameBytes);

                bool isExec = string.Equals(name, "Payload/tModLoader.app/tModLoader", StringComparison.Ordinal);
                uint unixMode = isExec ? 0x81ED0000u : 0x81A40000u; // 0100755 vs 0100644

                fs.Seek(hdrPos + 4, SeekOrigin.Begin);
                bw.Write((ushort)0x0314);
                fs.Seek(hdrPos + 38, SeekOrigin.Begin);
                bw.Write(unixMode);

                fs.Seek(hdrPos + 46 + nameLen + extraLen + commentLen, SeekOrigin.Begin);
            }
        }
    }
}
"@
Add-Type -TypeDefinition $PackerCs -ReferencedAssemblies @("System.IO.Compression", "System.IO.Compression.FileSystem")
$fileCount = [UnixIpaPacker]::Pack($ShellDir, $OutIpa)

$ipaInfo = Get-Item $OutIpa
$sha = (Get-FileHash $OutIpa -Algorithm SHA256).Hash
Write-Host ""
Write-Host "=== SUCCESS ==="
Write-Host "IPA Path : $OutIpa"
Write-Host "Files    : $fileCount"
Write-Host "Size     : $([Math]::Round($ipaInfo.Length / 1MB, 2)) MB"
Write-Host "SHA-256  : $sha"
