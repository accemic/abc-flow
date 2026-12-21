#############################################################################
# _abc_dryrun.tcl - dry-run an .abc task in a plain tclsh: what does it read?
#
# Copyright (c) 2026 Accemic Technologies GmbH
#
# Usage:
#   tclsh _abc_dryrun.tcl --root <dir> [--vivado-version <v>] [--run-generators]
#                         [abc flags] <task> [-- user args]
#
# Goes through the task as abc.tcl does inside Vivado, with the same .abc
# language (_abc_lang.tcl), but builds nothing: each Vivado command only
# notes the files it is given. Prints one tab-separated record per line:
#
#   PROJECT     <dir>                  the project directory abc.tcl would use
#   FILE        <kind> <path>          ABC SRC SIM XDC AUX GEN, first-seen order
#   XDC         <path> <scope> <used_in> <nested>
#   ACTION      simulate|build <top>
#   PROP        <simset property> <value>
#   UNSUPPORTED <command> <detail>
#
# Paths are relative to the root when they lie inside it. A referenced file
# that does not exist is GEN. Exit status: 0; 2 on usage errors; 3 when the
# dry run cannot go through the whole task.
#
# By default nothing changes: exec runs nothing, files are only read, and the
# tree is never modified. With --run-generators (the direct simulation
# backends) exec, file writes and file commands run for real, so generators
# produce the sources a simulation needs.
#############################################################################

source [file join [file dirname [file normalize [info script]]] _abc_lang.tcl]

namespace eval dryrun {
	variable root ""
	variable run_generators 0
	variable vivado_version ""
	variable project ""
	variable order {}			;# absolute paths, first-seen order
	array set kinds {}			;# abs -> kind
	variable xdcs {}			;# {abs scope used_in}, in order
	array set nested {}			;# abs of an XDC -> XDC files it sources
	variable actions {}
	variable props {}			;# simset property -> value list
	variable unsupported {}
	variable sim_props {generic verilog_define xsim.simulate.xsim.more_options}

	proc fail {msg} {
		tcl_puts stderr "ERROR: abc: $msg"
		exit 3
	}

	proc under_root {abs} {
		variable root
		expr {[string first $root/ $abs] == 0}
	}

	proc rel {abs} {
		variable root
		if {[under_root $abs]} { return [string range $abs [string length $root/] end] }
		return $abs
	}

	proc slurp {abs} {
		set fd [tcl_open $abs r]
		fconfigure $fd -eofchar \x1a
		set text [read $fd]
		close $fd
		return $text
	}

	# A path is recorded once, with the kind it was first seen as; a later,
	# more specific use wins over AUX (named through resolve, opened, ...)
	# and over GEN (a file that a generator produced meanwhile). Files in the
	# task's project directory are output of the run, so a listing calls them
	# GEN even when an earlier run left them behind.
	proc record {kind abs} {
		variable order
		variable kinds
		variable run_generators
		set abs [tcl_file normalize $abs]
		if {$kind ne "ABC" && (![tcl_file exists $abs]
		    || (!$run_generators && [string first $::abc::proj_dir/ $abs] == 0))} {
			set kind GEN
		}
		if {![info exists kinds($abs)]} {
			set kinds($abs) $kind
			lappend order $abs
		} elseif {[rank $kinds($abs)] < [rank $kind]} {
			set kinds($abs) $kind
		}
		return $abs
	}

	proc rank {kind} {
		expr {$kind eq "GEN" ? 0 : $kind eq "AUX" ? 1 : 2}
	}

	proc record_if_input {abs} {
		if {[tcl_file isfile $abs] && [under_root $abs]} { record AUX $abs }
	}

	# The non-option arguments of a Vivado command; `with_value` lists the
	# options that take a value.
	proc positional {arglist {with_value {}}} {
		set out {}
		for {set i 0} {$i < [llength $arglist]} {incr i} {
			set tok [lindex $arglist $i]
			if {[string match -* $tok]} {
				if {$tok in $with_value} { incr i }
				continue
			}
			lappend out $tok
		}
		return $out
	}

	# Records every path among the file arguments (each one may be a list of
	# paths) and returns their absolute forms.
	proc record_args {kind arglist {with_value {}}} {
		set out {}
		foreach arg [positional $arglist $with_value] {
			foreach p $arg {
				lappend out [record $kind [tcl_file join [pwd] $p]]
			}
		}
		return $out
	}

	# An XDC applied with `scope` (a module name or TOP). Files the XDC
	# itself sources are recorded too; they belong to the same application.
	proc xdc {abs scope} {
		variable xdcs
		lappend xdcs [list $abs $scope "synthesis implementation"]
		scan_xdc $abs
	}

	proc scan_xdc {abs} {
		variable nested
		if {[info exists nested($abs)] || ![tcl_file isfile $abs]} { return }
		set nested($abs) {}
		set dir [tcl_file dirname $abs]
		regsub -all -- {\\\n[ \t]*} [slurp $abs] " " text
		foreach line [split $text \n] {
			set line [string trimleft $line]
			if {[string index $line 0] eq "#"} continue
			if {[regexp {^source[ \t]+\[file[ \t]+join[ \t]+\[file[ \t]+dirname[ \t]+\[info[ \t]+script\]\][ \t]+([^\]]+?)[ \t]*\]} $line -> path]
			    || [regexp {^source[ \t]+([^\[\s]\S*)} $line -> path]} {
				set child [record XDC [tcl_file join $dir {*}$path]]
				lappend nested($abs) $child
				scan_xdc $child
			}
		}
	}

	proc descendants {abs {seen {}}} {
		variable nested
		set out {}
		if {![info exists nested($abs)]} { return $out }
		foreach child $nested($abs) {
			if {$child in $seen} continue
			lappend seen $child
			lappend out $child {*}[descendants $child $seen]
		}
		return $out
	}

	# What get_files answers: the files read into the project so far that
	# match one of the patterns (by path or name), or all of them.
	proc project_files {patterns} {
		variable order
		variable kinds
		set out {}
		foreach abs $order {
			if {$kinds($abs) in {ABC AUX}} continue
			if {![llength $patterns]} { lappend out $abs; continue }
			foreach pattern $patterns {
				if {[string match $pattern $abs] || [string match $pattern [tcl_file tail $abs]]} {
					lappend out $abs
					break
				}
			}
		}
		return $out
	}

	proc set_used_in {files value} {
		variable xdcs
		foreach f $files {
			for {set i [llength $xdcs]} {[incr i -1] >= 0} {} {
				if {[lindex $xdcs $i 0] eq $f} {
					lset xdcs $i 2 $value
					break
				}
			}
		}
	}

	proc action {kind top} {
		variable actions
		lappend actions [list $kind $top]
		return ""
	}

	proc set_prop {name value} {
		variable props
		variable sim_props
		if {$name ni $sim_props} { return }
		dict set props $name [expr {$name eq "xsim.simulate.xsim.more_options" ? [list {*}$value] : [concat {*}$value]}]
	}

	proc unsupported {command arglist} {
		variable unsupported
		set entry [list $command [join $arglist " "]]
		if {$entry ni $unsupported} { lappend unsupported $entry }
	}

	proc emit {args} {
		tcl_puts [join [lmap a $args {string map {\t " " \n " " \r " "} $a}] \t]
	}
}

#----------------------------------------------------------------------------
# Tcl commands with side effects. The originals move to dryrun::tcl_*.

# Load Tcl's autoload index while `open` is still the real one.
catch {auto_load_index}
foreach cmd {source exec open file cd puts unknown} {
	rename ::$cmd ::dryrun::tcl_$cmd
}

# Sourcing an .abc evaluates it in the caller's frame, as `source` does, so
# that `constraints` finds the importing module's name in `ref`. A `return`
# at its top level would silently drop the files after it; without
# --run-generators that is an error. Any other sourced file is executed, so the files it adds
# are seen, and is an input when it lies inside the root.
proc ::source {args} {
	set path [lindex $args end]
	set abs [dryrun::tcl_file normalize [dryrun::tcl_file join [pwd] $path]]
	if {[dryrun::tcl_file extension $abs] ne ".abc"} {
		if {[dryrun::under_root $abs]} { dryrun::record AUX $abs }
		if {![dryrun::tcl_file isfile $abs]} { return "" }
		return [uplevel 1 [list ::dryrun::tcl_source {*}$args]]
	}
	dryrun::record ABC $abs
	set script [dryrun::slurp $abs]
	set outer [info script]
	info script $path
	set rc [catch {uplevel 1 $script} res opts]
	info script $outer
	switch -- $rc {
		0 - 1 { return -options $opts $res }
		2 {
			if {$dryrun::run_generators} { return -options $opts $res }
			error "$abs returns at its top level (return [list $res]), so the files after\
				that point would be missing. Is it a version or option check that the dry run\
				answered differently than the real run would (see --vivado-version)?"
		}
		default { error "$abs: break or continue outside a loop" }
	}
}

# An existing file inside the root passed to exec is an input (a generator
# script or the file it reads).
proc ::exec {args} {
	foreach arg $args {
		if {[string match -* $arg]} continue
		dryrun::record_if_input [dryrun::tcl_file normalize [dryrun::tcl_file join [pwd] $arg]]
	}
	if {$dryrun::run_generators} { return [uplevel 1 [list ::dryrun::tcl_exec {*}$args]] }
	return ""
}

# Reading an existing file records it as an input when it lies inside the
# root. Without --run-generators, writes, pipelines and missing files get the
# null device.
proc ::open {name {access r} args} {
	set reading [expr {$access in {r rb RDONLY} || ([llength $access] > 1 && "RDONLY" in $access)}]
	set file_read [expr {$reading && [string index $name 0] ne "|" && [dryrun::tcl_file isfile $name]}]
	if {$file_read} { dryrun::record_if_input [dryrun::tcl_file normalize $name] }
	if {$file_read || $dryrun::run_generators} { return [dryrun::tcl_open $name $access {*}$args] }
	set null [expr {$::tcl_platform(platform) eq "windows" ? "NUL" : "/dev/null"}]
	return [dryrun::tcl_open $null [expr {$reading ? "r" : "w"}]]
}

# Without --run-generators, `file rename|delete|copy|mkdir|link` change
# nothing; a `file copy` still records the files it would copy.
proc ::file {sub args} {
	set full [::tcl::prefix match -error {} {
		atime attributes channels copy delete dirname executable exists extension
		isdirectory isfile join link lstat mkdir mtime nativename normalize owned
		pathtype readable readlink rename rootname separator size split stat system
		tail tempfile type volumes writable} $sub]
	if {$full eq "copy"} {
		set srcs $args
		while {[lindex $srcs 0] in {-force --}} {
			set srcs [lassign $srcs opt]
			if {$opt eq "--"} break
		}
		foreach src [lrange $srcs 0 end-1] {
			foreach f [dryrun::files_below [dryrun::tcl_file normalize $src]] { dryrun::record_if_input $f }
		}
	}
	if {!$dryrun::run_generators && $full in {rename delete copy mkdir link}} { return "" }
	return [uplevel 1 [list ::dryrun::tcl_file $sub {*}$args]]
}

proc dryrun::files_below {abs} {
	if {[tcl_file isfile $abs]} { return [list $abs] }
	set out {}
	if {[tcl_file isdirectory $abs]} {
		foreach child [lsort [glob -nocomplain -directory $abs -- * .?*]] {
			if {[tcl_file tail $child] ne ".."} { lappend out {*}[files_below $child] }
		}
	}
	return $out
}

# `cd` into the Vivado project directory (which a dry run never creates) or
# to "" stays where it is.
proc ::cd {{dir ""}} {
	if {$dir eq "" || ![dryrun::tcl_file isdirectory $dir]} { return "" }
	return [dryrun::tcl_cd $dir]
}

# stdout carries the records: what the .abc prints there is dropped.
proc ::puts {args} {
	set rest [lrange $args [expr {[lindex $args 0] eq "-nonewline"}] end]
	if {[llength $rest] == 1 || [lindex $rest 0] eq "stdout"} { return }
	return [dryrun::tcl_puts {*}$args]
}

# Any other unknown command (a Vivado command such as set_msg_config or
# remove_files) does nothing; Tcl's own library procs still autoload.
proc ::unknown {args} {
	if {[info exists ::auto_index([lindex $args 0])]} {
		return [uplevel 1 [list ::dryrun::tcl_unknown {*}$args]]
	}
	return ""
}

#----------------------------------------------------------------------------
# Vivado commands, as far as the dry run needs to know what they are given.

proc ::read_verilog {args} { dryrun::record_args SRC $args {-library} }
proc ::read_vhdl {args} { dryrun::record_args SRC $args {-library} }
proc ::read_bd {args} { dryrun::record_args SRC $args }
proc ::read_mem {args} { dryrun::record_args SRC $args }
proc ::read_ip {args} {
	dryrun::unsupported read_ip $args
	dryrun::record_args SRC $args
}

proc ::read_xdc {args} {
	set scope TOP
	if {[set i [lsearch -exact $args -ref]] >= 0} { set scope [lindex $args $i+1] }
	set files [dryrun::record_args XDC $args {-ref -cell -mode}]
	foreach f $files { dryrun::xdc $f $scope }
	return $files
}

# add_files/import_files: simulation-only for a simulation fileset, a
# constraint for a constraint fileset, otherwise a design source.
proc ::add_files {args} {
	set fileset [expr {[set i [lsearch -exact $args -fileset]] >= 0 ? [lindex $args $i+1] : ""}]
	set kind [expr {[string match sim_* $fileset] ? "SIM" : [string match constrs_* $fileset] ? "XDC" : "SRC"}]
	set files [dryrun::record_args $kind $args {-fileset -of_objects}]
	if {$kind eq "XDC"} { foreach f $files { dryrun::xdc $f TOP } }
	return $files
}
proc ::import_files {args} { add_files {*}$args }

proc ::current_fileset {args} {
	if {"-simset" in $args} { return sim_1 }
	if {"-constrset" in $args} { return constrs_1 }
	return sources_1
}
proc ::get_filesets {args} { dryrun::positional $args {-filter -of_objects} }
proc ::get_files {args} {
	dryrun::project_files [concat {*}[dryrun::positional $args {-filter -of_objects -compile_order -used_in}]]
}
proc ::current_project {args} { return $dryrun::project }

# set_property name value objects | -name n -value v -objects o | -dict {n v ..} objects
proc ::set_property {args} {
	set pairs {}
	set pos {}
	for {set i 0} {$i < [llength $args]} {incr i} {
		switch -- [lindex $args $i] {
			-name { set name [lindex $args [incr i]] }
			-value { set value [lindex $args [incr i]] }
			-objects { set objects [lindex $args [incr i]] }
			-dict { set pairs [lindex $args [incr i]] }
			-quiet - -verbose {}
			default { lappend pos [lindex $args $i] }
		}
	}
	if {[info exists name]} { set pairs [list $name [expr {[info exists value] ? $value : ""}]] }
	if {[llength $pos] >= 3} { set pairs [lrange $pos 0 1] }
	if {![info exists objects]} { set objects [lindex $pos end] }
	foreach {name value} $pairs {
		if {[string toupper $name] eq "USED_IN"} {
			dryrun::set_used_in $objects $value
		} elseif {[string match sim_* $objects]} {
			dryrun::set_prop $name $value
		}
	}
	return ""
}

proc ::get_property {args} {
	lassign [dryrun::positional $args] name object
	if {[string match sim_* $object] && [dict exists $dryrun::props $name]} {
		return [dict get $dryrun::props $name]
	}
	if {[string toupper $name] eq "DIRECTORY" && $object eq $dryrun::project} { return $::abc::proj_dir }
	return ""
}

proc ::version {args} {
	if {$dryrun::vivado_version eq ""} {
		error "the .abc asks for the Vivado version (version $args), but none is known:\
			pass --vivado-version, or set vivado_impl (vivado_sim with -sim) in .abc.config"
	}
	if {"-short" in $args} { return $dryrun::vivado_version }
	return "Vivado v$dryrun::vivado_version (64-bit)"
}

# Commands that need a Vivado project: a direct simulation cannot run such a
# task and hands it to Vivado. create_ip returns the path Vivado would create
# inside the project, so files derived from it are GEN files there.
proc ::create_ip {args} {
	set module [expr {[set i [lsearch -exact $args -module_name]] >= 0 ? [lindex $args $i+1] : "abc_ip"}]
	dryrun::unsupported create_ip [list $module]
	return [file join $::abc::proj_dir $dryrun::project.srcs sources_1 ip $module $module.xci]
}
proc ::get_ips {args} {
	dryrun::unsupported get_ips $args
	return [join $args " "]
}
foreach cmd {get_projects create_project open_project generate_target export_ip_user_files
		upgrade_ip convert_ips synth_ip launch_runs} {
	proc ::$cmd {args} "dryrun::unsupported $cmd \$args; return {}"
}

# Some .abc files probe for the Python helper namespace of their repo.
namespace eval abc_py {
	proc require_module {module_name} { return {python3} }
	proc find_python_cmd_for_module {module_name} { return {python3} }
	proc find_python_cmd {} { return {python3} }
	proc python_module_cmd {module_name} { return [list python3 -m $module_name] }
	proc has_module {module_name} { return 0 }
}

#----------------------------------------------------------------------------
# The .abc commands that differ from Vivado's run: simulate and build only
# name their top; resolve records the files it names (a run hook script, a
# constraint file), which `import` passes on to `source`.

rename ::abc::resolve ::abc::resolve_paths
proc ::abc::resolve {args} {
	set paths [resolve_paths {*}$args]
	foreach p $paths { dryrun::record_if_input $p }
	return $paths
}
proc ::abc::simulate {tb} { dryrun::action simulate $tb }
proc ::abc::build {top} { dryrun::action build $top }
namespace eval :: { namespace import -force ::abc::* }

#----------------------------------------------------------------------------
# Main

proc dryrun::usage {msg} {
	tcl_puts stderr "ERROR: abc: $msg"
	tcl_puts stderr "Usage: tclsh _abc_dryrun.tcl --root <dir> \[--vivado-version <v>\] \[--run-generators\] \[abc flags\] <task> \[-- user args\]"
	exit 2
}

set task ""
set flags {}
set ::argv_user {}
while {[llength $argv]} {
	set argv [lassign $argv arg]
	switch -- $arg {
		--root { set argv [lassign $argv dryrun::root] }
		--vivado-version { set argv [lassign $argv dryrun::vivado_version] }
		--run-generators { set dryrun::run_generators 1 }
		-- { set ::argv_user $argv; set argv {} }
		default {
			if {[string match -* $arg]} {
				lappend flags $arg
			} elseif {$task eq ""} {
				set task $arg
			} else {
				dryrun::usage "a dry run takes one task (got '$task' and '$arg')"
			}
		}
	}
}
abc::parse_args flags
if {[llength $flags]} { dryrun::usage "unknown option: [lindex $flags 0]" }
if {$task eq "" || $dryrun::root eq ""} { dryrun::usage "a task and --root are required" }
if {![file isfile $task] && ![file isfile $task.abc]} { dryrun::usage "input .abc not found: $task" }

set dryrun::root [file normalize $dryrun::root]
set dryrun::project [file tail $task]
abc::reset $dryrun::root [abc::project_dir $task] "reason: dry run --root"

if {[catch {abc::import $task} msg opts]} {
	dryrun::tcl_puts stderr "ERROR: abc: dry run of $task failed:"
	foreach line [lrange [split [dict get $opts -errorinfo] \n] 0 11] {
		dryrun::tcl_puts stderr "    $line"
	}
	exit 3
}

dryrun::emit PROJECT [dryrun::rel $abc::proj_dir]
foreach abs $dryrun::order {
	dryrun::emit FILE $dryrun::kinds($abs) [dryrun::rel $abs]
}
foreach entry $dryrun::xdcs {
	lassign $entry abs scope used_in
	dryrun::emit XDC [dryrun::rel $abs] $scope $used_in 0
	foreach child [dryrun::descendants $abs] {
		dryrun::emit XDC [dryrun::rel $child] $scope $used_in 1
	}
}
foreach entry $dryrun::actions { dryrun::emit ACTION {*}$entry }
dict for {name values} $dryrun::props {
	foreach value $values { dryrun::emit PROP $name $value }
}
foreach entry $dryrun::unsupported { dryrun::emit UNSUPPORTED {*}$entry }
