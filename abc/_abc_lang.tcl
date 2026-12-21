#############################################################################
# _abc_lang.tcl - the .abc language
#
# Copyright (c) 2018-2026 Accemic Technologies GmbH
#
# The commands .abc files are written in (import, resolve, constraints,
# read_sv, read_sim, simulate, build) and the variables they may read.
#
# Sourced by abc.tcl inside Vivado, and by _abc_dryrun.tcl in a plain tclsh,
# which replaces the Vivado commands these procs call (read_verilog,
# add_files, read_xdc, ...) by recording stubs. Both therefore interpret an
# .abc file with the same code.
#############################################################################

set version 0.2.0  ;# keep in step with CHANGELOG.md and the release tag

namespace eval abc {
	namespace export resolve import constraints read_sv read_sim simulate synthesize dump_errors

	variable anchor ""
	variable anchor_reason ""
	variable at_origin {}
	variable proj_dir ""
	variable seen_srcs {}

	variable do_sim			0
	variable the_build		{}
	variable do_netlist		0
	variable do_bitgen		0
	variable custom_root	""
	variable all_errors		{}

	proc extract_flag {lst flag action} {
		upvar $lst l
		while { [set idx [lsearch $l $flag]] >= 0 } {
			set l [lreplace $l $idx $idx]
			uplevel $action
		}
	}

	proc extract_opt {lst option_prefix varname} {
		upvar $lst l
		upvar $varname var
		set pattern "${option_prefix}="
		foreach item $l {
			if {[string match "${pattern}*" $item]} {
				# Ensure there is a value after the '='
				if {[string length $item] == [string length $pattern]} {
					error "Option $option_prefix requires a value after '='."
				}
				set var [string range $item [string length $pattern] end]
				set l [lreplace $l [lsearch $l $item] [lsearch $l $item]]
				return
			} elseif {[string match "${option_prefix}" $item]} {
				error "Option $option_prefix requires an '=' followed by a value."
			}
		}
	}

	#------------------------------------------------------------------------
	# Removes the abc flags from the list in variable `argv` and applies them:
	# the mode flags to the abc:: variables below, the project and part flags
	# to the globals ::new ::gui ::do_11eg ::do_7ev ::do_7ev1517 ::do_xc7,
	# which .abc files may read as well.
	proc parse_args {argv} {
		upvar $argv args
		foreach flag {new gui do_11eg do_7ev do_7ev1517 do_xc7} { set ::$flag 0 }
		extract_flag args -sim		{ set abc::do_sim 1 }
		extract_flag args -synth	{ set abc::the_build synthesis }
		extract_flag args -netlist	{ set abc::the_build synthesis; set abc::do_netlist 1 }
		extract_flag args -impl		{ set abc::the_build implementation }
		extract_flag args -bitgen	{ set abc::the_build implementation; set abc::do_bitgen 1 }
		extract_flag args -new		{ set ::new 1 }
		extract_flag args -gui		{ set ::gui 1 }
		extract_flag args -11eg		{ set ::do_11eg 1 }
		extract_flag args -7ev		{ set ::do_7ev 1 }
		extract_flag args -7ev1517	{ set ::do_7ev1517 1 }
		extract_flag args -xc7		{ set ::do_xc7 1 }
	}

	proc reset {_anchor _proj_dir {_anchor_reason ""}} {
		variable anchor
		variable anchor_reason
		variable at_origin
		variable seen_srcs
		variable proj_dir
		set anchor $_anchor
		set anchor_reason $_anchor_reason
		set at_origin {}
		set proj_dir $_proj_dir
		set seen_srcs {}
	}

	#------------------------------------------------------------------------
	# The Vivado project directory of a task: <task name>.vivado in the
	# current directory.
	proc project_dir {task} {
		return [file normalize "[file tail $task].vivado"]
	}

	#------------------------------------------------------------------------
	# Tries to determine the number of processors
	proc get_number_of_processors {} {
		global tcl_platform
		set cores {}
		switch $tcl_platform(os) {
			Linux {
				if {![catch {open /proc/cpuinfo} fd]} {
					set cores [regexp -all -line {^processor\s:} [read $fd]]
					close $fd
				}
			}
			Windows {
				global env
				set cores $env(NUMBER_OF_PROCESSORS)
			}
		}
		return [expr {$cores > 0? $cores : 1}]
	}
	variable jobs [expr {max(1,int(.8*[get_number_of_processors]))}]

	#------------------------------------------------------------------------
	# Appends all `args` to the list `lst` that have not been in the list
	# before and returns a list of the actually added elements.
	proc lappend_unique {lst args} {
		upvar $lst l
		set beg [llength $l]
		foreach arg $args {
			if {[lsearch $l $arg] < 0} { lappend l $arg }
		}
		return [lrange $l $beg end]
	}

	#------------------------------------------------------------------------
	# Resolves the passed list of paths to absolute representations relative
	# to the current working directory. Also:
	#	- A path starting with '@' is anchored at path in `anchor`.
	#	- A path of ':' removes the preceding path from the list and uses it
	#	  as a prefix for all subsequent ones.
	proc resolve {args} {
		variable anchor
		variable at_origin

		set deps {}
		set prefix ""
		foreach dep $args {
			if { $dep == ":" } {
				set prefix [lindex $deps end]
				set deps [lrange $deps 0 end-1]
			} else {
				set orig $dep
				set pre $prefix
				if { [string first @ $dep] == 0 } {
					set pre $anchor
					set dep [string range $dep 1 end]
				}
				set resolved [file normalize [file join $pre $dep]]
				# Remember the user-written form for diagnostics (first writer wins).
				if { ![dict exists $at_origin $resolved] } {
					dict set at_origin $resolved $orig
				}
				lappend deps $resolved
			}
		}
		return $deps
	}

	#------------------------------------------------------------------------
	# `import` Command for Dependency Traversal
	proc import {args} {
		variable seen_srcs
		variable anchor
		variable anchor_reason
		variable at_origin

		# Process only new unique build constraints
		foreach dep [resolve {*}$args] {
			if {[llength [lappend_unique seen_srcs $dep]]} {
				set save_dir [pwd]
				set ref [file tail [file rootname $dep]]
				set dir [file dirname $dep]
				set abc_file [file join $dir "$ref.abc"]
				set orig [expr {[dict exists $at_origin $dep] ? [dict get $at_origin $dep] : $dep}]

				if { ![file isdirectory $dir] } {
					error [import_resolution_error $orig $dep "directory does not exist: $dir"]
				}
				if { ![file isfile $abc_file] } {
					error [import_resolution_error $orig $dep "no such file: $abc_file"]
				}

				cd $dir
				source $ref.abc
				cd $save_dir
			}
		}
	}

	# Build a focused error for failed @-imports. The user typically just sees
	# a Tcl stack trace; this surfaces the active root, where it came from, and
	# how to override it.
	proc import_resolution_error {orig resolved detail} {
		variable anchor
		variable anchor_reason

		set lines {}
		lappend lines "abc: cannot resolve import '$orig': $detail"
		lappend lines "  resolved to: $resolved"
		if { [string first @ $orig] == 0 } {
			set reason_str [expr {$anchor_reason ne "" ? " ($anchor_reason)" : ""}]
			lappend lines "  @ anchored at: $anchor$reason_str"
			lappend lines "  Hint: pass -root=<DIR> to anchor @-prefixed imports at a different directory"
			lappend lines "        (e.g. when @modules/... lives under a sub-tree of the repo)."
		}
		return [join $lines "\n"]
	}

	#----------------------------------------------------------------------------
	# Adding Constraints
	#	- Constraints are bound to the currently loading module unless the '-top'
	#	  switch is provided.
	#	- The flags 'impl' or 'synth' may be used to restrict the applicability
	#	  of the added constraints to synthesis or implementation, respectively.
	proc constraints {args} {
		upvar ref ref
		set used "synthesis implementation"
		set reff "-ref $ref"
		while {[llength $args] > 0} {
			switch "[lindex $args 0]" {
				-top	{ set args [lreplace $args 0 0]; set reff {} }
				impl	{ set args [lreplace $args 0 0]; set used "implementation" }
				synth	{ set args [lreplace $args 0 0]; set used "synthesis" }
				default {
					set_property USED_IN "$used" [get_files [read_xdc {*}[concat -unmanaged $reff $args]]]
					return
				}
			}
		}
	}

	#----------------------------------------------------------------------------
	# Convenience Shorthands for File Inclusion
	proc read_sv {args} {
		return [read_verilog -sv {*}$args]
	}

	proc read_sim {args} {
		return [add_files -fileset [current_fileset -simset] {*}$args]
	}

	#----------------------------------------------------------------------------
	# Convenience Shorthands for Runs
	proc simulate {tb} {
		set_property top $tb [current_fileset -simset]

		variable do_sim
		if { $do_sim } {
			set_property -name {xsim.simulate.runtime} -value {all} -objects [current_fileset -simset]
			launch_simulation
			close_sim -force

			variable proj_dir
			set log [glob -nocomplain [file join $proj_dir {*.sim} {*} behav xsim simulate.log]]
			if { [llength $log] } {
				set log [open $log]
				set errors [regexp -inline -all -line -nocase {^(?:error:|fatal:).*$} [read $log]]
				close $log
				if { [llength $errors] } {
					variable all_errors
					lappend all_errors $tb:
					foreach error $errors { lappend all_errors "\t$error" }
				}
			} else {
				variable all_errors
				lappend all_errors $tb: "Error: Found no simulation log."
			}
		}
	}

	proc build {top} {
		set_property top $top [current_fileset]

		set_msg_config -quiet -id {[Synth 8-2244]} -suppress
		set_msg_config -quiet -id {[Synth 8-2898]} -suppress

		variable the_build
		if { [llength $the_build] } {
			variable jobs
			variable do_netlist
			variable do_bitgen

			set run [current_run "-$the_build"]

			if { $do_netlist } {
				set_property -name {STEPS.SYNTH_DESIGN.ARGS.MORE OPTIONS} -value {-mode out_of_context} -objects $run
			}

			# On a reused project the previous pass left the runs 'complete'
			# and Vivado refuses to relaunch them. All user sources were
			# stripped and re-added anyway, so reset before launching. IP OOC
			# runs are untouched and keep their up-to-date results.
			foreach r [list [current_run -synthesis] $run] {
				if { [get_property PROGRESS $r] ne "0%" } { reset_run $r }
			}

			launch_run $run -jobs $jobs
			wait_on_run $run

			variable proj_dir
			if { ($the_build eq "synthesis") && $do_netlist } {
				open_run $run
				write_verilog -mode design -cell $top -force [file join $proj_dir ${top}_netlist.v]
			}

			if { ($the_build eq "implementation") } {
				open_run $run
				report_utilization -file [file join $proj_dir $top.rpt] -hierarchical

				if { $do_bitgen } {
					set_property BITSTREAM.GENERAL.COMPRESS true [current_design]
					write_bitstream    -force -bin_file [file join $proj_dir $top.bit]
					write_debug_probes -force           [file join $proj_dir $top.ltx]
					# write_hw_platform needs block-design metadata; skip the XSA
					# for pure-RTL projects instead of aborting the whole run.
					if { [llength [get_files -quiet *.bd]] } {
						write_hw_platform  -fixed -force -file [file join $proj_dir $top.xsa]
					}
				}
			}

			set log [glob -nocomplain [file join $proj_dir {*.runs} $run runme.log]]
			if { [llength $log] } {
				set log [open $log]
				set errors [regexp -inline -all -line -nocase {^(?:error:|fatal:).*$} [read $log]]
				close $log
				if { [llength $errors] } {
					variable all_errors
					lappend all_errors $top:
					foreach error $errors { lappend all_errors "\t$error" }
				}
			} else {
				variable all_errors
				lappend all_errors $top: "Error: Found no run log."
			}
		}
	}

	#----------------------------------------------------------------------------
	# Dumping Errors
	proc dump_errors {} {
		variable all_errors
		if { [llength $all_errors] } {
			puts [join $all_errors "\n"]
		} else {
			puts "No errors encountered."
		}
	}
}
namespace import abc::*
