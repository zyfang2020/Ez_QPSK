# Add the complete RX chain and its generated IP to an open Vivado project.
# The caller must open/create the project and provide the repository root.

proc qpsk_sanitize_closed_xpr {xpr_path} {
    set xpr_path [file normalize $xpr_path]
    if {![file isfile $xpr_path]} {
        error "project not found: $xpr_path"
    }

    # Vivado aborts open_project before Tcl can call remove_files when an old
    # XPR names missing RX sources/IP. Remove only this explicit retired set.
    set retired_paths [list \
        "IP/qpsk_rx_rrc_fir/qpsk_rx_rrc_fir.xci" \
        "IP/qpsk_rx_dds_compiler/qpsk_rx_dds_compiler.xci" \
        "RTL/modem/qpsk_rx_ddc.v" \
        "RTL/modem/qpsk_rx_rrc_filter.v" \
        "RTL/modem/qpsk_rx_fixed_demod.v" \
        "Constraints/pl_comm_top_io_ax7020_j11_debug.xdc" \
        "Sim/tb_qpsk_rx_rrc_filter.v" \
        "Sim/tb_qpsk_rx_dds_compiler.v" \
    ]

    set stream [open $xpr_path r]
    fconfigure $stream -encoding utf-8 -translation lf
    set text [read $stream]
    close $stream

    set output_lines {}
    set removed_paths {}
    set skipping_file 0
    foreach line [split $text "\n"] {
        if {!$skipping_file} {
            set matched_path ""
            foreach retired_path $retired_paths {
                set marker "<File Path=\"\$PPRDIR/$retired_path\">"
                if {[string first $marker $line] >= 0} {
                    set matched_path $retired_path
                    break
                }
            }
            if {$matched_path ne ""} {
                set skipping_file 1
                lappend removed_paths $matched_path
            } else {
                lappend output_lines $line
            }
        } elseif {[string first "</File>" $line] >= 0} {
            set skipping_file 0
        }
    }
    if {$skipping_file} {
        error "malformed XPR while removing retired RX file entries: $xpr_path"
    }
    if {[llength $removed_paths] == 0} {
        return
    }

    set repo_root [file dirname $xpr_path]
    set backup_dir [file join $repo_root "artifacts" "i_series_xpr_backup"]
    set backup_path [file join $backup_dir [file tail $xpr_path]]
    file mkdir $backup_dir
    if {![file exists $backup_path]} {
        file copy $xpr_path $backup_path
        puts "INFO: backed up pre-I-series XPR to $backup_path"
    }

    set temp_path "${xpr_path}.rx_i3_tmp"
    set stream [open $temp_path w]
    fconfigure $stream -encoding utf-8 -translation lf
    puts -nonewline $stream [join $output_lines "\n"]
    close $stream
    file rename -force $temp_path $xpr_path
    puts "INFO: removed retired RX XPR entries: [join $removed_paths {, }]"
}

proc qpsk_project_file_objects {fileset_name file_path} {
    set fs [get_filesets $fileset_name]
    set normalized [file normalize $file_path]
    set objects [get_files -quiet -of_objects $fs [list $normalized]]
    if {[llength $objects] == 0} {
        set objects [get_files -quiet -of_objects $fs [list "*[file tail $normalized]"]]
    }
    return $objects
}

proc qpsk_require_project_file {file_path label} {
    if {![file isfile $file_path]} {
        error "$label not found: $file_path"
    }
}

proc qpsk_add_file_if_missing {fileset_name file_path} {
    set file_path [file normalize $file_path]
    if {[llength [qpsk_project_file_objects $fileset_name $file_path]] == 0} {
        add_files -norecurse -fileset $fileset_name $file_path
    }
}

proc qpsk_remove_project_file_by_tail {fileset_name tail_name} {
    set fs [get_filesets $fileset_name]
    foreach file_obj [get_files -quiet -of_objects $fs [list "*$tail_name"]] {
        puts "INFO: removing legacy project source: [get_property NAME $file_obj]"
        remove_files $file_obj
    }
}

proc qpsk_remove_stale_ip_path {fileset_name expected_path} {
    set fs [get_filesets $fileset_name]
    set expected_path [file normalize $expected_path]
    set tail_name [file tail $expected_path]
    foreach file_obj [get_files -quiet -of_objects $fs [list "*$tail_name"]] {
        set current_path [file normalize [get_property NAME $file_obj]]
        if {![string equal -nocase $current_path $expected_path]} {
            puts "INFO: removing stale IP reference: $current_path"
            remove_files $file_obj
        }
    }
}

proc qpsk_remove_legacy_rx_debug_constraint {repo_root} {
    if {[llength [get_filesets -quiet constrs_1]] == 0} {
        return
    }
    set legacy_xdc [file join $repo_root "Constraints" "pl_comm_top_io_ax7020_j11_debug.xdc"]
    foreach file_obj [qpsk_project_file_objects constrs_1 $legacy_xdc] {
        puts "INFO: removing legacy RX J11 constraint: [get_property NAME $file_obj]"
        remove_files $file_obj
    }
}

proc qpsk_add_rx_chain_sources {repo_root} {
    if {[llength [get_filesets -quiet sources_1]] == 0} {
        error "fileset sources_1 not found"
    }

    foreach legacy_tail {
        qpsk_rx_fixed_demod.v
        qpsk_rx_ddc.v
        qpsk_rx_dds_compiler.xci
    } {
        qpsk_remove_project_file_by_tail sources_1 $legacy_tail
    }

    set rtl_files [list \
        [file join $repo_root "RTL" "modem" "rx_adc_frontend.v"] \
        [file join $repo_root "RTL" "modem" "rx_dds_wrapper.v"] \
        [file join $repo_root "RTL" "modem" "rx_ddc.v"] \
        [file join $repo_root "RTL" "modem" "rx_decim_fir.v"] \
        [file join $repo_root "RTL" "modem" "rx_rrc_filter.v"] \
        [file join $repo_root "RTL" "modem" "rx_agc.v"] \
        [file join $repo_root "RTL" "modem" "rx_farrow_interp.v"] \
        [file join $repo_root "RTL" "modem" "rx_timing_gardner.v"] \
        [file join $repo_root "RTL" "modem" "rx_carrier_recovery.v"] \
        [file join $repo_root "RTL" "modem" "rx_qpsk_slicer.v"] \
        [file join $repo_root "RTL" "modem" "rx_sync_resolver.v"] \
        [file join $repo_root "RTL" "modem" "rx_ber_spi.v"] \
        [file join $repo_root "RTL" "modem" "rx_web_monitor.v"] \
        [file join $repo_root "RTL" "modem" "rx_acquisition_manager.v"] \
        [file join $repo_root "RTL" "modem" "qpsk_rx_demod.v"] \
        [file join $repo_root "RTL" "source" "tx_sine_dds.v"] \
        [file join $repo_root "RTL" "top" "pl_ctrl_axi_lite.v"] \
    ]

    set ip_files [list \
        [file join $repo_root "IP" "generated" "qpsk_rx_dds" "qpsk_rx_dds.xci"] \
        [file join $repo_root "IP" "generated" "qpsk_rx_decim_fir" "qpsk_rx_decim_fir.xci"] \
        [file join $repo_root "IP" "generated" "qpsk_rx_rrc_fir" "qpsk_rx_rrc_fir.xci"] \
    ]

    foreach file_path $rtl_files {
        qpsk_require_project_file $file_path "RX RTL source"
        qpsk_add_file_if_missing sources_1 $file_path
    }
    foreach file_path $ip_files {
        qpsk_require_project_file $file_path "generated RX IP; run scripts/create_rx_dsp_ips.tcl"
        qpsk_remove_stale_ip_path sources_1 $file_path
        qpsk_add_file_if_missing sources_1 $file_path
        # pl_comm_top_fixed_cfg is a BD module reference. Vivado 2020.2 does
        # not allow OOC sub-designs below a module reference, so synthesize
        # these generated cores in context with the wrapper hierarchy.
        set ip_file_objs [qpsk_project_file_objects sources_1 $file_path]
        set_property GENERATE_SYNTH_CHECKPOINT 0 $ip_file_objs
    }

    update_compile_order -fileset sources_1
    puts "INFO: current RX chain RTL and generated IP are present in sources_1."
}
