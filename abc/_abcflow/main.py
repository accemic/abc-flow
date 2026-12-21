"""CLI entry point for the abc-flow launcher.

Parses argv, reads `.abc.config` and dispatches:

  * runs (the default) to a backend:
      `_abcflow.vivado`    - full Vivado project flow (default; covers -gui,
                             -synth, -impl, -bitgen, and -sim under Vivado).
      `_abcflow.xsim`      - direct xvlog/xelab/xsim for -sim, with per-task
                             Vivado fallback for tasks that need a project.
      `_abcflow.verilator` - Vivado-free `verilator --binary` for -sim.
  * `--deps`, `--bundle` and `--export` to `_abcflow.outputs`.

The direct backends and the three modes work from a dry run of the task
(`_abcflow.dryrun`): its `.abc` files run in a plain tclsh, where Vivado
commands only note the files they are given.
"""

from __future__ import annotations

import shutil
import sys
from dataclasses import dataclass, field
from pathlib import Path
from typing import Dict, List, Optional, Tuple

from _abcflow.core import (
    UsageError,
    enable_windows_vt_mode,
    eprint,
    expand_tasks,
    extract_flag,
    extract_opt,
    extract_root_override,
    find_git_root,
    parse_args_mode,
    parse_simple_kv_config,
    run_streaming_command,
    split_argv_user,
    validate_abc_tcl_args,
    want_colored_output,
    want_filtered_output,
)
from _abcflow.outputs import print_deps, write_bundle, write_export
from _abcflow.dryrun import ABC_FLAGS, KINDS, MODE_FLAGS, DryRunError, task_root, dry_run, dry_run_version
from _abcflow.verilator import run_direct_verilator_task
from _abcflow.vivado import (
    VERSION_RE,
    VivadoSelection,
    build_vivado_command,
    extract_vivado_passthrough_opts,
    parse_version_key,
    run_vivado_fallback_task,
    select_vivado,
)
from _abcflow.xsim import run_direct_xsim_task

# The directory holding the `abc` entry script, `abc.tcl` and `_abc_lang.tcl`.
SCRIPT_DIR = Path(__file__).resolve().parent.parent
BACKENDS = ("vivado", "xsim", "verilator")

HELP = """abc - .abc dependency-driven build/sim launcher

Usage:
  abc [--vivado-version YYYY.X] [--sim-backend vivado|xsim|verilator] [--coverage] [ABC options] [paths...]
  abc --deps [--kinds K,...] [--paths] [ABC options] <task> [-- user args]
  abc --bundle <out_dir> [ABC options] <task>
  abc --export <out_dir> [--preserve-tree] [--generate-abc] [--list-only] [ABC options] <task> [-- user args]

Notes:
  - All arguments except launcher-only options are forwarded to abc.tcl as -tclargs.
  - Project-local defaults may be defined in <git-root>/.abc.config:
      vivado_sim=2024.1
      vivado_impl=2024.1
      vivado_roots=/opt/Xilinx/Vivado:/tools/Xilinx/Vivado
      sim_backend=vivado|xsim|verilator   (default simulation backend)
  - Machine-local install roots can be provided via:
      ABC_VIVADO_ROOTS (path-separator separated)
  - Logging is printed to stderr unless ABC_QUIET=1.

Special behavior:
  - It is an error to combine -sim with -synth/-impl/-bitgen.
  - If neither sim nor implementation mode is detectable (e.g. only -gui),
    and .abc.config provides both vivado_sim and vivado_impl, you will be
    asked interactively to choose.

Options:
  --vivado-version YYYY.X
      Force a specific Vivado version. Overrides .abc.config and automatic
      selection. For --deps/--bundle/--export: what `version -short` returns.

  --sim-backend vivado|xsim|verilator
      Select the simulation backend. Overrides the sim_backend key in
      .abc.config; if neither is set the default is vivado.
      xsim is an experimental fast path for -sim that drives
      xvlog/xelab/xsim directly to avoid full Vivado project startup.
      verilator is an experimental Vivado-free path that runs the SV
      testbench under `verilator --binary`. Requires `verilator` on PATH
      (>= 4.220). Does not support Xilinx IP (create_ip/read_ip): such
      tasks fail with a clear error instead of falling back to Vivado.
      A configured xsim/verilator default applies only to -sim runs;
      -synth/-impl/-bitgen/-gui always use Vivado.

  --coverage
      Collect Verilator line coverage for the -sim run (requires
      --sim-backend verilator). Builds with `--coverage-line`, then runs
      `verilator_coverage` to write coverage.info (lcov) and an annotated/
      source tree into the <task>.vsim/ work dir. If `genhtml` is on PATH,
      an HTML report is also rendered to <task>.vsim/coverage_html/.

  -log <file>
      Passed through to Vivado. (This is a Vivado option, not an abc.tcl option.)

  -notrace
      Passed through to Vivado.

  -nojournal
      Passed through to Vivado.

Dry run without Vivado (one task; its .abc files run in a plain tclsh, where
Vivado commands only note their files, exec runs nothing and the tree is not
modified):
  --deps                List every file the task reads, sorted by path, as
                        <kind><TAB><path> (relative to the root when inside it):
                          ABC a traversed .abc file      SRC a design source
                          SIM a simulation-only source   XDC a constraint file
                          AUX any other input: a sourced Tcl file, a file opened,
                              copied, named through `resolve` or passed to exec
                          GEN a referenced file that does not exist (yet)
                        Without -sim/-synth/-netlist/-impl/-bitgen the dry run
                        describes a bitfile build (-bitgen).
  --kinds K,...         With --deps: print only these kinds.
  --paths               With --deps: print paths only, without the kind.
  --bundle <out_dir>    Copy the traversed .abc files and all inputs into
                        <out_dir>, keeping their layout, with bundle.list and
                        run_abc.sh (reruns abc with the bundle as root).
  --export <out_dir>    Copy the sources, simulation files and constraints flat
                        into <out_dir>, with add_to_vivado.tcl, copied.list and
                        sources.list, for use without abc.
  --preserve-tree       With --export: keep the repo-relative layout.
  --generate-abc        With --export: also write <task>.abc replaying the files
                        and the recorded simulate/build commands.
  --list-only           With --export: print the export paths, copy nothing.
  A top-level `return` in an .abc, a missing import or a Tcl error stops the
  dry run with exit status 3; usage errors exit with 2.

abc.tcl options (forwarded to the flow):
  -new                  Create a new Vivado project instead of reusing the existing one.
  -sim                  Run simulation.
  -synth                Run synthesis.
  -netlist              Run synthesis and export a netlist (out_of_context).
  -impl                 Run implementation.
  -bitgen               Generate a bitfile (implies -impl).
  -gui                  Open the Vivado GUI on the project.

  -root=<DIR>           Anchor directory for `@`-prefixed paths inside .abc files.
                        Defaults to the git root of the current working directory
                        (for --deps/--bundle/--export and the direct backends:
                        of the task).
                        Required when not in a git repo, or when the project's
                        @-imports anchor at a sub-directory of the repo (e.g.
                        `@modules/...` lives under a sub-tree, not the repo root).
                        Must be passed as `-root=<value>` (no space), or as
                        `--root <value>`.

FPGA part (default: xczu19eg-ffvb1517-1-e):
  -11eg                 Use xczu11eg-ffvb1517-1-e
  -7ev                  Use xczu7ev-ffvc1156-2-i
  -7ev1517              Use xczu7ev-ffvf1517-1-e
  -xc7                  Use xc7v585tffg1761-1
"""


@dataclass
class Cli:
    mode: str = "run"  # run | deps | bundle | export
    out_dir: Optional[str] = None
    kinds: Optional[List[str]] = None
    paths_only: bool = False
    preserve_tree: bool = False
    generate_abc: bool = False
    list_only: bool = False
    vivado_version: Optional[str] = None
    sim_backend: Optional[str] = None
    coverage: bool = False
    vivado_opts: List[str] = field(default_factory=list)
    root: Optional[str] = None
    args: List[str] = field(default_factory=list)  # forwarded to abc.tcl: flags, -root=, tasks
    argv_user: List[str] = field(default_factory=list)

    @property
    def tasks(self) -> List[str]:
        return [a for a in self.args if not a.startswith("-")]

    @property
    def flags(self) -> List[str]:
        return [a for a in self.args if a in ABC_FLAGS]


def parse_cli(argv: List[str]) -> Cli:
    argv, argv_user = split_argv_user(argv)
    cli = Cli(argv_user=argv_user)
    cli.vivado_version, argv = extract_opt(argv, "--vivado-version")
    cli.sim_backend, argv = extract_opt(argv, "--sim-backend")
    cli.coverage, argv = extract_flag(argv, "--coverage")
    deps, argv = extract_flag(argv, "--deps")
    bundle, argv = extract_opt(argv, "--bundle")
    export, argv = extract_opt(argv, "--export")
    kinds, argv = extract_opt(argv, "--kinds")
    cli.paths_only, argv = extract_flag(argv, "--paths")
    cli.preserve_tree, argv = extract_flag(argv, "--preserve-tree")
    cli.generate_abc, argv = extract_flag(argv, "--generate-abc")
    cli.list_only, argv = extract_flag(argv, "--list-only")
    root, argv = extract_opt(argv, "--root")
    # Vivado-level flags (-log, -notrace, -nojournal) are not forwarded to abc.tcl.
    cli.vivado_opts, argv = extract_vivado_passthrough_opts(argv)
    validate_abc_tcl_args(argv)
    if root is not None:
        if extract_root_override(argv) is not None:
            raise UsageError("give the root once, as -root=<value> or --root <value>")
        argv.append(f"-root={root}")
    cli.root = extract_root_override(argv)
    cli.args = argv

    modes = [m for m, on in (("deps", deps), ("bundle", bundle is not None), ("export", export is not None)) if on]
    if len(modes) > 1:
        raise UsageError("--deps, --bundle and --export exclude each other")
    cli.mode = modes[0] if modes else "run"
    cli.out_dir = bundle if bundle is not None else export
    if kinds is not None:
        cli.kinds = kinds.split(",")
        bad = [k for k in cli.kinds if k not in KINDS]
        if bad:
            raise UsageError(f"unknown kind '{bad[0]}' (expected {', '.join(KINDS)})")
    for opt, given, mode in (
        ("--kinds", kinds is not None, "deps"),
        ("--paths", cli.paths_only, "deps"),
        ("--preserve-tree", cli.preserve_tree, "export"),
        ("--generate-abc", cli.generate_abc, "export"),
        ("--list-only", cli.list_only, "export"),
    ):
        if given and cli.mode != mode:
            raise UsageError(f"{opt} needs --{mode}")
    if cli.sim_backend is not None and cli.sim_backend not in BACKENDS:
        raise UsageError(f"invalid --sim-backend {cli.sim_backend!r}. Expected 'vivado', 'xsim', or 'verilator'.")
    if cli.vivado_version:
        try:
            parse_version_key(cli.vivado_version)
        except ValueError as e:
            raise UsageError(str(e))
    return cli


def load_config() -> Tuple[Dict[str, str], Optional[Path]]:
    """`.abc.config` at the git root of the current directory, if any."""
    git_root = find_git_root(Path.cwd())
    if not git_root:
        return {}, None
    cfg_path = git_root / ".abc.config"
    try:
        return parse_simple_kv_config(cfg_path), cfg_path
    except Exception as e:
        raise UsageError(f"failed to parse {cfg_path}: {e}")


# --------------------------------------------------------------------------------------
# --deps / --bundle / --export


def run_dryrun_mode(cli: Cli, cfg: Dict[str, str]) -> int:
    unknown = [a for a in cli.args if a.startswith("-") and a not in ABC_FLAGS and not a.startswith("-root=")]
    if unknown:
        raise UsageError(f"unknown option for --{cli.mode}: {unknown[0]}")
    if cli.sim_backend or cli.coverage or cli.vivado_opts:
        raise UsageError(f"--{cli.mode} does not run a backend: drop --sim-backend/--coverage/-log/-notrace/-nojournal")
    tasks = cli.tasks
    if len(tasks) != 1:
        raise UsageError(f"--{cli.mode} takes one .abc task" + (f", got {len(tasks)}: {' '.join(tasks)}" if tasks else ""))
    task = tasks[0]
    task_file = task if Path(task).is_file() else f"{task}.abc"
    if not Path(task_file).is_file():
        raise UsageError(f"input .abc not found: {task}")

    flags = cli.flags
    if cli.mode == "deps" and not any(f in MODE_FLAGS for f in flags):
        flags.append("-bitgen")
    dryrun = dry_run(
        task,
        root=task_root(task_file, cli.root),
        flags=flags,
        argv_user=cli.argv_user,
        vivado_version=dry_run_version(cli.vivado_version, cfg, sim="-sim" in flags),
    )
    if cli.mode == "deps":
        print_deps(dryrun, cli.kinds, cli.paths_only)
    elif cli.mode == "bundle":
        write_bundle(dryrun, task, Path(cli.out_dir))
    else:
        write_export(
            dryrun,
            task,
            Path(cli.out_dir),
            preserve_tree=cli.preserve_tree,
            generate_abc=cli.generate_abc,
            list_only=cli.list_only,
        )
    return 0


# --------------------------------------------------------------------------------------
# Runs


def resolve_backend(cli: Cli, cfg: Dict[str, str], cfg_path: Optional[Path], wants_sim: bool, wants_impl: bool) -> str:
    # An explicit --sim-backend wins, else the sim_backend key in .abc.config,
    # else 'vivado'. The configured default applies only to simulation runs;
    # -synth/-impl/-bitgen/-gui always use Vivado, since xsim/verilator cannot
    # drive them. (An explicit --sim-backend xsim/verilator with a non-sim mode
    # is still rejected, because the user asked for something impossible.)
    backend = cli.sim_backend
    if backend is None:
        cfg_backend = cfg.get("sim_backend", "vivado")
        if cfg_backend not in BACKENDS:
            raise UsageError(
                f"invalid sim_backend {cfg_backend!r} in {cfg_path}. Expected 'vivado', 'xsim', or 'verilator'."
            )
        backend = cfg_backend if wants_sim else "vivado"
    if backend != "vivado":
        if not wants_sim:
            raise UsageError(f"--sim-backend {backend} requires -sim.")
        if wants_impl or "-gui" in cli.args:
            raise UsageError(f"--sim-backend {backend} only supports headless -sim runs.")
        if cli.vivado_opts:
            raise UsageError(
                f"Vivado-only options (-log/-notrace/-nojournal) are not supported with --sim-backend {backend}."
            )
    return backend


def pick_vivado(cli: Cli, cfg: Dict[str, str], cfg_path: Optional[Path], wants_sim: bool, wants_impl: bool) -> VivadoSelection:
    try:
        selection = select_vivado(
            cfg=cfg, cfg_path=cfg_path, wants_sim=wants_sim, wants_impl=wants_impl, forced_version=cli.vivado_version
        )
    except Exception as e:
        hint = ""
        if not wants_sim and not wants_impl and not cli.vivado_version and cfg.get("vivado_sim") and cfg.get("vivado_impl"):
            hint = "\nHint: use --vivado-version YYYY.X to select explicitly."
        raise RuntimeError(f"{e}{hint}")
    label = selection.version
    if label is None:
        m = VERSION_RE.search(str(selection.exe))
        label = m.group(0) if m else "?"
    eprint(f"abc: using Vivado {label} from {selection.exe} (reason: {selection.reason})")
    return selection


def run_direct_sim(
    cli: Cli,
    backend: str,
    selection: Optional[VivadoSelection],
    cfg: Dict[str, str],
    *,
    use_filter: bool,
    use_color: bool,
) -> int:
    """Dry-run each task with its generators and simulate it with xsim or verilator."""
    verilator_exe = None
    if backend == "verilator":
        found = shutil.which("verilator")
        if not found:
            raise RuntimeError("--sim-backend verilator requires 'verilator' on PATH.")
        verilator_exe = Path(found)
    if not cli.tasks:
        raise UsageError(f"--sim-backend {backend} requires at least one task path.")
    tasks = expand_tasks(cli.tasks)
    if not tasks:
        raise RuntimeError("no .abc tasks found.")
    if cli.argv_user and len(tasks) != 1:
        raise UsageError(
            f"--sim-backend {backend} does not support forwarding '--' user args to multiple tasks. "
            "Run a single .abc task or use the vivado backend for directory-wide runs."
        )

    eprint(f"abc: simulation backend is {backend} (experimental)")
    version = (selection.version if selection else None) or dry_run_version(cli.vivado_version, cfg, sim=True)
    for task in tasks:
        dryrun = dry_run(
            str(task),
            root=task_root(str(task), cli.root),
            flags=cli.flags,
            argv_user=cli.argv_user,
            vivado_version=version,
            run_generators=True,
        )
        if dryrun.unsupported and backend == "verilator":
            raise RuntimeError(
                f"task {task} uses {dryrun.unsupported[0]}, which is not supported under --sim-backend verilator."
            )
        if dryrun.unsupported:
            assert selection is not None
            eprint(f"abc: info: falling back to vivado for {task} (uses {dryrun.unsupported[0]})")
            rc = run_vivado_fallback_task(
                selection=selection,
                script_dir=SCRIPT_DIR,
                argv_main=cli.args,
                argv_user=cli.argv_user,
                vivado_passthrough_opts=cli.vivado_opts,
                task=task,
                use_filter=use_filter,
                use_color=use_color,
            )
        elif backend == "xsim":
            assert selection is not None
            dryrun.require_existing()
            rc = run_direct_xsim_task(selection=selection, task=task, dryrun=dryrun, use_filter=use_filter, use_color=use_color)
        else:
            assert verilator_exe is not None
            dryrun.require_existing()
            rc = run_direct_verilator_task(
                verilator_exe=verilator_exe,
                task=task,
                dryrun=dryrun,
                argv_user=cli.argv_user,
                use_filter=use_filter,
                use_color=use_color,
                coverage=cli.coverage,
            )
        if rc != 0:
            return rc
    return 0


def run(argv: List[str]) -> int:
    cli = parse_cli(argv)
    cfg, cfg_path = load_config()
    if cli.mode != "run":
        return run_dryrun_mode(cli, cfg)

    wants_sim, wants_impl = parse_args_mode(cli.args)
    if wants_sim and wants_impl:
        raise UsageError("-sim must not be combined with -synth/-impl/-bitgen.")
    backend = resolve_backend(cli, cfg, cfg_path, wants_sim, wants_impl)
    if cli.coverage and backend != "verilator":
        raise UsageError("--coverage is only supported with --sim-backend verilator.")

    # If we can't infer whether sim or impl is intended (e.g. -gui only) and
    # there is no unique config default, tell the user about the explicit override.
    if not wants_sim and not wants_impl and not cli.vivado_version:
        if not (bool(cfg.get("vivado_sim")) ^ bool(cfg.get("vivado_impl"))):
            eprint("abc: note: invocation does not indicate simulation or implementation; use --vivado-version YYYY.X to select explicitly")

    # Stream tool output, optionally filtering and adding ANSI colors (plain
    # output if VT mode cannot be enabled on Windows).
    use_color = want_colored_output() and enable_windows_vt_mode()
    use_filter = want_filtered_output()

    selection = None if backend == "verilator" else pick_vivado(cli, cfg, cfg_path, wants_sim, wants_impl)
    if backend != "vivado":
        return run_direct_sim(cli, backend, selection, cfg, use_filter=use_filter, use_color=use_color)

    assert selection is not None
    cmd = build_vivado_command(
        selection.exe,
        SCRIPT_DIR,
        [*cli.args, *(["--", *cli.argv_user] if cli.argv_user else [])],
        cli.vivado_opts,
    )
    return run_streaming_command(cmd, use_filter=use_filter, use_color=use_color)


def main(argv: List[str]) -> int:
    if any(a in ("-h", "--help") for a in split_argv_user(argv)[0]):
        print(HELP)
        return 0
    try:
        return run(argv)
    except UsageError as e:
        if str(e):
            print(f"Error: {e}", file=sys.stderr)
        return 2
    except DryRunError as e:
        # The dry run has already reported its error.
        if str(e):
            print(f"ERROR: abc: {e}", file=sys.stderr)
        return 3
    except Exception as e:
        print(f"Error: {e}", file=sys.stderr)
        return 1
