#!/usr/bin/env xsct
# Write the boot files to a Micro-SD card inserted in a JTAG-connected AX7020.
#
# Linux boot package (artifacts/linux_sd/sd_card):
#   xsct scripts/write_sd_via_jtag.tcl -linux -check-only
#   xsct scripts/write_sd_via_jtag.tcl -linux
#
# Legacy multiboot (BOOT.BIN and bits/*.bit):
#   xsct scripts/write_sd_via_jtag.tcl -sd-dir artifacts/sd_multiboot/sd_card

set script_dir [file normalize [file dirname [info script]]]
set repo_root  [file normalize [file join $script_dir ".."]]
set sd_dir     [file join $repo_root "artifacts" "sd_multiboot" "sd_card"]
set ps7_init   [file join $repo_root "Vitis_WS" "fsbl_sd_qspi" "sd_qspi_platform" "hw" "ps7_init.tcl"]
set apps_dir   [file join $repo_root "Vitis_WS" "fsbl_sd_qspi" "apps_build"]
set writer_elf ""
set force_mkfs 0
set linux 0
set check_only 0
set custom_sd_dir 0

for {set i 0} {$i < $argc} {incr i} {
    set arg [lindex $argv $i]
    switch -- $arg {
        -force-mkfs { set force_mkfs 1 }
        -linux { set linux 1 }
        -check-only { set check_only 1 }
        -sd-dir {
            incr i
            if {$i >= $argc} { error "-sd-dir requires a path" }
            set sd_dir [file normalize [lindex $argv $i]]
            set custom_sd_dir 1
        }
        -writer-elf {
            incr i
            if {$i >= $argc} { error "-writer-elf requires a path" }
            set writer_elf [file normalize [lindex $argv $i]]
        }
        default {
            puts "ERROR: unknown argument: $arg"
            exit 1
        }
    }
}

if {$check_only && $force_mkfs} { error "-check-only cannot be combined with -force-mkfs" }
if {$linux && !$custom_sd_dir} {
    set sd_dir [file join $repo_root "artifacts" "linux_sd" "sd_card"]
}
if {$writer_elf eq ""} {
    set writer_elf [file join $apps_dir [expr {$linux ? "sd_writer_linux.elf" : "sd_writer.elf"}]]
}

foreach {label path} [list "SD source dir" $sd_dir "ps7_init.tcl" $ps7_init "sd_writer.elf" $writer_elf] {
    if {![file exists $path]} {
        puts "ERROR: $label not found: $path"
        exit 1
    }
}

set file_pairs [list]
if {$linux} {
    foreach name {boot.scr uImage devicetree.dtb uramdisk.image.gz siggen_web.py cf_ddns BOOT.BIN} {
        lappend file_pairs [list [file join $sd_dir $name] "0:/$name"]
    }
} else {
    set root_boot [file join $sd_dir "BOOT.BIN"]
    if {[file exists $root_boot]} {
        lappend file_pairs [list $root_boot "0:/BOOT.BIN"]
    }
    foreach f [lsort [glob -nocomplain -directory [file join $sd_dir "bits"] "*.bit"]] {
        lappend file_pairs [list $f "0:/bits/[file tail $f]"]
    }
}
if {[llength $file_pairs] == 0} { error "No files found in $sd_dir" }
set max_size [expr {($linux ? 32 : 16) * 1024 * 1024}]
foreach pair $file_pairs {
    set f [lindex $pair 0]
    if {![file isfile $f] || [file size $f] == 0 || [file size $f] > $max_size} {
        error "Missing, empty, or oversized SD image file: $f"
    }
}

set MB_ADDR     0x0FFFF000
set MB_CMD      0x0FFFF000
set MB_STATUS   0x0FFFF004
set MB_SIZE     0x0FFFF008
set MB_FLAGS    0x0FFFF00C
set MB_CRC      0x0FFFF010
set MB_ERR      0x0FFFF014
set MB_MAGIC    0x0FFFF018
set MB_PATH     0x0FFFF020
set DATA_ADDR   0x10000000
set READY_MAGIC 0x53445752

proc read_u32 {addr} {
    set vals [mrd -value $addr 1]
    return [expr {[lindex $vals 0] & 0xFFFFFFFF}]
}

proc write_cstr {addr str} {
    set bytes [encoding convertto ascii $str]
    append bytes "\x00"
    while {([string length $bytes] % 4) != 0} {
        append bytes "\x00"
    }
    set len [string length $bytes]
    for {set off 0} {$off < $len} {incr off 4} {
        binary scan [string range $bytes $off [expr {$off + 3}]] i word
        set uword [expr {$word & 0xFFFFFFFF}]
        mwr [expr {$addr + $off}] $uword
    }
}

proc wait_cmd_done {label timeout_ms} {
    global MB_CMD MB_STATUS MB_CRC MB_ERR
    set elapsed 0
    while {$elapsed < $timeout_ms} {
        set cmd [read_u32 $MB_CMD]
        if {$cmd == 0} {
            set st  [read_u32 $MB_STATUS]
            set crc [read_u32 $MB_CRC]
            set err [read_u32 $MB_ERR]
            if {$st != 0} {
                puts [format "ERROR: %s failed: status=0x%08X detail=0x%08X" $label $st $err]
                exit 1
            }
            return $crc
        }
        after 100
        incr elapsed 100
    }
    puts "ERROR: timeout waiting for $label"
    exit 1
}

puts "INFO: connecting to hw_server..."
connect

puts "INFO: selecting Cortex-A9 #0 and initializing PS7 (DDR + SD0)..."
targets -set -nocase -filter {name =~ "*Cortex-A9*#0*"}
rst -system
after 400
source $ps7_init
ps7_init
ps7_post_config

puts "INFO: downloading and starting sd_writer.elf in DDR..."
dow $writer_elf
con

# Switch to APU AXI-AP for non-intrusive DDR mailbox & buffer access
targets -set -nocase -filter {name =~ "APU*"}

set ready 0
for {set t 0} {$t < 50} {incr t} {
    if {[read_u32 $MB_MAGIC] == $READY_MAGIC} {
        set ready 1
        break
    }
    after 100
}
if {!$ready} {
    puts [format "ERROR: sd_writer did not report READY_MAGIC (got 0x%08X)" [read_u32 $MB_MAGIC]]
    exit 1
}
puts "INFO: sd_writer is ready."

set mount_flags [expr {$force_mkfs ? 2 : (!$linux && !$check_only)}]
if {$linux} { set mount_flags [expr {$mount_flags | 4}] }
puts "INFO: mounting SD card (flags=$mount_flags)..."
mwr $MB_FLAGS $mount_flags
mwr $MB_CMD 1
wait_cmd_done "SD mount/format" 60000
puts "INFO: SD card mounted."

if {!$check_only && !$linux} {
    puts "INFO: creating directory 0:/bits ..."
    write_cstr $MB_PATH "0:/bits"
    mwr $MB_CMD 2
    wait_cmd_done "mkdir 0:/bits" 10000
}

if {$check_only} { set file_pairs [list] }
foreach pair $file_pairs {
    set local_file [lindex $pair 0]
    set sd_path    [lindex $pair 1]
    set fsize      [file size $local_file]
    puts [format "INFO: uploading %s (%d bytes) -> %s ..." [file tail $local_file] $fsize $sd_path]
    dow -data $local_file $DATA_ADDR
    mwr $MB_SIZE $fsize
    write_cstr $MB_PATH $sd_path
    mwr $MB_CMD 3
    set crc [wait_cmd_done "write+verify $sd_path" 60000]
    puts [format "INFO: VERIFIED OK: %s (%d bytes, CRC32=0x%08X)" $sd_path $fsize $crc]
}

puts "INFO: unmounting SD card safely..."
mwr $MB_CMD 4
wait_cmd_done "unmount" 10000

if {$check_only} {
    puts "INFO: SD check completed without writing files."
} else {
    puts "INFO: ALL FILES WRITTEN AND BYTE-FOR-BYTE VERIFIED ON SD CARD!"
}
