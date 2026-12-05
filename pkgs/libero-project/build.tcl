# SPDX-FileCopyrightText: 2026 Mika Tammi
# SPDX-License-Identifier: MIT
#
# Headless Libero flow for a mkLiberoProject bundle. Run it from an empty,
# writable directory:
#
#   libero SCRIPT:<bundle>/tcl/build.tcl
#
# The project is created in ./project and the programming files are
# exported to ./export. Everything design specific comes from params.tcl;
# the family script provides export_programming. IP cores and a
# SmartFusion 2 MSS are made before the HDL that instantiates them is read.
#
# With LIBERO_SIMULATE set to presynth, postsynth or postlayout, it runs
# the testbench LIBERO_TESTBENCH, one of params.tcl's testbenches, at that
# stage instead, with the simulator LIBERO_SIMULATOR (its vsim), named
# LIBERO_SIMULATOR_TOOL in Libero's tool profiles. The results stay in
# ./project/simulation, with a VCD of the testbench's own signals if
# LIBERO_SIMULATION_VCD is "testbench", of every signal if it is "all".
# With LIBERO_SIMULATION_GUI set, it only prepares the simulation, and
# writes gui.do there to run it in the simulator's GUI.
#
# With LIBERO_UPDATE_ENVM set, it opens the project an earlier build left
# in ./project instead, puts the bundle's eNVM files into it (UPDATE_ENVM)
# and exports the programming files again, without synthesis or layout.
set bundle [file dirname [file dirname [file normalize [info script]]]]
source [file join $bundle tcl params.tcl]
source [file join $bundle tcl family $project(family_script)]

set project_dir [file join [pwd] project]
set export_dir [file join [pwd] export]
set root "$project(top)::work"
set simulate [expr {[info exists ::env(LIBERO_SIMULATE)] ? $::env(LIBERO_SIMULATE) : ""}]
set tb {}
if {$simulate ne ""} {
    set tb [expr {[info exists ::env(LIBERO_TESTBENCH)] ? $::env(LIBERO_TESTBENCH) : ""}]
    if {$tb ni $testbenches} {
        error "mkLiberoProject: no testbench '$tb'; the design has: $testbenches"
    }
}

proc bundle_files {kind} {
    global bundle files
    set paths {}
    foreach f $files($kind) {
        lappend paths [file join $bundle $f]
    }
    return $paths
}

# Where import_files puts each kind of file inside the project.
proc imported_files {kind} {
    global files project_dir
    set dirs [dict create io_pdc constraint/io fp_pdc constraint/fp sdc constraint]
    set paths {}
    foreach f $files($kind) {
        lappend paths [file join $project_dir [dict get $dirs $kind] [file tail $f]]
    }
    return $paths
}

# The eNVM clients in the configuration file of the MSS's eNVM, as Libero
# writes it: one data storage client per memory file of the bundle's envm
# directory, at its base address (bytes, in decimal: Libero reads 0x100 as
# 0), locked there. With update, as UPDATE_ENVM takes changes: the memory
# files only, the one thing the runner lets change.
proc write_envm_cfg {path {update 0}} {
    global bundle envm_clients
    set f [open $path w]
    foreach client $envm_clients {
        lassign $client name file format base_address words word_size simulation
        if {$update} {
            puts $f "nvm_update_storage_client \\"
            puts $f "    -client_name [list $name] \\"
            puts $f "    -content_type MEMORY_FILE \\"
            puts $f "    -memory_file_format $format \\"
            puts $f "    -memory_file [list [file join $bundle envm $file]]"
            continue
        }
        puts $f "nvm_set_data_storage_client \\"
        puts $f "    -client_name [list $name] \\"
        puts $f "    -number_of_words $words \\"
        puts $f "    -word_size $word_size \\"
        puts $f "    -use_for_simulation $simulation \\"
        puts $f "    -content_type MEMORY_FILE \\"
        puts $f "    -memory_file_format $format \\"
        puts $f "    -memory_file [list [file join $bundle envm $file]] \\"
        puts $f "    -base_address $base_address \\"
        puts $f "    -reprogram 1 \\"
        puts $f "    -use_as_rom 0 \\"
        puts $f "    -lock_address 1"
    }
    close $f
}

proc organize_constraints {tool kinds} {
    global root derived
    set args {}
    foreach kind $kinds {
        foreach f [imported_files $kind] {
            lappend args -file $f
        }
    }
    # Derived timing constraints go wherever the SDC files go.
    if {"sdc" in $kinds} {
        foreach f $derived {
            lappend args -file $f
        }
    }
    if {[llength $args]} {
        organize_tool_files -tool $tool {*}$args -module $root -input_type constraint
    }
}

# gui.do: Libero's do file for the simulator's GUI. It shows the
# testbench's signals and runs for the testbench's time, and $finish, an
# error or a break leave the GUI open.
proc gui_do {dir tb} {
    global testbench
    set in [open [file join $dir run.do]]
    set out [open [file join $dir gui.do] w]
    foreach line [split [read -nonewline $in] \n] {
        if {[string match "vsim *" $line]} {
            puts $out "$line -onfinish stop"
            puts $out "add wave /$testbench($tb,top)/*"
        } elseif {[string match "run *" $line]} {
            puts $out "run $testbench($tb,time)"
        } elseif {![regexp {^(onerror|onbreak|exit)\M} $line]} {
            puts $out $line
        }
    }
    close $in
    close $out
}

# Runs a testbench at a stage. Libero first synthesizes, and places and
# routes, as far as the stage needs.
proc simulate {stage tb} {
    global testbench files root project_dir mss
    set tools [dict create presynth SIM_PRESYNTH postsynth SIM_POSTSYNTH postlayout SIM_POSTLAYOUT]
    if {![dict exists $tools $stage]} {
        error "mkLiberoProject: unknown simulation stage '$stage' (presynth, postsynth or postlayout)"
    }
    set tool [dict get $tools $stage]
    # Libero runs simulators in batch mode when it runs a script, whatever
    # their profile says. For the GUI, it runs the simulation for no time,
    # which compiles and loads the design; gui.do runs it in the GUI.
    set gui [info exists ::env(LIBERO_SIMULATION_GUI)]

    add_profile -name mkLiberoProject -type simulation \
        -tool $::env(LIBERO_SIMULATOR_TOOL) \
        -location $::env(LIBERO_SIMULATOR) \
        -batch TRUE

    # Libero's own VCD always has every signal of the design. Ours, only if
    # asked for, has the testbench's own signals, the design's ports among
    # them, or all. vsim runs it after loading the design: Libero's batch
    # do file leaves out its "included" do files.
    set vsim_options {}
    if {[info exists ::env(LIBERO_SIMULATION_VCD)]} {
        set vcd [file join $project_dir simulation vcd.do]
        file mkdir [file dirname $vcd]
        set f [open $vcd w]
        puts $f "vcd file $testbench($tb,top).vcd"
        if {$::env(LIBERO_SIMULATION_VCD) eq "all"} {
            puts $f "vcd add -r /*"
        } else {
            puts $f "vcd add /$testbench($tb,top)/*"
        }
        close $f
        set vsim_options [list -do [file tail $vcd]]
    }

    # The MSS's simulation model runs a bus functional model of the
    # Cortex-M3, even with the M3 held in reset, and the do file first
    # compiles its script: test.bfm, whose user.bfm calls subsystem_init.
    # Libero appends that procedure to an existing subsystem.bfm (the
    # System Builder writes one), but leaves a new one empty, and the
    # compilation fails. So one exists before Libero runs the simulation.
    if {[llength $mss]} {
        set bfm [file join $project_dir simulation subsystem.bfm]
        if {![file exists $bfm]} {
            file mkdir [file dirname $bfm]
            set f [open $bfm w]
            puts $f "# mkLiberoProject: Libero adds subsystem_init below."
            close $f
        }
    }

    set_modelsim_options \
        -tb_module_name $testbench($tb,top) \
        -tb_top_level_name $testbench($tb,instance) \
        -sim_runtime [expr {$gui ? "0ns" : $testbench($tb,time)}] \
        -dump_vcd 0 \
        -add_vsim_options $vsim_options

    set args {}
    foreach f $files(stimulus,$tb) {
        lappend args -file [file join $project_dir stimulus [file tail $f]]
    }
    organize_tool_files -tool $tool {*}$args -module $root -input_type stimulus
    save_project
    run_tool -name $tool
    if {$gui} {
        gui_do [file join $project_dir simulation] $tb
    }
}

# The eNVM's content of a kept build replaced: UPDATE_ENVM reads the new
# memory files, and the export generates the eNVM's programming data from
# them again.
if {[info exists ::env(LIBERO_UPDATE_ENVM)]} {
    open_project -file [file join $project_dir $project(name).prjx]
    set envm_update [file join $project_dir envm_update.cfg]
    write_envm_cfg $envm_update 1
    run_tool -name UPDATE_ENVM -script $envm_update
    file mkdir $export_dir
    export_programming $project(name) $export_dir $export(formats) $export(components)
    save_project
    return
}

new_project \
    -location $project_dir \
    -name $project(name) \
    -project_description {} \
    -block_mode 0 \
    -hdl $project(hdl) \
    -family $device(family) \
    -die $device(die) \
    -package $device(package) \
    -speed $device(speed) \
    -die_voltage $device(die_voltage) \
    -part_range $device(part_range) \
    -use_enhanced_constraint_flow 1

# IP cores from Libero's catalog, configured and generated into the project
# before the HDL that instantiates them is read. They come from the vault at
# LIBERO_VAULT (the runner's writable copy of libero-megavault), never from
# the network. So does the MSS.
if {[llength $cores] || [llength $mss]} {
    if {![info exists ::env(LIBERO_VAULT)]} {
        error "mkLiberoProject: the design uses IP cores or the MSS, set LIBERO_VAULT to a vault"
    }
    change_vault_location -location $::env(LIBERO_VAULT)
}
foreach core $cores {
    lassign $core vlnv name core_params
    create_and_configure_core -core_vlnv $vlnv -component_name $name -params $core_params
    generate_component -component_name $name
}

# The SmartFusion 2 microcontroller subsystem (MSS) as a component of its
# own, without the System Builder, so that the HDL instantiates it: made
# with its default configuration, then changed instance by instance, as
# Libero's export of an MSS component (export_component_to_tcl) does it.
if {[llength $mss]} {
    lassign $mss mss_name mss_vlnv mss_disabled mss_enabled mss_instances
    create_and_configure_core -core_vlnv $mss_vlnv -component_name $mss_name -params {}
    foreach instance $mss_disabled {
        mss_disable_instance -component_name $mss_name -instance_name $instance
    }
    foreach instance $mss_enabled {
        mss_enable_instance -component_name $mss_name -instance_name $instance
    }
    foreach {instance instance_params} $mss_instances {
        mss_configure_instance -component_name $mss_name -instance_name $instance \
            -params $instance_params
        mss_save_instance_config -component_name $mss_name -instance_name $instance
    }
    if {[llength $envm_clients]} {
        file mkdir $project_dir
        set envm_cfg [file join $project_dir envm.cfg]
        write_envm_cfg $envm_cfg
        mss_configure_envm -component_name $mss_name -cfg_file $envm_cfg
    }
    generate_component -component_name $mss_name
}

foreach f [bundle_files hdl] {
    import_files -hdl_source $f
}
if {$simulate ne ""} {
    foreach f [bundle_files stimulus,$tb] {
        import_files -stimulus $f
    }
}
foreach kind {io_pdc fp_pdc sdc} {
    foreach f [bundle_files $kind] {
        import_files -$kind $f
    }
}

build_design_hierarchy
set_root -module $root

# The cores' clock constraints (CCC outputs, oscillators), which Libero
# derives from the cores' own constraint files, and the MSS's.
set derived {}
if {[llength $cores] || [llength $mss]} {
    derive_constraints_sdc
    set derived [glob -nocomplain -directory [file join $project_dir constraint] *_derived_constraints.sdc]
}

organize_constraints SYNTHESIZE {sdc}
organize_constraints PLACEROUTE {io_pdc fp_pdc sdc}
organize_constraints VERIFYTIMING {sdc}

# The design's settings of the tools (toolParams), before any of them
# runs: configure_tool takes each KEY:VALUE as a -params of its own.
foreach setting $tool_params {
    lassign $setting tool params
    set args {}
    foreach p $params {
        lappend args -params $p
    }
    configure_tool -name $tool {*}$args
}
save_project

if {$simulate ne ""} {
    simulate $simulate $tb
} else {
    foreach tool {SYNTHESIZE PLACEROUTE VERIFYTIMING GENERATEPROGRAMMINGDATA} {
        run_tool -name $tool
    }
    file mkdir $export_dir
    export_programming $project(name) $export_dir $export(formats) $export(components)
}
save_project
