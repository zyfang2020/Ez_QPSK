#!/usr/bin/env tclsh
# Audit the I-series RX project integration and run the top-level loopback TB.
# Usage:
#   vivado -mode batch -source scripts/check_rx_integration.tcl
#   vivado -mode batch -source scripts/check_rx_integration.tcl -tclargs <project.xpr> ?ax7020|second_zynq?

set script_dir [file normalize [file dirname [info script]]]
set repo_root [file normalize [file join $script_dir ".."]]
set xpr_path [file join $repo_root "Ez_QPSK.xpr"]
if {$argc > 0} {
    set xpr_path [file normalize [lindex $argv 0]]
}
set board_profile "ax7020"
if {$argc > 1} {
    set board_profile [lindex $argv 1]
}
if {$board_profile ni {ax7020 second_zynq}} {
    puts "ERROR: unknown board profile '$board_profile'. Expected ax7020 or second_zynq."
    exit 1
}
if {![file isfile $xpr_path]} {
    puts "ERROR: project not found: $xpr_path"
    exit 1
}

proc add_failure {message} {
    upvar failures failures
    lappend failures $message
}

proc has_project_file_tail {fileset_name tail_name} {
    set fileset [get_filesets $fileset_name]
    return [expr {[llength [get_files -quiet -of_objects $fileset [list "*$tail_name"]]] > 0}]
}

proc bd_pins_share_net {pin_a pin_b} {
    set nets_a [get_bd_nets -quiet -of_objects [get_bd_pins $pin_a]]
    set nets_b [get_bd_nets -quiet -of_objects [get_bd_pins $pin_b]]
    foreach net_a $nets_a {
        foreach net_b $nets_b {
            if {[string equal [get_property NAME $net_a] [get_property NAME $net_b]]} {
                return 1
            }
        }
    }
    return 0
}

proc bd_pin_port_share_net {pin_name port_name} {
    set pin_obj [get_bd_pins -quiet $pin_name]
    set port_obj [get_bd_ports -quiet $port_name]
    if {[llength $pin_obj] == 0 || [llength $port_obj] == 0} {
        return 0
    }
    set pin_nets [get_bd_nets -quiet -of_objects $pin_obj]
    set port_nets [get_bd_nets -quiet -of_objects $port_obj]
    foreach pin_net $pin_nets {
        foreach port_net $port_nets {
            if {[string equal [get_property NAME $pin_net] [get_property NAME $port_net]]} {
                return 1
            }
        }
    }
    return 0
}

open_project $xpr_path
set failures {}

foreach tail_name {
    rx_adc_frontend.v
    rx_dds_wrapper.v
    rx_ddc.v
    rx_decim_fir.v
    rx_rrc_filter.v
    rx_agc.v
    rx_farrow_interp.v
    rx_timing_gardner.v
    rx_carrier_recovery.v
    rx_qpsk_slicer.v
    rx_sync_resolver.v
    rx_acquisition_manager.v
    qpsk_rx_demod.v
    qpsk_rx_dds.xci
    qpsk_rx_decim_fir.xci
    qpsk_rx_rrc_fir.xci
} {
    if {![has_project_file_tail sources_1 $tail_name]} {
        add_failure "sources_1 is missing $tail_name"
    }
}
foreach legacy_tail {qpsk_rx_fixed_demod.v qpsk_rx_ddc.v qpsk_rx_dds_compiler.xci} {
    if {[has_project_file_tail sources_1 $legacy_tail]} {
        add_failure "sources_1 still contains legacy $legacy_tail"
    }
}
foreach ip_tail {qpsk_rx_dds.xci qpsk_rx_decim_fir.xci qpsk_rx_rrc_fir.xci} {
    set ip_file [get_files -quiet -of_objects [get_filesets sources_1] [list "*$ip_tail"]]
    if {[llength $ip_file] > 0 && [get_property GENERATE_SYNTH_CHECKPOINT $ip_file] != 0} {
        add_failure "$ip_tail must use in-context synthesis below the BD module reference"
    }
}
if {[has_project_file_tail constrs_1 pl_comm_top_io_ax7020_j11_debug.xdc]} {
    add_failure "constrs_1 still contains the legacy J11 RX debug constraint"
}
set scope_xdc [get_files -quiet -of_objects [get_filesets constrs_1] [list "*pl_comm_top_io_ax7020_j11_scope.xdc"]]
if {$board_profile eq "ax7020"} {
    if {[llength $scope_xdc] == 0} {
        add_failure "constrs_1 is missing the AX7020 J11 scope constraint"
    } elseif {![get_property IS_ENABLED [lindex $scope_xdc 0]]} {
        add_failure "AX7020 J11 scope constraint is disabled"
    }
} elseif {[llength $scope_xdc] > 0 && [get_property IS_ENABLED [lindex $scope_xdc 0]]} {
    add_failure "AX7020 J11 scope constraint must be disabled for second_zynq"
}

set bd_file [get_files -quiet "*zynq_dma.bd"]
if {[llength $bd_file] == 0} {
    add_failure "zynq_dma.bd is missing"
} else {
    open_bd_design [lindex $bd_file 0]
    set wrapper_cell "pl_comm_top_fixed_cfg_0"
    set ila_cell "ila_0"
    if {[llength [get_bd_cells -quiet $wrapper_cell]] == 0} {
        add_failure "BD wrapper cell is missing: $wrapper_cell"
    } elseif {[llength [get_bd_cells -quiet $ila_cell]] == 0} {
        add_failure "BD ILA cell is missing: $ila_cell"
    } else {
        foreach signal_name {rx_sym rx_valid rx_lock rx_sync} {
            if {[llength [get_bd_pins -quiet "${wrapper_cell}/${signal_name}"]] == 0} {
                add_failure "BD wrapper pin is missing: $signal_name"
            }
        }
        foreach signal_name {scope_tx_bit scope_rx_bit} {
            if {[llength [get_bd_pins -quiet "${wrapper_cell}/${signal_name}"]] == 0} {
                add_failure "BD wrapper pin is missing: $signal_name"
            }
        }
        foreach {property_name expected_value} {
            CONFIG.C_NUM_OF_PROBES 6
            CONFIG.C_PROBE0_WIDTH 10
            CONFIG.C_PROBE1_WIDTH 12
            CONFIG.C_PROBE2_WIDTH 2
            CONFIG.C_PROBE3_WIDTH 1
            CONFIG.C_PROBE4_WIDTH 1
            CONFIG.C_PROBE5_WIDTH 1
        } {
            set actual_value [get_property $property_name [get_bd_cells $ila_cell]]
            if {$actual_value != $expected_value} {
                add_failure "$ila_cell $property_name is $actual_value, expected $expected_value"
            }
        }
        foreach signal_name {scope_tx_bit scope_rx_bit} {
            set port_obj [get_bd_ports -quiet $signal_name]
            if {$board_profile eq "ax7020"} {
                if {[llength $port_obj] == 0} {
                    add_failure "AX7020 BD scope output port is missing: $signal_name"
                } elseif {![bd_pin_port_share_net "${wrapper_cell}/${signal_name}" $signal_name]} {
                    add_failure "$signal_name is not connected to its BD output port"
                }
            } elseif {[llength $port_obj] > 0} {
                add_failure "second_zynq must not expose unmapped scope port: $signal_name"
            }
        }
        foreach {signal_name probe_name} {
            rx_sym probe2
            rx_valid probe3
            rx_lock probe4
            rx_sync probe5
        } {
            if {[llength [get_bd_pins -quiet "${wrapper_cell}/${signal_name}"]] > 0 &&
                [llength [get_bd_pins -quiet "${ila_cell}/${probe_name}"]] > 0 &&
                ![bd_pins_share_net "${wrapper_cell}/${signal_name}" "${ila_cell}/${probe_name}"]} {
                add_failure "$signal_name is not connected to $ila_cell/$probe_name"
            }
        }
    }
    foreach legacy_port {
        rx_demod_bit
        rx_demod_lock
        rx_demod_sym_ser
        tx_mod_sym_ser
    } {
        if {[llength [get_bd_ports -quiet $legacy_port]] > 0} {
            add_failure "legacy BD output port remains: $legacy_port"
        }
    }
}

if {[llength $failures] > 0} {
    foreach failure $failures {
        puts "ERROR: $failure"
    }
    close_project
    exit 1
}
puts "INFO: RX source/IP, BD pins, ILA probes, scope outputs, and legacy cleanup audit passed for $board_profile."

set sim_top "tb_pl_comm_top_fixed_cfg_loopback"
set project_dir [get_property DIRECTORY [current_project]]
set project_name [get_property NAME [current_project]]
set sim_log [file join $project_dir "${project_name}.sim" "sim_1" "behav" "xsim" "simulate.log"]
set_property top $sim_top [get_filesets sim_1]
update_compile_order -fileset sim_1
reset_simulation
launch_simulation -simset sim_1 -mode behavioral
run all
close_sim
close_project

if {![file isfile $sim_log]} {
    puts "ERROR: simulation log not found: $sim_log"
    exit 1
}
set stream [open $sim_log r]
set sim_text [read $stream]
close $stream
if {[string first {[TB_PL_LOOPBACK][FAIL]} $sim_text] >= 0} {
    puts "ERROR: top-level loopback simulation reported FAIL. See $sim_log"
    exit 1
}
if {[string first {[TB_PL_LOOPBACK][PASS]} $sim_text] < 0} {
    puts "ERROR: top-level loopback simulation did not report PASS. See $sim_log"
    exit 1
}
puts "INFO: RX top-level integration check completed."
