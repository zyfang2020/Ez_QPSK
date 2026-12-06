#!/usr/bin/env tclsh
# Build a board image for PL-side QPSK demod bring-up.
#
# This keeps the existing BD/PS/DMA topology, sets the fixed RTL wrapper to
# the requested RX mode, connects the public RX result/status signals to the
# existing ILA, exposes scope-friendly TX/RX bits only for the AX7020 profile,
# runs implementation through bitstream, checks routed timing, and copies
# .bit/.ltx into artifacts/<mode>.
#
# Usage:
#   vivado -mode batch -source scripts/run_external_rx_bitstream.tcl
#   vivado -mode batch -source scripts/run_external_rx_bitstream.tcl -tclargs external_rx
#   vivado -mode batch -source scripts/run_external_rx_bitstream.tcl -tclargs loopback
#   vivado -mode batch -source scripts/run_external_rx_bitstream.tcl -tclargs new_interface_rx
#   vivado -mode batch -source scripts/run_external_rx_bitstream.tcl -tclargs original_tx_prbs
#   Add -observe after the mode to enable TX/RX waveform probes.
#
# Modes:
#   external_rx      : AX7020 IO, TX disabled, RX enabled. Single-board/current-board RX.
#   external_rx_ber  : AX7020 RX-only with waveforms and J11 BER SPI.
#   loopback         : AX7020 IO, TX sync+PRBS blocks enabled, RX enabled.
#   loopback_prbs    : compatibility alias for loopback.
#   loopback_prbs_ber: AX7020 PRBS TX/RX with waveforms and J11 BER SPI.
#   new_interface_rx : historical new HS IO, TX disabled, RX enabled.
#   original_tx_prbs : original AX7020 IO, TX sync+PRBS blocks enabled, RX disabled.
#   original_tx_gray : original AX7020 IO, TX Gray-cycle enabled, RX disabled.

set script_dir [file normalize [file dirname [info script]]]
set repo_root  [file normalize [file join $script_dir ".."]]
set xpr_path   [file join $repo_root "Ez_QPSK.xpr"]
set bd_path    [file join $repo_root "Ez_QPSK.srcs" "sources_1" "bd" "zynq_dma" "zynq_dma.bd"]
set board_io_helper [file join $script_dir "select_qpsk_board_io_constraints.tcl"]
set rx_sources_helper [file join $script_dir "add_rx_chain_sources.tcl"]
set cell_name  "pl_comm_top_fixed_cfg_0"
set ila_name   "ila_0"

set mode "external_rx"
if {[llength $argv] > 0} {
    set mode [lindex $argv 0]
}

set observe 0
set ber_io 0
set ber_selftest 0
set export_xsa 0
set fixed_tx_gain_q8 1536
set custom_artifact_name ""
for {set arg_idx 1} {$arg_idx < [llength $argv]} {incr arg_idx} {
    switch -- [lindex $argv $arg_idx] {
        -observe {set observe 1}
        -tx_gain_q8 {
            incr arg_idx
            if {$arg_idx >= [llength $argv]} {
                error "missing value after -tx_gain_q8"
            }
            set fixed_tx_gain_q8 [lindex $argv $arg_idx]
            if {![string is integer -strict $fixed_tx_gain_q8] || $fixed_tx_gain_q8 <= 0} {
                error "invalid -tx_gain_q8 value: $fixed_tx_gain_q8"
            }
        }
        -artifact_name {
            incr arg_idx
            if {$arg_idx >= [llength $argv]} {
                error "missing value after -artifact_name"
            }
            set custom_artifact_name [lindex $argv $arg_idx]
            if {$custom_artifact_name eq ""} {
                error "invalid empty -artifact_name"
            }
        }
        default {error "unknown build option: [lindex $argv $arg_idx]"}
    }
}

set board_profile "ax7020"
set artifact_mode $mode
switch -- $mode {
    external_rx -
    external_rx_ber {
        set fixed_tx_en 0
        set fixed_rx_en 1
        set fixed_qpsk_mode_sel 0
        set board_profile "ax7020"
        if {$mode eq "external_rx_ber"} {
            set observe 1
            set ber_io 1
        }
    }
    loopback -
    loopback_prbs -
    loopback_prbs_ber {
        set fixed_tx_en 1
        set fixed_rx_en 1
        set fixed_qpsk_mode_sel 2
        set board_profile "ax7020"
        if {$mode eq "loopback_prbs_ber"} {
            set observe 1
            set ber_io 1
        }
    }
    loopback_cw_7m {
        set fixed_tx_en 1
        set fixed_rx_en 1
        set fixed_qpsk_mode_sel 3
        set board_profile "ax7020"
        set observe 1
        set ber_io 0
        set artifact_mode "loopback_cw_7m"
    }
    unified_ctrl {
        set fixed_tx_en 1
        set fixed_rx_en 1
        set fixed_qpsk_mode_sel 2
        set board_profile "ax7020"
        set observe 1
        set ber_io 1
        set ber_selftest 0
        set export_xsa 1
        set artifact_mode "unified_ctrl"
    }
    new_interface_rx {
        set fixed_tx_en 0
        set fixed_rx_en 1
        set fixed_qpsk_mode_sel 0
        set board_profile "second_zynq"
        set artifact_mode "new_interface_rx"
    }
    original_tx_prbs {
        set fixed_tx_en 1
        set fixed_rx_en 0
        set fixed_qpsk_mode_sel 2
        set board_profile "ax7020"
        set artifact_mode "original_tx_prbs"
    }
    original_tx_gray {
        set fixed_tx_en 1
        set fixed_rx_en 0
        set fixed_qpsk_mode_sel 0
        set board_profile "ax7020"
        set artifact_mode "original_tx_gray"
    }
    ber_spi_selftest {
        set fixed_tx_en 0
        set fixed_rx_en 0
        set fixed_qpsk_mode_sel 2
        set board_profile "ax7020"
        set observe 1
        set ber_io 1
        set ber_selftest 1
        set artifact_mode "ber_spi_selftest"
    }
    default {
        puts "ERROR: unknown mode '$mode'. Expected external_rx, external_rx_ber, loopback, loopback_prbs, loopback_prbs_ber, new_interface_rx, original_tx_prbs, original_tx_gray, or ber_spi_selftest."
        exit 1
    }
}

if {$observe && !$ber_io} {append artifact_mode "_waveforms"}
if {$custom_artifact_name ne ""} {set artifact_mode $custom_artifact_name}
set out_dir [file join $repo_root "artifacts" $artifact_mode]

proc require_file {file_path label} {
    if {![file exists $file_path]} {
        puts "ERROR: $label not found: $file_path"
        exit 1
    }
}

proc object_name {obj} {
    if {[llength $obj] == 0} {
        return ""
    }
    return [string trimleft [lindex $obj 0] "/"]
}

proc connect_pin_to_net {pin_name net_name} {
    set pin_obj [get_bd_pins -quiet $pin_name]
    if {[llength $pin_obj] == 0} {
        error "BD pin not found: $pin_name"
    }
    set net_obj [get_bd_nets -quiet $net_name]
    if {[llength $net_obj] == 0} {
        error "BD net not found: $net_name"
    }

    foreach old_net [get_bd_nets -quiet -of_objects $pin_obj] {
        if {[object_name $old_net] ne $net_name} {
            disconnect_bd_net -objects $pin_obj -net $old_net
        }
    }

    set pin_nets [get_bd_nets -quiet -of_objects $pin_obj]
    if {([llength $pin_nets] == 0) || ([object_name $pin_nets] ne $net_name)} {
        connect_bd_net -net $net_name $pin_obj
    }
}

proc connect_pin_pair_to_net {pin_a_name pin_b_name net_name} {
    set pin_a [get_bd_pins -quiet $pin_a_name]
    set pin_b [get_bd_pins -quiet $pin_b_name]
    if {[llength $pin_a] == 0} {
        error "BD pin not found: $pin_a_name"
    }
    if {[llength $pin_b] == 0} {
        error "BD pin not found: $pin_b_name"
    }

    set net_obj [get_bd_nets -quiet $net_name]
    if {[llength $net_obj] == 0} {
        set net_obj [create_bd_net $net_name]
    }
    foreach pin_obj [list $pin_a $pin_b] {
        foreach old_net [get_bd_nets -quiet -of_objects $pin_obj] {
            if {[object_name $old_net] ne $net_name} {
                disconnect_bd_net -net $old_net $pin_obj
            }
        }
        set pin_nets [get_bd_nets -quiet -of_objects $pin_obj]
        if {[llength $pin_nets] == 0} {
            connect_bd_net -net $net_name $pin_obj
        }
    }
}

proc connect_pin_to_port {pin_name port_name net_name} {
    set pin_obj [get_bd_pins -quiet $pin_name]
    set port_obj [get_bd_ports -quiet $port_name]
    if {[llength $pin_obj] == 0} {
        error "BD pin not found: $pin_name"
    }
    if {[llength $port_obj] == 0} {
        error "BD port not found: $port_name"
    }

    set net_obj [get_bd_nets -quiet $net_name]
    if {[llength $net_obj] == 0} {
        set net_obj [create_bd_net $net_name]
    }
    foreach endpoint [list $pin_obj $port_obj] {
        foreach old_net [get_bd_nets -quiet -of_objects $endpoint] {
            if {[object_name $old_net] ne $net_name} {
                disconnect_bd_net -net $old_net $endpoint
            }
        }
        set endpoint_nets [get_bd_nets -quiet -of_objects $endpoint]
        if {[llength $endpoint_nets] == 0} {
            connect_bd_net -net $net_name $endpoint
        }
    }
}

proc remove_legacy_rx_debug_bd {} {
    foreach net_name {
        pl_comm_top_fixed_cfg_0_rx_demod_dbg_bus
        pl_comm_top_fixed_cfg_0_rx_demod_bit
        pl_comm_top_fixed_cfg_0_rx_demod_lock
        pl_comm_top_fixed_cfg_0_rx_demod_sym_ser
        pl_comm_top_fixed_cfg_0_tx_mod_sym_ser
    } {
        set net_obj [get_bd_nets -quiet $net_name]
        if {[llength $net_obj] > 0} {
            delete_bd_objs $net_obj
        }
    }
    foreach port_name {
        rx_demod_bit
        rx_demod_lock
        rx_demod_sym_ser
        tx_mod_sym_ser
    } {
        set port_obj [get_bd_ports -quiet $port_name]
        if {[llength $port_obj] > 0} {
            delete_bd_objs $port_obj
        }
    }
}

proc refresh_module_reference_if_possible {cell_name} {
    set ip_candidates [get_ips -quiet *pl_comm_top_fixed_cfg*]
    set module_ref_target $cell_name
    if {[llength $ip_candidates] > 0} {
        set module_ref_target [lindex $ip_candidates 0]
    }
    if {[catch {update_module_reference $module_ref_target} update_msg]} {
        puts "WARNING: update_module_reference returned nonzero: $update_msg"
        puts "WARNING: continuing; required pins will be checked before saving the BD."
    }
}

proc ensure_rx_ila_probes {cell_name ila_name observe tx_en rx_en ber_io} {
    set ila_obj [get_bd_cells -quiet $ila_name]
    if {[llength $ila_obj] == 0} {
        error "BD ILA cell not found: $ila_name"
    }

    set waveform_probes {}
    foreach signal_name {observe_tx observe_ddc observe_rrc observe_agc observe_timing
                         observe_carrier observe_frequency_word observe_rx_status observe_ber} {
        set old_net [get_bd_nets -quiet ${cell_name}_${signal_name}]
        if {[llength $old_net]} {delete_bd_objs $old_net}
    }
    if {$observe && $tx_en} {lappend waveform_probes observe_tx 53}
    if {$observe && $rx_en} {
        lappend waveform_probes observe_ddc 37 observe_rrc 41 observe_agc 37 \
            observe_timing 37 observe_carrier 37 observe_frequency_word 32 \
            observe_rx_status 8
    }
    if {$ber_io} {lappend waveform_probes observe_ber 5}
    set ila_properties [list \
        CONFIG.C_NUM_OF_PROBES [expr {6 + [llength $waveform_probes] / 2}] \
        CONFIG.C_DATA_DEPTH [expr {$observe ? 4096 : 1024}] \
        CONFIG.C_INPUT_PIPE_STAGES [expr {$observe ? 1 : 0}] \
        CONFIG.C_PROBE0_WIDTH {10} \
        CONFIG.C_PROBE1_WIDTH {12} \
        CONFIG.C_PROBE2_WIDTH {2} \
        CONFIG.C_PROBE3_WIDTH {1} \
        CONFIG.C_PROBE4_WIDTH {1} \
        CONFIG.C_PROBE5_WIDTH {1} \
    ]
    set probe_idx 6
    foreach {signal_name width} $waveform_probes {
        lappend ila_properties CONFIG.C_PROBE${probe_idx}_WIDTH $width
        incr probe_idx
    }
    set_property -dict $ila_properties $ila_obj

    foreach {signal_name probe_name} {
        rx_sym   probe2
        rx_valid probe3
        rx_lock  probe4
        rx_sync  probe5
    } {
        if {[llength [get_bd_pins -quiet "${cell_name}/${signal_name}"]] == 0} {
            error "BD cell ${cell_name} does not expose ${signal_name}. Refresh the module reference first."
        }
        if {[llength [get_bd_pins -quiet "${ila_name}/${probe_name}"]] == 0} {
            error "BD ILA ${ila_name} does not expose ${probe_name}."
        }
        connect_pin_pair_to_net "${cell_name}/${signal_name}" \
                                "${ila_name}/${probe_name}" \
                                "${cell_name}_${signal_name}"
    }
    set probe_idx 6
    foreach {signal_name width} $waveform_probes {
        connect_pin_pair_to_net "${cell_name}/${signal_name}" "${ila_name}/probe${probe_idx}" \
                                "${cell_name}_${signal_name}"
        incr probe_idx
    }
    connect_pin_to_net "${ila_name}/clk" "processing_system7_0_FCLK_CLK0"
}

proc configure_scope_outputs {cell_name board_profile} {
    foreach signal_name {scope_tx_bit scope_rx_bit} {
        set pin_name "${cell_name}/${signal_name}"
        set pin_obj [get_bd_pins -quiet $pin_name]
        if {[llength $pin_obj] == 0} {
            error "BD cell ${cell_name} does not expose ${signal_name}. Refresh the module reference first."
        }

        set net_name "${cell_name}_${signal_name}"
        set port_obj [get_bd_ports -quiet $signal_name]
        if {$board_profile eq "ax7020"} {
            if {[llength $port_obj] == 0} {
                create_bd_port -dir O $signal_name
            }
            connect_pin_to_port $pin_name $signal_name $net_name
        } else {
            if {[llength $port_obj] > 0} {
                delete_bd_objs $port_obj
            }
            foreach old_net [get_bd_nets -quiet -of_objects $pin_obj] {
                delete_bd_objs $old_net
            }
        }
    }
}

proc ensure_axi_ctrl_bd {cell_name} {
    set ctrl_intf [get_bd_intf_pins -quiet "${cell_name}/S_AXI_CTRL"]
    if {[llength $ctrl_intf] == 0} {
        error "BD cell ${cell_name} does not expose S_AXI_CTRL. Refresh the module reference first."
    }
    set periph [get_bd_cells -quiet ps7_0_axi_periph]
    if {[llength $periph] == 0} {
        error "BD cell ps7_0_axi_periph not found."
    }
    if {[get_property CONFIG.NUM_MI $periph] < 2} {
        set_property -dict [list CONFIG.NUM_MI {2}] $periph
    }
    set m01_intf [get_bd_intf_pins -quiet ps7_0_axi_periph/M01_AXI]
    if {[llength [get_bd_intf_nets -quiet -of_objects $ctrl_intf]] == 0} {
        connect_bd_intf_net $m01_intf $ctrl_intf
    }
    connect_pin_to_net "ps7_0_axi_periph/M01_ACLK" "processing_system7_0_FCLK_CLK0"
    connect_pin_to_net "ps7_0_axi_periph/M01_ARESETN" "rst_ps7_0_100M_peripheral_aresetn1"
    assign_bd_address -quiet
    set segs [get_bd_addr_segs -quiet -of_objects [get_bd_addr_spaces processing_system7_0/Data] *${cell_name}*]
    if {[llength $segs] > 0} {
        set seg [lindex $segs 0]
        set_property offset 0x43C00000 $seg
        set_property range  64K        $seg
        puts "INFO: S_AXI_CTRL mapped at offset=[get_property offset $seg] range=[get_property range $seg]"
    }
}

proc configure_ber_outputs {cell_name enabled xdc_path} {
    qpsk_remove_project_file_by_tail constrs_1 [file tail $xdc_path]
    foreach signal_name {ber_data ber_sck ber_nss} {
        set port_obj [get_bd_ports -quiet $signal_name]
        set net_obj [get_bd_nets -quiet ${cell_name}_${signal_name}]
        if {$enabled} {
            if {![llength $port_obj]} {create_bd_port -dir O $signal_name}
            connect_pin_to_port "${cell_name}/${signal_name}" $signal_name "${cell_name}_${signal_name}"
        } else {
            if {[llength $port_obj]} {delete_bd_objs $port_obj}
            if {[llength $net_obj]} {delete_bd_objs $net_obj}
        }
    }
    if {$enabled} {
        require_file $xdc_path "AX7020 BER constraint"
        qpsk_add_file_if_missing constrs_1 $xdc_path
    }
}

require_file $xpr_path "project"
require_file $bd_path "BD"
require_file $board_io_helper "board IO constraint helper"
require_file $rx_sources_helper "RX source helper"
source $board_io_helper
source $rx_sources_helper

qpsk_sanitize_closed_xpr $xpr_path
open_project $xpr_path

if {[llength [get_filesets sources_1]] == 0} {
    puts "ERROR: fileset sources_1 not found."
    close_project
    exit 1
}
if {[llength [get_filesets constrs_1]] == 0} {
    puts "ERROR: fileset constrs_1 not found."
    close_project
    exit 1
}
if {[llength [get_runs synth_1]] == 0} {
    puts "ERROR: run synth_1 not found."
    close_project
    exit 1
}
if {[llength [get_runs impl_1]] == 0} {
    puts "ERROR: run impl_1 not found."
    close_project
    exit 1
}

qpsk_add_rx_chain_sources $repo_root
qpsk_remove_legacy_rx_debug_constraint $repo_root
qpsk_select_board_io_constraints $repo_root $board_profile

open_bd_design $bd_path
remove_legacy_rx_debug_bd
refresh_module_reference_if_possible $cell_name
set cell_obj [get_bd_cells -quiet $cell_name]
if {[llength $cell_obj] == 0} {
    puts "ERROR: BD cell not found: $cell_name"
    close_project
    exit 1
}

set cell_props [list_property $cell_obj]
foreach prop {CONFIG.FIXED_TX_EN CONFIG.FIXED_RX_EN CONFIG.FIXED_QPSK_MODE_SEL CONFIG.ENABLE_BER CONFIG.BER_SELFTEST CONFIG.FIXED_TX_GAIN_Q8} {
    if {[lsearch -exact $cell_props $prop] < 0} {
        puts "ERROR: $cell_name does not expose $prop. Refresh the module reference first."
        close_project
        exit 1
    }
}

set_property -dict [list \
    CONFIG.FIXED_TX_EN $fixed_tx_en \
    CONFIG.FIXED_RX_EN $fixed_rx_en \
    CONFIG.FIXED_QPSK_MODE_SEL $fixed_qpsk_mode_sel \
    CONFIG.ENABLE_BER $ber_io \
    CONFIG.BER_SELFTEST $ber_selftest \
    CONFIG.FIXED_TX_GAIN_Q8 $fixed_tx_gain_q8 \
] $cell_obj
puts "INFO: configured $cell_name (TX=$fixed_tx_en RX=$fixed_rx_en MODE=$fixed_qpsk_mode_sel BER=$ber_io BER_SELFTEST=$ber_selftest TX_GAIN_Q8=$fixed_tx_gain_q8)"

if {[catch {ensure_rx_ila_probes $cell_name $ila_name $observe $fixed_tx_en $fixed_rx_en $ber_io} ila_msg]} {
    puts "ERROR: RX result/status ILA setup failed: $ila_msg"
    close_project
    exit 1
}

if {[catch {configure_scope_outputs $cell_name $board_profile} scope_msg]} {
    puts "ERROR: scope output setup failed: $scope_msg"
    close_project
    exit 1
}

configure_ber_outputs $cell_name $ber_io \
    [file join $repo_root "Constraints" "pl_comm_top_io_ax7020_j11_ber.xdc"]

if {[catch {ensure_axi_ctrl_bd $cell_name} axi_msg]} {
    puts "ERROR: S_AXI_CTRL BD setup failed: $axi_msg"
    close_project
    exit 1
}

validate_bd_design
save_bd_design
generate_target all [get_files $bd_path]
make_wrapper -files [get_files $bd_path] -top -import -force
update_compile_order -fileset sources_1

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

set_property STEPS.PHYS_OPT_DESIGN.IS_ENABLED true [get_runs impl_1]
set_property STEPS.POST_ROUTE_PHYS_OPT_DESIGN.IS_ENABLED true [get_runs impl_1]
reset_run impl_1
launch_runs impl_1 -to_step write_bitstream -jobs 4
wait_on_run impl_1

set impl_status [get_property STATUS [get_runs impl_1]]
puts "INFO: impl_1 status: $impl_status"
if {[string first "Complete" $impl_status] < 0} {
    puts "ERROR: impl_1 did not complete write_bitstream successfully."
    close_project
    exit 1
}

open_run impl_1
set timing_rpt [file join $repo_root "Ez_QPSK.runs" "impl_1" "timing_${artifact_mode}_bitstream.rpt"]
set io_rpt [file join $repo_root "Ez_QPSK.runs" "impl_1" "io_${artifact_mode}_bitstream.rpt"]
report_timing_summary -file $timing_rpt
report_io -file $io_rpt

if {$ber_io} {
    foreach {signal_name expected_pin} {ber_data F20 ber_sck G20 ber_nss H18} {
        set port [get_ports $signal_name]
        if {[get_property PACKAGE_PIN $port] ne $expected_pin ||
            [get_property IOSTANDARD $port] ne "LVCMOS33"} {
            error "routed BER IO differs from requested constraint: $signal_name"
        }
    }
}

if {$board_profile eq "ax7020"} {
    foreach {port_name expected_pin} {
        scope_tx_bit F17
        scope_rx_bit F16
    } {
        set port_obj [get_ports -quiet $port_name]
        if {[llength $port_obj] != 1} {
            puts "ERROR: routed design is missing scope port $port_name."
            close_project
            exit 1
        }
        set actual_pin [get_property PACKAGE_PIN $port_obj]
        if {$actual_pin ne $expected_pin} {
            puts "ERROR: $port_name is routed to package pin '$actual_pin', expected '$expected_pin'."
            close_project
            exit 1
        }
        puts "INFO: verified scope output $port_name -> package pin $actual_pin"
    }
} else {
    foreach port_name {scope_tx_bit scope_rx_bit} {
        if {[llength [get_ports -quiet $port_name]] != 0} {
            puts "ERROR: board profile $board_profile must not expose unverified scope port $port_name."
            close_project
            exit 1
        }
    }
}

set setup_paths [get_timing_paths -max_paths 1 -setup]
set hold_paths  [get_timing_paths -max_paths 1 -hold]
set setup_slack 0.0
set hold_slack  0.0
if {[llength $setup_paths] > 0} {
    set setup_slack [get_property SLACK [lindex $setup_paths 0]]
}
if {[llength $hold_paths] > 0} {
    set hold_slack [get_property SLACK [lindex $hold_paths 0]]
}

puts "INFO: $artifact_mode setup slack: $setup_slack ns"
puts "INFO: $artifact_mode hold slack: $hold_slack ns"
if {$setup_slack < 0.0 || $hold_slack < 0.0} {
    puts "ERROR: $artifact_mode timing check failed. See $timing_rpt"
    set existing_bit [file join $out_dir "Ez_QPSK_${artifact_mode}.bit"]
    if {[file isfile $existing_bit]} {
        puts "WARNING: existing published bitstream was left unchanged and is not from this build: $existing_bit"
    }
    close_project
    exit 1
}

file mkdir $out_dir
set run_dir [get_property DIRECTORY [get_runs impl_1]]
set bit_candidates [glob -nocomplain -directory $run_dir *.bit]
if {[llength $bit_candidates] == 0} {
    puts "ERROR: bitstream not found in $run_dir"
    close_project
    exit 1
}

set bit_src [lindex $bit_candidates 0]
set bit_dst [file join $out_dir "Ez_QPSK_${artifact_mode}.bit"]
file copy -force $bit_src $bit_dst
puts "INFO: copied bitstream: $bit_dst"

set ltx_candidates [glob -nocomplain -directory $run_dir *.ltx]
if {[llength $ltx_candidates] > 0} {
    set ltx_src [lindex $ltx_candidates 0]
    set ltx_dst [file join $out_dir "Ez_QPSK_${artifact_mode}.ltx"]
    file copy -force $ltx_src $ltx_dst
    puts "INFO: copied probes: $ltx_dst"
} else {
    puts "WARNING: no .ltx probe file found in $run_dir"
}

file copy -force $timing_rpt [file join $out_dir [file tail $timing_rpt]]
file copy -force $io_rpt [file join $out_dir [file tail $io_rpt]]

if {$export_xsa} {
    set xsa_dir [file join $repo_root "artifacts" "xsa"]
    file mkdir $xsa_dir
    set xsa_path [file join $xsa_dir "Ez_QPSK_${artifact_mode}.xsa"]
    write_hw_platform -fixed -include_bit -force -file $xsa_path
    puts "INFO: exported XSA: $xsa_path"
}

close_project
puts "INFO: $artifact_mode bitstream build completed."
