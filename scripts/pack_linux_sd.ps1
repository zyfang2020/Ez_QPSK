# Pack Colab-built AX7020 Linux artifacts + local FSBL + local PL bitstream into FAT32 SD boot package
[CmdletBinding()]
param(
    [string]$VitisRoot = "D:\Program_Files\Xilinx\Vitis\2020.2",
    [string]$LinuxArtifactsDir = "artifacts\linux_sd\raw",
    [string]$OutDir = "artifacts\linux_sd\sd_card",
    [string]$BitPath = "artifacts\unified_ctrl\Ez_QPSK_unified_ctrl.bit"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$RepoRoot = Split-Path -Parent $PSScriptRoot
$Bootgen  = Join-Path $VitisRoot "bin\bootgen.bat"
$FsblElf  = Join-Path $RepoRoot "Vitis_WS\fsbl_sd_qspi\sd_qspi_platform\export\sd_qspi_platform\sw\sd_qspi_platform\boot\fsbl.elf"

$RawDir   = if ([System.IO.Path]::IsPathRooted($LinuxArtifactsDir)) { $LinuxArtifactsDir } else { Join-Path $RepoRoot $LinuxArtifactsDir }
$SdDir    = if ([System.IO.Path]::IsPathRooted($OutDir)) { $OutDir } else { Join-Path $RepoRoot $OutDir }
$ResBit   = if ([System.IO.Path]::IsPathRooted($BitPath)) { $BitPath } else { Join-Path $RepoRoot $BitPath }

$UbootElf = Join-Path $RawDir "u-boot.elf"
$UImage   = Join-Path $RawDir "uImage"
$DtbFile  = Join-Path $RawDir "devicetree.dtb"
$Ramdisk  = Join-Path $RawDir "uramdisk.image.gz"
$BootScr  = Join-Path $RawDir "boot.scr"

foreach ($req in @($Bootgen, $FsblElf, $ResBit, $UbootElf, $UImage, $DtbFile, $Ramdisk, $BootScr)) {
    if (!(Test-Path -LiteralPath $req -PathType Leaf)) {
        throw "Required file missing: $req"
    }
}

New-Item -ItemType Directory -Force -Path $SdDir | Out-Null

$BifFile = Join-Path $RawDir "boot_linux.bif"
$BootBin = Join-Path $SdDir "BOOT.BIN"

$bifText = @"
the_ROM_image:
{
    [bootloader] "$($FsblElf.Replace('\', '/'))"
    "$($ResBit.Replace('\', '/'))"
    "$($UbootElf.Replace('\', '/'))"
}
"@
Set-Content -Path $BifFile -Value $bifText -Encoding Ascii

Write-Host "INFO: Generating Linux BOOT.BIN -> $BootBin ..."
& $Bootgen -arch zynq -image $BifFile -o $BootBin -w on
if ($LASTEXITCODE -ne 0) { throw "bootgen failed with exit code $LASTEXITCODE" }

Copy-Item -Force $UImage  (Join-Path $SdDir "uImage")
Copy-Item -Force $DtbFile (Join-Path $SdDir "devicetree.dtb")
Copy-Item -Force $Ramdisk (Join-Path $SdDir "uramdisk.image.gz")
Copy-Item -Force $BootScr (Join-Path $SdDir "boot.scr")
$WebPy = Join-Path $RepoRoot "sw\linux_ctrl\siggen_web.py"
if (Test-Path -LiteralPath $WebPy -PathType Leaf) {
    Copy-Item -Force $WebPy (Join-Path $SdDir "siggen_web.py")
}

Write-Host "`n=== Ready-to-copy FAT32 SD Card Package ($SdDir) ==="
$total = 0
Get-ChildItem -LiteralPath $SdDir | Sort-Object Name | ForEach-Object {
    $total += $_.Length
    "{0,-22} {1,8:N2} MB  ({2,10:N0} B)" -f $_.Name, ($_.Length / 1MB), $_.Length
} | Write-Host
Write-Host ("Total SD boot footprint: {0:N2} MB" -f ($total / 1MB))
