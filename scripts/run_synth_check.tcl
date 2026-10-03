#!/usr/bin/env tclsh
# Run synth_1 as a batch sanity check for the current Vivado project.
# Usage:
#   vivado -mode batch -source scripts/run_synth_check.tcl
#   vivado -mode batch -source scripts/run_synth_check.tcl -tclargs <project.xpr>

set script_dir [file normalize [file dirname [info script]]]
set repo_root  [file normalize [file join $script_dir ".."]]
set xpr_path   [file join $repo_root "Ez_QPSK.xpr"]
if {$argc > 0} {
    set xpr_path [file normalize [lindex $argv 0]]
}
set rx_sources_helper [file join $script_dir "add_rx_chain_sources.tcl"]

if {![file exists $xpr_path]} {
    puts "ERROR: project not found: $xpr_path"
    exit 1
}
if {![file exists $rx_sources_helper]} {
    puts "ERROR: RX source helper not found: $rx_sources_helper"
    exit 1
}
source $rx_sources_helper

qpsk_sanitize_closed_xpr $xpr_path
open_project $xpr_path

if {[llength [get_filesets sources_1]] == 0} {
    puts "ERROR: fileset sources_1 not found."
    close_project
    exit 1
}

if {[llength [get_runs synth_1]] == 0} {
    puts "ERROR: run synth_1 not found."
    close_project
    exit 1
}

qpsk_add_rx_chain_sources $repo_root
qpsk_remove_legacy_rx_debug_constraint $repo_root

reset_run synth_1
launch_runs synth_1 -jobs 2
wait_on_run synth_1

set synth_status [get_property STATUS [get_runs synth_1]]
puts "INFO: synth_1 status: $synth_status"
if {[string first "Complete" $synth_status] < 0} {
    puts "ERROR: synth_1 did not complete successfully."
    close_project
    exit 1
}

open_run synth_1
set synth_run_dir [get_property DIRECTORY [get_runs synth_1]]
report_utilization -file [file join $synth_run_dir "utilization_synth_check.rpt"]
close_project

puts "INFO: synthesis check completed."
