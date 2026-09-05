# Rebuild the RX DDS and FIR IP from their checked-in/reproducible definitions.
# Target: Vivado 2020.2, xc7z020clg400-2.

set script_dir [file dirname [file normalize [info script]]]
set root_dir   [file normalize [file join $script_dir ..]]
set ip_dir     [file join $root_dir IP generated]
set build_dir  [file join $ip_dir .rx_dsp_ip_build]
set decim_coe  [file normalize [file join $root_dir IP coeff rx_decim_100m_to_10m.coe]]
set rrc_coe    [file normalize [file join $root_dir IP coeff rx_rrc_beta050_5sps.coe]]
set part_name  xc7z020clg400-2

foreach required_file [list $decim_coe $rrc_coe] {
    if {![file isfile $required_file]} {
        error "Required RX coefficient file is missing: $required_file. Run Tool/python/gen_rx_assets.py first."
    }
}

file mkdir $ip_dir

# The project is disposable.  Removing only these named IP outputs makes every
# run independent of GUI state and prevents stale properties from surviving.
foreach module_name {qpsk_rx_dds qpsk_rx_decim_fir qpsk_rx_rrc_fir} {
    set module_dir [file join $ip_dir $module_name]
    set module_xci [file join $ip_dir ${module_name}.xci]
    if {[file exists $module_dir] || [file exists $module_xci]} {
        puts "INFO: Removing existing $module_name so its configuration is rebuilt."
        file delete -force $module_dir $module_xci
    }
}
if {[file exists $build_dir]} {
    file delete -force $build_dir
}

create_project -force rx_dsp_ip_build $build_dir -part $part_name
set_property target_language Verilog [current_project]

proc finish_ip {ip_name} {
    set ip_object [get_ips $ip_name]
    if {[llength $ip_object] != 1} {
        error "Expected one IP named $ip_name, found [llength $ip_object]."
    }
    generate_target all $ip_object
    set ip_file [get_property IP_FILE $ip_object]
    export_ip_user_files -of_objects [get_files $ip_file] -no_script -sync -force
    puts ""
    puts "===== $ip_name ====="
    puts "IP_FILE: $ip_file"
    report_property -all $ip_object
}

proc configure_ip {ip_name properties} {
    set ip_object [get_ips $ip_name]
    if {[llength $ip_object] != 1} {
        error "Expected one IP named $ip_name, found [llength $ip_object]."
    }
    # Several DDS/FIR parameters are only enabled after a preceding mode
    # selection.  Set the requested properties in their listed order rather
    # than asking Vivado to resolve all dependent GUI controls atomically.
    foreach {property value} $properties {
        set_property $property $value $ip_object
    }
    finish_ip $ip_name
}

proc configure_fir_ip {ip_name properties coe_file} {
    set ip_object [get_ips $ip_name]
    if {[llength $ip_object] != 1} {
        error "Expected one IP named $ip_name, found [llength $ip_object]."
    }
    foreach {property value} $properties {
        set_property $property $value $ip_object
    }
    # FIR Compiler validates selecting a COE source together with its path.
    # These dependent values must therefore be applied in one transaction.
    set_property -dict [list \
        CONFIG.CoefficientSource {COE_File} \
        CONFIG.Coefficient_File $coe_file] $ip_object
    # FIR Compiler stores COE entries as integer codes.  Their Q1.17 binary
    # point is the fixed interface contract in RX_CHAIN_SPEC.md, not a GUI
    # property (the latter is disabled when CoefficientSource is COE_File).
    finish_ip $ip_name
}

# DDS Compiler 6.0: direct 16-bit AXI-stream LUT-phase input and signed Q1.15
# sin/cos.  The wrapper retains the 32-bit external accumulator and supplies
# its MSB slice s_phase[31:16]; Vivado 2020.2 limits direct LUT phase input to
# 16 bits.  SIN_COS_LUT_only prevents a PINC/configuration stream from replacing
# this direct phase input stream.
create_ip -name dds_compiler -vendor xilinx.com -library ip -version 6.0 \
    -module_name qpsk_rx_dds -dir $ip_dir
configure_ip qpsk_rx_dds [list \
    CONFIG.PartsPresent {SIN_COS_LUT_only} \
    CONFIG.Phase_Width {16} \
    CONFIG.Output_Selection {Sine_and_Cosine} \
    CONFIG.Output_Width {16} \
    CONFIG.Latency_Configuration {Auto}]

# FIR Compiler 7.2: one real component per instance; the RTL instantiates an
# identical I and Q pair.  Full precision preserves the IP's actual binary
# point for the P3 fact-fill task.
create_ip -name fir_compiler -vendor xilinx.com -library ip -version 7.2 \
    -module_name qpsk_rx_decim_fir -dir $ip_dir
configure_fir_ip qpsk_rx_decim_fir [list \
    CONFIG.Filter_Type {Decimation} \
    CONFIG.Decimation_Rate {10} \
    CONFIG.Clock_Frequency {100.0} \
    CONFIG.Sample_Frequency {100.0} \
    CONFIG.Data_Width {18} \
    CONFIG.Data_Fractional_Bits {0} \
    CONFIG.Coefficient_Width {18} \
    CONFIG.Output_Rounding_Mode {Full_Precision}] $decim_coe

create_ip -name fir_compiler -vendor xilinx.com -library ip -version 7.2 \
    -module_name qpsk_rx_rrc_fir -dir $ip_dir
configure_fir_ip qpsk_rx_rrc_fir [list \
    CONFIG.Filter_Type {Single_Rate} \
    CONFIG.Clock_Frequency {100.0} \
    CONFIG.Sample_Frequency {10.0} \
    CONFIG.Data_Width {20} \
    CONFIG.Data_Fractional_Bits {0} \
    CONFIG.Coefficient_Width {18} \
    CONFIG.Output_Rounding_Mode {Full_Precision}] $rrc_coe

puts ""
puts "RX DSP IP generation completed. Output directory: $ip_dir"
close_project
