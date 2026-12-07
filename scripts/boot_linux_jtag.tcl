#!/usr/bin/env xsct
# Boot AX7020 Ez_QPSK Linux directly from DDR over JTAG (no SD card required).

set script_dir [file normalize [file dirname [info script]]]
set repo_root  [file normalize [file join $script_dir ".."]]
set ps7_init   [file join $repo_root "Vitis_WS" "fsbl_sd_qspi" "sd_qspi_platform" "hw" "ps7_init.tcl"]
set bit_path   [file join $repo_root "artifacts" "unified_ctrl" "Ez_QPSK_unified_ctrl.bit"]
set jtag_dir   [file join $repo_root "artifacts" "linux_sd" "jtag_boot"]
set zimage     [file join $jtag_dir "zImage"]
set dtb_file   [file join $jtag_dir "jtag_devicetree.dtb"]
set initrd     [file join $jtag_dir "jtag_rootfs.cpio.gz"]

foreach {lbl p} [list "ps7_init.tcl" $ps7_init "bitstream" $bit_path "zImage" $zimage "dtb" $dtb_file "initrd" $initrd] {
    if {![file exists $p]} {
        puts "ERROR: missing $lbl: $p"
        exit 1
    }
}

puts "INFO: connecting to hw_server..."
connect
after 500
puts "INFO: targets:"
puts [targets]

targets -set -nocase -filter {name =~ "*APU*"}
rst -system
after 500
targets -set -nocase -filter {name =~ "*Cortex-A9*#0*"}
catch {stop}
after 100

puts "INFO: programming PL bitstream ($bit_path)..."
fpga -file $bit_path
after 300

puts "INFO: running ps7_init + ps7_post_config..."
targets -set -nocase -filter {name =~ "*Cortex-A9*#0*"}
source $ps7_init
ps7_init
ps7_post_config
after 100

# Clean synchronized hardware reset of Zynq USB0 + USB3320C (MIO46 OTG_RESETN)
puts "INFO: synchronized reset of USB0 (SLCR USB_RST_CTRL) + MIO46 (0 -> 100ms -> 1)..."
mwr -force 0xF8000008 0x0000DF0D
mwr -force 0xF8000210 0x00000001
set g_dir1 [lindex [mrd -force -value 0xE000A244 1] 0]
set g_oen1 [lindex [mrd -force -value 0xE000A248 1] 0]
set g_dat1 [lindex [mrd -force -value 0xE000A044 1] 0]
mwr -force 0xE000A244 [expr {$g_dir1 | 0x4000}]
mwr -force 0xE000A248 [expr {$g_oen1 | 0x4000}]
mwr -force 0xE000A044 [expr {$g_dat1 & ~0x4000}]
after 100
mwr -force 0xE000A044 [expr {$g_dat1 | 0x4000}]
after 50
mwr -force 0xF8000210 0x00000000
mwr -force 0xF8000004 0x0000767B
after 100

# Verify PL AXI-Lite v2.1 online before loading Linux
set r_dc  [lindex [mrd -force -value 0x43C0000C 1] 0]
set r_ver [lindex [mrd -force -value 0x43C00010 1] 0]
puts [format "INFO: PL_CTRL probe: REG_DC=0x%08X (expect 0x5150xxxx)  REG_VER=0x%08X (expect 0x00020001)" $r_dc $r_ver]

puts "INFO: downloading DTB -> 0x02000000 ..."
dow -data $dtb_file 0x02000000
puts "INFO: downloading zImage (8.3 MB) -> 0x02080000 ..."
dow -data $zimage 0x02080000
puts "INFO: downloading initramfs (16.7 MB) -> 0x04000000 ..."
dow -data $initrd 0x04000000

puts "INFO: configuring ARM Linux boot registers (r0=0, r1=0xffffffff, r2=0x02000000, pc=0x02080000)..."
catch {stop}
after 100
rwr r0   0x00000000
rwr r1   0xFFFFFFFF
rwr r2   0x02000000
rwr cpsr 0x000001D3
rwr pc   0x02080000

puts "INFO: starting Linux kernel..."
con

puts "INFO: waiting 12 seconds for Linux boot & siggen_web startup..."
after 12000

# Non-intrusive check via APU
targets -set -nocase -filter {name =~ "*APU*"}
set r0_after [lindex [mrd -force -value 0x43C00000 1] 0]
set r1_after [lindex [mrd -force -value 0x43C00004 1] 0]
set r_stat   [lindex [mrd -force -value 0x43C00014 1] 0]
set r_adc    [lindex [mrd -force -value 0x43C0001C 1] 0]
puts [format "INFO: Post-boot PL check: R0=0x%08X R1=0x%08X RX_STAT=0x%08X ADC_STAT=0x%08X" $r0_after $r1_after $r_stat $r_adc]
puts "INFO: JTAG Linux boot sequence completed."
