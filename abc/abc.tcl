#############################################################################
# abc.tcl - run simulation/synthesis through .abc file(s)
#
# Copyright (c) 2018-2026 Accemic Technologies GmbH
#
# Usage:
#   vivado -mode tcl -source abc.tcl -tclargs [OPTIONS] -tclargs [FILES ...]
#
# Options:
#   -new                  Create a new vivado project, instead of reusing the existing one.
#   -sim                  Run simulation.
#   -synth                Run synthesis.
#   -netlist              Run synthesis and export netlist.
#   -impl                 Run implementation.
#   -bitgen               Generate bitfile.
#   -root=<CUSTOM-ROOT>   Custom root dir for @DIR resolution. Defaults to git root. Required if no git is used.
#
# By default, FPGA 'xczu19eg-ffvb1517' is chosen as project part.
#   -11eg        Use xczu11eg-ffvb1517 instead.
#   -7ev         Use xczu7ev-ffvc1156-2-i
#   -7ev1517     Use xczu7ev-ffvf1517-1-e
#   -xc7         Use xc7v585tffg1761 instead.
#############################################################################

# The .abc language (import, constraints, read_sv, ...) lives next to this
# file; _abc_dryrun.tcl sources the same file to dry-run tasks without Vivado.
source -notrace [file join [file dirname [file normalize [info script]]] _abc_lang.tcl]

puts "abc Version: $version"
puts "#####################"

# Disable WebTalk by default for this user when running through abc-flow.
# This is best-effort because some license/device combinations can override it.
catch {config_webtalk -user off -quiet}

set argv_user {}
set idx [lsearch $argv --]
if { $idx >= 0 } {
	set argv_user [lrange $argv [expr {$idx+1}] end]
	set argv [lrange $argv 0 [expr {$idx-1}]]
}

abc::parse_args argv
set custom_root	""; abc::extract_opt argv -root custom_root

set tasks {}
foreach arg $argv {
	if { [file isfile "$arg"] } {
		lappend tasks $arg
	} elseif { [file isfile "$arg.abc"] } {
		lappend tasks $arg
	} elseif { [file isdirectory $arg] } {
		set dirs "$arg"
		while {[llength $dirs]} {
			set dir [lindex $dirs 0]
			set dirs [lreplace $dirs 0 0 {*}[glob -nocomplain -directory $dir -types d *]]
			if { [lsearch -exact [file split $dir] test] >= 0 } {
				foreach proj [glob -nocomplain -directory $dir -types f *.abc] {
					lappend tasks [file rootname $proj]
				}
			}
		}
	} else {
		puts "Error: File or directory not found '$arg'"
		exit 1
	}
}
puts "\n[string repeat = 78]\nTask List:\n [join $tasks "\n "]\n"


if {[info exists custom_root] && $custom_root ne ""} {
	set root [file normalize $custom_root]
	set root_reason "reason: -root= override"
} else {
	if {[catch {set root [exec git rev-parse --show-toplevel]}]} {
		puts "Error: Not in a Git repository. Please use the -root=<DIR> flag to specify the root directory."
		exit 1
	}
	set root_reason "reason: git rev-parse --show-toplevel"
}
puts "abc: using root $root ($root_reason)"

foreach task $tasks {
	puts -nonewline "\n[string repeat {#} 78]\n# Running $task"
	if { $abc::do_sim } { puts -nonewline " -sim" }
	if { $new         } { puts -nonewline " -new" }
	if { $do_11eg     } { puts -nonewline " -11eg" }
	if { $do_7ev      } { puts -nonewline " -7ev" }
	if { $do_7ev1517  } { puts -nonewline " -7ev1517" }
	if { $do_xc7      } { puts -nonewline " -xc7" }
	puts ""

	set top [file tail $task]
	set dir [abc::project_dir $task]
	set xpr [file join $dir $top.xpr]

	# Rebuild exisiting project or create a new one
	if { !$new && [file isfile "$xpr"] } {
		# Strip existing project of all sources BUT:
		#	- *managed* constraints, and
		#	- waveforms.
		open_project "$xpr"
		remove_files -quiet [get_files -filter {FILE_TYPE != {XDC} && FILE_TYPE != {Waveform Configuration File}}]
	} else {
		if { $do_11eg } {
			create_project -force -part xczu11eg-ffvb1517-1-e $top $dir
		} elseif { $do_7ev } {
			create_project -force -part xczu7ev-ffvc1156-2-i $top $dir
		} elseif { $do_7ev1517 } {
			create_project -force -part xczu7ev-ffvf1517-1-e $top $dir
		} elseif { $do_xc7 } {
			create_project -force -part xc7v585tffg1761-1 $top $dir
		} else {
			create_project -force -part xczu19eg-ffvb1517-1-e $top $dir
		}
		set target_xdc [file join $dir target.xdc]
		close [open $target_xdc w]
		add_files -fileset [current_fileset -constrset] $target_xdc
		set_property target_constrs_file $target_xdc [current_fileset -constrset]
	}

	abc::reset $root $dir $root_reason

	set TIME_start [clock seconds]
	import $task
	set TIME_taken [expr [clock seconds] - $TIME_start]
	puts "\n[string repeat {#} 78]\n# Finished $task in $TIME_taken seconds"
	puts "\n[string repeat {#} 78]\n"

	if { $gui } {
		set_property -name {xsim.simulate.log_all_signals} -value {true} -objects [current_fileset -simset]
		start_gui
		return
	}

	close_project
}

dump_errors

quit
