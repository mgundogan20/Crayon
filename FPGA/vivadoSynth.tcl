set script_dir [file dirname [file normalize [info script]]]
set part "xc7a100tcsg324-1"
set output_dir [file join $script_dir "output"]
# Core clock and UART baud; empty = the defaults in top.v (CLK_HZ, BAUD)
set clk_hz ""
set baud ""

for {set i 0} {$i < $argc} {incr i} {
    set option [lindex $argv $i]
    if {$option eq "--output_dir" || $option eq "-output_dir"} {
        incr i
        if {$i >= $argc} {
            error "Missing path after $option"
        }
        set output_dir [lindex $argv $i]
        if {[file pathtype $output_dir] eq "relative"} {
            set output_dir [file normalize [file join [pwd] $output_dir]]
        }
    } elseif {$option eq "--clk_hz" || $option eq "-clk_hz"} {
        incr i
        if {$i >= $argc} {
            error "Missing frequency after $option"
        }
        set clk_hz [lindex $argv $i]
    } elseif {$option eq "--baud" || $option eq "-baud"} {
        incr i
        if {$i >= $argc} {
            error "Missing baud rate after $option"
        }
        set baud [lindex $argv $i]
    } elseif {$option eq "--help" || $option eq "-help"} {
        puts "Usage: vivado -mode batch -source FPGA/vivadoSynth.tcl ?-tclargs ?--output_dir <path>? ?--clk_hz <Hz>? ?--baud <rate>??"
        puts "  --clk_hz, --baud  override top.v's CLK_HZ and BAUD (CLK_HZ / BAUD must be a whole number)"
        exit 0
    } else {
        error "Unknown option: $option"
    }
}

# Accept auto-loaded commands too: `info commands` alone misses them until first use
if {![llength [info commands synth_design]] && ![info exists auto_index(synth_design)]} {
    error "Run this script with Vivado: vivado -mode batch -source FPGA/vivadoSynth.tcl"
}

set source_dir [file join $script_dir "FPGA.srcs" "sources_1" "new"]
# The RTL file list is shared with the Verilator runners and FPGA.xpr: FPGA/rtl_files.txt
set source_names {}
set list_file [open [file join $script_dir "rtl_files.txt"] r]
foreach line [split [read $list_file] "\n"] {
    set line [string trim $line]
    if {$line ne "" && [string index $line 0] ne "#"} {
        lappend source_names $line
    }
}
close $list_file
set sources {}
foreach name $source_names {
    set path [file join $source_dir $name]
    if {![file exists $path]} {
        error "Required RTL source not found: $path"
    }
    lappend sources $path
}

set constraints [file join $script_dir "FPGA.srcs" "constrs_1" "new" "constraints_nexys.xdc"]
if {![file exists $constraints]} {
    error "Constraint file not found: $constraints"
}

file mkdir $output_dir
set bitstream [file join $output_dir "top.bit"]

puts "Target part: $part"
puts "Output directory: $output_dir"
foreach source $sources {
    read_verilog $source
}
read_xdc $constraints

# Options shared with the netlist regression check (testcases/run_netlist_replay.ps1); see the file
source [file join $script_dir "synth_options.tcl"]
set generics {}
if {$clk_hz ne ""} { lappend generics "CLK_HZ=$clk_hz" }
if {$baud ne ""} { lappend generics "BAUD=$baud" }
if {$clk_hz ne "" && $baud ne "" && $clk_hz % $baud != 0} {
    error "CLK_HZ ($clk_hz) must be a whole multiple of BAUD ($baud) for uart_rx/uart_tx"
}
# Recorded for bitstream_info.py publish
set params_file [open [file join $output_dir "build_params.txt"] w]
puts $params_file "clk_hz=$clk_hz"
puts $params_file "baud=$baud"
close $params_file
puts "Synthesis options: $synth_options; generics: $generics"
if {[llength $generics]} {
    synth_design -top top -part $part {*}$synth_options -generic $generics
} else {
    synth_design -top top -part $part {*}$synth_options
}
report_timing_summary -file [file join $output_dir "post_synth_timing.rpt"] -report_unconstrained -max_paths 10
report_power -file [file join $output_dir "post_synth_power.rpt"]
report_utilization -file [file join $output_dir "post_synth_utilization.rpt"]

opt_design
place_design
# The device is nearly full (DSPs ~97%), so spend extra effort on timing closure
phys_opt_design
route_design
phys_opt_design
write_checkpoint -force [file join $output_dir "top_routed.dcp"]
report_timing_summary -file [file join $output_dir "post_impl_timing.rpt"] -report_unconstrained -max_paths 10
report_power -file [file join $output_dir "post_impl_power.rpt"]
report_utilization -file [file join $output_dir "post_impl_utilization.rpt"]
report_utilization -hierarchical -hierarchical_depth 4 -file [file join $output_dir "post_impl_utilization_hier.rpt"]
write_bitstream -force $bitstream

puts "Bitstream written to: $bitstream"
