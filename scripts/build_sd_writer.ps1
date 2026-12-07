# Build the temporary JTAG SD writer against the existing standalone BSP.
[CmdletBinding()]
param([string]$VitisRoot = 'D:\Program_Files\Xilinx\Vitis\2020.2')

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
$workspace = Join-Path $repoRoot 'Vitis_WS\fsbl_sd_qspi'
$bsp = Join-Path $workspace 'sd_qspi_platform\export\sd_qspi_platform\sw\sd_qspi_platform\standalone_domain'
$gcc = Join-Path $VitisRoot 'gnu\aarch32\nt\gcc-arm-none-eabi\bin\arm-none-eabi-gcc.exe'
$source = Join-Path $repoRoot 'sw\sd_writer\main.c'
$linkerScript = Join-Path $repoRoot 'sw\sd_writer\lscript.ld'
$buildDir = Join-Path $workspace 'apps_build'
$specs = Join-Path $buildDir 'sd_writer_linux.spec'
$elf = Join-Path $buildDir 'sd_writer_linux.elf'

New-Item -ItemType Directory -Force -Path $buildDir | Out-Null
Set-Content -LiteralPath $specs -Encoding Ascii -Value '*startfile:', 'crti%O%s crtbegin%O%s'
& $gcc -Wall -Wextra -O2 -g3 -mcpu=cortex-a9 -mfpu=vfpv3 -mfloat-abi=hard `
    "-I$bsp/bspinclude/include" "-L$bsp/bsplib/lib" "-specs=$specs" `
    '-Wl,-build-id=none' "-Wl,-T,$linkerScript" -o $elf $source `
    '-Wl,--start-group,-lxilffs,-lxil,-lgcc,-lc,-lm,--end-group'
if ($LASTEXITCODE -ne 0) { throw 'SD writer build failed.' }
Write-Host "Built $elf"
