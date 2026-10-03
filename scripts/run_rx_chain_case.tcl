# Common compatibility runner for the retired standalone RX-demod Tcl entries.
# The active RX verification flow is Tool/python/check_rx_chain.py.

proc run_rx_chain_case {case_name} {
    set script_dir [file dirname [file normalize [info script]]]
    set repo_root [file dirname $script_dir]
    set checker [file join $repo_root "Tool" "python" "check_rx_chain.py"]
    if {![file exists $checker]} {
        error "RX chain checker not found: $checker"
    }

    set cmd [list python $checker --tests end2end --fast-fir]
    if {$case_name ne ""} {
        lappend cmd --case $case_name
    }
    puts "INFO: compatibility entry; running active RX regression: $cmd"
    if {[catch {exec {*}$cmd 2>@1} output]} {
        puts stderr $output
        exit 1
    }
    puts $output
    exit 0
}
