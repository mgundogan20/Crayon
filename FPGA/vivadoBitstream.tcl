set script_dir [file dirname [file normalize [info script]]]
set output_dir [file join $script_dir "output"]
set bitstream ""
set output_dir_given 0

for {set i 0} {$i < $argc} {incr i} {
    set option [lindex $argv $i]
    if {$option eq "--output_dir" || $option eq "-output_dir"} {
        incr i
        if {$i >= $argc} {
            error "Missing path after $option"
        }
        set output_dir [lindex $argv $i]
        set output_dir_given 1
        if {[file pathtype $output_dir] eq "relative"} {
            set output_dir [file normalize [file join [pwd] $output_dir]]
        }
    } elseif {$option eq "--bitstream" || $option eq "-bitstream"} {
        incr i
        if {$i >= $argc} {
            error "Missing path after $option"
        }
        set bitstream [lindex $argv $i]
        if {[file pathtype $bitstream] eq "relative"} {
            set bitstream [file normalize [file join [pwd] $bitstream]]
        }
    } elseif {$option eq "--help" || $option eq "-help"} {
        puts "Usage: vivado -mode batch -source FPGA/vivadoBitstream.tcl ?-tclargs --bitstream <path> | --output_dir <path>?"
        exit 0
    } else {
        error "Unknown option: $option"
    }
}

# Hardware Manager commands are auto-loaded on first use, so `info commands` alone misses them
if {![llength [info commands open_hw_manager]] && ![info exists auto_index(open_hw_manager)]} {
    error "Run this script with Vivado Hardware Manager: vivado -mode batch -source FPGA/vivadoBitstream.tcl"
}

proc compare_mtime {a b} {
    set ma [file mtime $a]
    set mb [file mtime $b]
    if {$ma < $mb} {return -1}
    if {$ma > $mb} {return 1}
    return [string compare $a $b]
}

if {$bitstream eq ""} {
    set candidates [glob -nocomplain [file join $output_dir "*.bit"]]
    # No local build: fall back to the prebuilt bitstream committed in FPGA/bitstream/
    if {[llength $candidates] == 0 && !$output_dir_given} {
        set prebuilt [file join $script_dir "bitstream" "top.bit"]
        if {[file exists $prebuilt]} {
            puts "No build in $output_dir; using the prebuilt bitstream (see FPGA/bitstream/BUILD_INFO.txt)"
            set candidates [list $prebuilt]
        }
    }
    if {[llength $candidates] == 0} {
        error "No .bit file found in $output_dir; run vivadoSynth.tcl first"
    }
    set candidates [lsort -decreasing -command compare_mtime $candidates]
    set bitstream [lindex $candidates 0]
}

if {![file exists $bitstream]} {
    error "Bitstream file not found: $bitstream"
}

puts "Programming bitstream: $bitstream"
open_hw_manager
connect_hw_server -allow_non_jtag
open_hw_target

set target_device ""
foreach device [get_hw_devices] {
    set device_part [get_property PART $device]
    if {[string match "*xc7a100t*" $device_part]} {
        set target_device $device
        break
    }
}
if {$target_device eq ""} {
    error "No xc7a100t device found on the JTAG chain"
}

current_hw_device $target_device
refresh_hw_device -update_hw_probes false $target_device
set_property PROGRAM.FILE $bitstream $target_device
program_hw_devices $target_device
refresh_hw_device $target_device
puts "Programmed [get_property PART $target_device]"
