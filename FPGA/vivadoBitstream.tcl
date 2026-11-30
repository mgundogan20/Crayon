set script_dir [file dirname [file normalize [info script]]]
set output_dir [file join $script_dir "output"]
set bitstream ""
set output_dir_given 0
set flash 0
# QSPI flash on the Nexys A7-100T / Nexys 4 DDR (16 MB). Override with --flash_part if your board revision differs.
set flash_part "s25fl128sxxxxxx0-spi-x1_x2_x4"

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
    } elseif {$option eq "--flash" || $option eq "-flash"} {
        set flash 1
    } elseif {$option eq "--flash_part" || $option eq "-flash_part"} {
        incr i
        if {$i >= $argc} {
            error "Missing part name after $option"
        }
        set flash_part [lindex $argv $i]
    } elseif {$option eq "--help" || $option eq "-help"} {
        puts "Usage: vivado -mode batch -source FPGA/vivadoBitstream.tcl ?-tclargs --bitstream <path> | --output_dir <path>? ?--flash ?--flash_part <part>??"
        puts "  --flash  write the bitstream to the board's QSPI flash so it loads at every power-up (set jumper JP1 to QSPI)"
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

if {!$flash} {
    set_property PROGRAM.FILE $bitstream $target_device
    program_hw_devices $target_device
    refresh_hw_device $target_device
    puts "Programmed [get_property PART $target_device] (until power-off; add -tclargs --flash to keep it)"
    return
}

# Persistent programming: convert the .bit to a flash image and write it to the QSPI flash.
# The FPGA loads it from flash at every power-up when jumper JP1 (MODE) is set to QSPI.
set cfgmem_part [lindex [get_cfgmem_parts $flash_part] 0]
if {$cfgmem_part eq ""} {
    error "Flash part $flash_part not known to this Vivado; pass the right one with --flash_part (see get_cfgmem_parts *128*)"
}
set flash_dir [file join $script_dir "output"]
file mkdir $flash_dir
set flash_image [file join $flash_dir "[file rootname [file tail $bitstream]]_flash.bin"]
write_cfgmem -force -format bin -interface SPIx4 -size 16 -loadbit "up 0x00000000 $bitstream" -file $flash_image
puts "Flash image written to: $flash_image"

create_hw_cfgmem -hw_device $target_device $cfgmem_part
set cfgmem [get_property PROGRAM.HW_CFGMEM $target_device]
set_property PROGRAM.ADDRESS_RANGE {use_file} $cfgmem
set_property PROGRAM.FILES [list $flash_image] $cfgmem
set_property PROGRAM.PRM_FILE {} $cfgmem
set_property PROGRAM.UNUSED_PIN_TERMINATION {pull-none} $cfgmem
set_property PROGRAM.BLANK_CHECK 0 $cfgmem
set_property PROGRAM.ERASE 1 $cfgmem
set_property PROGRAM.CFG_PROGRAM 1 $cfgmem
set_property PROGRAM.VERIFY 1 $cfgmem
set_property PROGRAM.CHECKSUM 0 $cfgmem

# The flash is reached through a small bridge design that Vivado loads into the FPGA first
if {![string equal [get_property PROGRAM.HW_CFGMEM_TYPE $target_device] [get_property MEM_TYPE [get_property CFGMEM_PART $cfgmem]]]} {
    set_property PROGRAM.BITFILE [get_property PROGRAM.HW_CFGMEM_BITFILE $target_device] $target_device
    program_hw_devices $target_device
}
puts "Erasing, writing and verifying flash (takes a minute or two)..."
program_hw_cfgmem -hw_cfgmem $cfgmem

# Reboot the FPGA so it loads the new design from flash now, replacing the bridge
boot_hw_device $target_device
refresh_hw_device $target_device
puts "Flashed $flash_part; [get_property PART $target_device] now loads $bitstream at every power-up (JP1 must be on QSPI)"
