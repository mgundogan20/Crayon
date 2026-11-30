# synth_design options shared by vivadoSynth.tcl (the bitstream) and
# testcases/synth_traversal_netlist.tcl (the netlist regression check), so the check always tests
# what the build produces.
#
# -flatten_hierarchy none: Vivado's optimizations across module boundaries miscompiled the traversal
# engine (Vivado 2024.1 and 2024.2): with the default (rebuilt), parts of the box and triangle paths
# were merged with the units they feed, and some values reached them a clock out of step (wrong
# entry distances and barycentrics, ~30% of primary hits lost on the board) while every RTL
# simulation passed. Keeping the hierarchy as written gives a netlist that matches the RTL; check it
# with testcases/run_netlist_replay.ps1 after changing the traversal engine or these options.
set synth_options {-flatten_hierarchy none}
