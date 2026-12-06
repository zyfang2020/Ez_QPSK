#!/usr/bin/env xsct
# Launch unified_ctrl bitstream + siggen_ctrl.elf over JTAG (no SD/QSPI needed).
#
# Usage:
#   & "D:\Program_Files\Xilinx\Vitis\2020.2\bin\xsct.bat" scripts/run_siggen_jtag.tcl

set script_dir [file normalize [file dirname [info script]]]
set repo_root  [file normalize [file join $script_dir ".."]]
set bit_path   [file join $repo_root "artifacts" "unified_ctrl" "Ez_QPSK_unified_ctrl.bit"]
set ps7_init   [file join $repo_root "Vitis_WS" "fsbl_sd_qspi" "sd_qspi_platform" "hw" "ps7_init.tcl"]
set app_elf    [file join $repo_root "Vitis_WS" "fsbl_sd_qspi" "apps_build" "siggen_ctrl.elf"]

foreach {label path} [list "bitstream" $bit_path "ps7_init.tcl" $ps7_init "siggen_ctrl.elf" $app_elf] {
    if {![file exists $path]} {
        puts "ERROR: $label not found: $path"
        exit 1
    }
}

puts "INFO: connecting to hw_server..."
connect

puts "INFO: selecting Cortex-A9 #0 and resetting system..."
targets -set -nocase -filter {name =~ "*Cortex-A9*#0*"}
rst -system
after 300

puts "INFO: programming PL bitstream: $bit_path"
fpga $bit_path

puts "INFO: initializing PS7 (DDR, UART1, SD0, FCLK_CLK0)..."
source $ps7_init
ps7_init
ps7_post_config

puts "INFO: verifying PL_CTRL AXI-Lite @ 0x43C00000..."
puts [mrd -force 0x43C00000 4]

puts "INFO: downloading and starting siggen_ctrl.elf..."
dow $app_elf
con

puts "INFO: siggen_ctrl is running! Open USB-UART (115200 8N1) or press PS KEY1/KEY2."
