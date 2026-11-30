# Synthesizes rt_traversal on its own, with the synthesis options of the real build
# (FPGA/synth_options.tcl), and writes a functional-simulation netlist for trav_replay_tb.sv.
# Used by run_netlist_replay.ps1; not part of the bitstream build.
#   vivado -mode batch -source FPGA/testcases/synth_traversal_netlist.tcl -tclargs <out.v>
set out_v [lindex $argv 0]
set testcases_dir [file dirname [file normalize [info script]]]
set fpga_dir [file dirname $testcases_dir]
source [file join $fpga_dir "synth_options.tcl"]

set list_file [open [file join $fpga_dir "rtl_files.txt"] r]
foreach line [split [read $list_file] "\n"] {
    set line [string trim $line]
    if {$line eq "" || [string index $line 0] eq "#"} continue
    if {$line in {top.v system/uart_rx.v system/uart_tx.v}} continue
    read_verilog [file join $fpga_dir "FPGA.srcs" "sources_1" "new" $line]
}
close $list_file

# rt_traversal as rt_core instantiates it (NS = ray_slots, NAW = max_tree_depth, TAW = clog2(max_tri_count))
synth_design -top rt_traversal -part xc7a100tcsg324-1 -mode out_of_context \
    -generic NS=32 -generic SW=5 -generic NAW=12 -generic TAW=11 {*}$synth_options
opt_design
# Submodules get a prefix so the netlist cannot clash with RTL module names
rename_ref -prefix_all trv_
write_verilog -force -mode funcsim $out_v
puts "Netlist written to: $out_v"
