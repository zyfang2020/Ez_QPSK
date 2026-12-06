# Build sw/siggen_ctrl/main.c -> siggen_ctrl.elf and (if bitstream exists) unified BOOT.BIN
[CmdletBinding()]
param(
    [string]$VitisRoot = "D:\Program_Files\Xilinx\Vitis\2020.2",
    [string]$BitPath = "artifacts\unified_ctrl\Ez_QPSK_unified_ctrl.bit",
    [switch]$SkipBootBin
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$RepoRoot = Split-Path -Parent $PSScriptRoot
$GccBin   = Join-Path $VitisRoot "gnu\aarch32\nt\gcc-arm-none-eabi\bin\arm-none-eabi-gcc.exe"
$Bootgen  = Join-Path $VitisRoot "bin\bootgen.bat"

$BspRoot  = Join-Path $RepoRoot "Vitis_WS\fsbl_sd_qspi\sd_qspi_platform\export\sd_qspi_platform\sw\sd_qspi_platform\standalone_domain"
$BspInc   = Join-Path $BspRoot "bspinclude\include"
$BspLib   = Join-Path $BspRoot "bsplib\lib"
$FsblElf  = Join-Path $RepoRoot "Vitis_WS\fsbl_sd_qspi\sd_qspi_platform\export\sd_qspi_platform\sw\sd_qspi_platform\boot\fsbl.elf"

$SrcDir   = Join-Path $RepoRoot "sw\siggen_ctrl"
$MainC    = Join-Path $SrcDir "main.c"
$Lscript  = Join-Path $SrcDir "lscript.ld"
$BuildDir = Join-Path $RepoRoot "Vitis_WS\fsbl_sd_qspi\apps_build"
$ObjFile  = Join-Path $BuildDir "siggen_ctrl.o"
$ElfFile  = Join-Path $BuildDir "siggen_ctrl.elf"

New-Item -ItemType Directory -Force -Path $BuildDir | Out-Null

Write-Host "INFO: Compiling $MainC ..."
& $GccBin -Wall -O2 -g3 -c -fmessage-length=0 `
    -mcpu=cortex-a9 -mfpu=vfpv3 -mfloat-abi=hard `
    "-I$BspInc" -o $ObjFile $MainC
if ($LASTEXITCODE -ne 0) { throw "Compilation failed." }

$SpecFile = Join-Path $BuildDir "Xilinx.spec"
Write-Host "INFO: Linking $ElfFile ..."
& $GccBin -mcpu=cortex-a9 -mfpu=vfpv3 -mfloat-abi=hard `
    "-Wl,-build-id=none" "-specs=$SpecFile" `
    "-Wl,-T" "-Wl,$Lscript" "-L$BspLib" `
    -o $ElfFile $ObjFile `
    "-Wl,--start-group,-lxilffs,-lxil,-lgcc,-lc,-lm,--end-group"
if ($LASTEXITCODE -ne 0) { throw "Linking failed." }

$elfSize = (Get-Item $ElfFile).Length
Write-Host "INFO: Built $ElfFile ($elfSize bytes)"

if (!$SkipBootBin) {
    $ResolvedBit = if ([System.IO.Path]::IsPathRooted($BitPath)) { $BitPath } else { Join-Path $RepoRoot $BitPath }
    if (Test-Path -LiteralPath $ResolvedBit -PathType Leaf) {
        $OutDir  = Join-Path $RepoRoot "artifacts\unified_ctrl"
        New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
        $BifFile = Join-Path $OutDir "boot.bif"
        $BootBin = Join-Path $OutDir "BOOT.BIN"

        $fsblFwd = $FsblElf.Replace('\', '/')
        $bitFwd  = $ResolvedBit.Replace('\', '/')
        $elfFwd  = $ElfFile.Replace('\', '/')

        $bifText = @"
the_ROM_image:
{
    [bootloader] "$fsblFwd"
    "$bitFwd"
    "$elfFwd"
}
"@
        Set-Content -Path $BifFile -Value $bifText -Encoding Ascii
        Write-Host "INFO: Generating unified BOOT.BIN -> $BootBin ..."
        & $Bootgen -arch zynq -image $BifFile -o $BootBin -w on
        if ($LASTEXITCODE -ne 0) { throw "bootgen failed." }
        $binSize = (Get-Item $BootBin).Length
        Write-Host "INFO: Built unified BOOT.BIN ($binSize bytes): $BootBin"
    } else {
        Write-Host "WARNING: Bitstream not found ($ResolvedBit); skipped BOOT.BIN generation."
    }
}
