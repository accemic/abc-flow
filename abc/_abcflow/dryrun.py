"""Dry-run an `.abc` task without Vivado.

`dry_run` runs `_abc_dryrun.tcl` in a plain tclsh. It goes through the task
with the same `.abc` language as `abc.tcl` (`_abc_lang.tcl`), but each Vivado
command only notes the files it is given, and it prints what the task reads.
The records are parsed into a `DryRun`, which feeds `abc --deps/--bundle/
--export` and the direct XSim/Verilator backends.
"""

from __future__ import annotations

import os
import shutil
import subprocess
from dataclasses import dataclass, field
from pathlib import Path
from typing import Dict, List, Optional, Sequence, Tuple

from _abcflow.core import UsageError, find_git_root

KINDS = ("ABC", "SRC", "SIM", "XDC", "AUX", "GEN")
MODE_FLAGS = ("-sim", "-synth", "-netlist", "-impl", "-bitgen")
ABC_FLAGS = ("-new", "-gui", "-11eg", "-7ev", "-7ev1517", "-xc7", *MODE_FLAGS)

DRYRUN_TCL = Path(__file__).resolve().parent.parent / "_abc_dryrun.tcl"

# Suffixes the direct simulators compile; other recorded files are staged
# into the simulation work directory as support files.
_SRC_COMPILED = {".sv", ".svh", ".v", ".vh"}
_SIM_COMPILED = {".sv", ".v"}


class DryRunError(RuntimeError):
    """The dry run could not go through the whole task (exit status 3)."""


@dataclass(frozen=True)
class Constraint:
    path: str
    scope: str  # module name, or TOP
    used_in: str  # "synthesis implementation", "synthesis" or "implementation"
    nested: bool  # sourced by another constraint file rather than read itself


@dataclass
class DryRun:
    root: Path
    project: str = ""  # the project directory abc.tcl would use for the task
    files: List[Tuple[str, str]] = field(default_factory=list)  # (kind, path), first-seen order
    constraints: List[Constraint] = field(default_factory=list)
    actions: List[Tuple[str, str]] = field(default_factory=list)
    props: Dict[str, List[str]] = field(default_factory=dict)
    unsupported: List[str] = field(default_factory=list)

    def abs(self, path: str) -> Path:
        p = Path(path)
        return p if p.is_absolute() else self.root / p

    def paths(self, *kinds: str) -> List[str]:
        return [p for k, p in self.files if k in kinds]

    @property
    def simulate_tops(self) -> List[str]:
        return [top for kind, top in self.actions if kind == "simulate"]

    def sim_prop(self, name: str) -> List[str]:
        return self.props.get(name, [])

    def in_project(self, path: str) -> bool:
        return bool(self.project) and str(self.abs(path)).startswith(f"{self.abs(self.project)}/")

    def require_existing(self) -> None:
        """Fail on a GEN file the run does not produce in its own project directory."""
        missing = [p for p in self.paths("GEN") if not self.in_project(p)]
        if missing:
            raise DryRunError(f"Missing file: {self.abs(missing[0])}")

    def compile_files(self) -> List[Path]:
        """Sources the direct simulators compile, in record order."""
        return [
            self.abs(p)
            for k, p in self.files
            if (k == "SRC" and Path(p).suffix.lower() in _SRC_COMPILED)
            or (k == "SIM" and Path(p).suffix.lower() in _SIM_COMPILED)
        ]

    def support_files(self) -> List[Path]:
        """Other design and simulation files (data, memories, ...) to stage."""
        compiled = set(self.compile_files())
        return [self.abs(p) for k, p in self.files if k in ("SRC", "SIM") and self.abs(p) not in compiled]


def parse_records(text: str, root: Path) -> DryRun:
    dryrun = DryRun(root=root)
    for line in text.splitlines():
        rec = line.split("\t")
        tag, rest = rec[0], rec[1:]
        if tag == "PROJECT" and len(rest) == 1:
            dryrun.project = rest[0]
        elif tag == "FILE" and len(rest) == 2:
            dryrun.files.append((rest[0], rest[1]))
        elif tag == "XDC" and len(rest) == 4:
            dryrun.constraints.append(Constraint(rest[0], rest[1], rest[2], rest[3] == "1"))
        elif tag == "ACTION" and len(rest) == 2:
            dryrun.actions.append((rest[0], rest[1]))
        elif tag == "PROP" and len(rest) == 2:
            dryrun.props.setdefault(rest[0], []).append(rest[1])
        elif tag == "UNSUPPORTED" and rest:
            dryrun.unsupported.append(rest[0])
    return dryrun


def task_root(task: str, root_override: Optional[str]) -> Path:
    """The anchor of `@` paths: the override, else the task's git root, else its directory."""
    if root_override:
        return Path(root_override).resolve()
    task_dir = Path(task).resolve().parent
    return (find_git_root(task_dir) or task_dir).resolve()


def dry_run_version(forced: Optional[str], cfg: Dict[str, str], sim: bool) -> str:
    """What `version -short` answers: forced, else vivado_sim/vivado_impl as abc would choose."""
    if forced:
        return forced
    keys = ("vivado_sim", "vivado_impl") if sim else ("vivado_impl", "vivado_sim")
    return next((cfg[k] for k in keys if cfg.get(k)), "")


def dry_run(
    task: str,
    *,
    root: Path,
    flags: Sequence[str] = (),
    argv_user: Sequence[str] = (),
    vivado_version: str = "",
    run_generators: bool = False,
) -> DryRun:
    """Dry-run one task. Raises DryRunError when it cannot go through the whole task."""
    tclsh = os.environ.get("TCLSH", "tclsh")
    if not shutil.which(tclsh):
        raise RuntimeError(f"'{tclsh}' not found in PATH (set TCLSH=... if needed)")
    cmd = [tclsh, str(DRYRUN_TCL), "--root", str(root), "--vivado-version", vivado_version]
    if run_generators:
        cmd.append("--run-generators")
    cmd += [*flags, task, "--", *argv_user]
    # The dry run reports its own errors on stderr, which passes through.
    result = subprocess.run(cmd, stdout=subprocess.PIPE, text=True, errors="replace")
    if result.returncode == 2:
        raise UsageError("")
    if result.returncode != 0:
        raise DryRunError("")
    return parse_records(result.stdout, root)
