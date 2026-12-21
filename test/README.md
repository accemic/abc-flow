# `abc` fixture tests

Each `abc-<area>-<behavior>/` directory is one case:

- `repo/`: source repository content, copied into a fresh temporary git repo
- `case.conf`: the command line and its exit code
- `expected/`: references for what the command prints and writes
- `verify.sh` (optional): a case-specific check run after the command

Run all cases, or the cases whose names start with the given prefixes:

```bash
test/run_fixtures.sh
test/run_fixtures.sh abc-deps abc-xsim-basic
```

`test/test_abc_root_opt.sh` (the `-root=` validation and abc.tcl's import
diagnostic) and `test/test_abc_tty.sh` (terminal state restore) run on their own.

## case.conf

The runner sources `case.conf` with these variables set, and runs
`abc/$TOOL "${ABC_CALL[@]}"` from inside the fixture repo, so a project
`.abc.config` at its root is found:

```bash
REPO=/tmp/.../repo          # the fixture repo
OUT_DIR=/tmp/.../export     # where --export/--bundle cases write

ABC_CALL=(--export "$OUT_DIR" "$REPO/tb/alu_smoke" --generate-abc)
EXPECT_EXIT_CODE=0          # default 0
EXPECT_EXPORT_DIR=present   # optional: absent, empty or present
TOOL=abc                    # default; abc-deps, abc-bundle, abc-export test the shims
WITH_VERILATOR=1            # abc-verilator-* only: 0 leaves verilator off PATH
```

## expected/

Each file is checked when it exists:

- `stdout.txt`: the exact stdout
- `stdout.contains.txt`, `stderr.contains.txt`: one snippet per line that must appear
- `export.files`: the sorted list of files below `$OUT_DIR`
- `export/`: exact reference content for the generated files worth pinning

`verify.sh` gets `CASE_DIR`, `REPO`, `OUT_DIR`, `WORK_DIR`, `STDOUT_FILE`,
`STDERR_FILE` and `TOOL_LOG` in its environment.

## Areas

- `abc-deps-*`: `abc --deps`. The `.abc` files run in a plain tclsh; the cases
  pin the listed files and kinds, error reporting, the Vivado version a task
  sees, and (`verify.sh`) that a dry run leaves the repository untouched.
- `abc-bundle-*`: `abc --bundle`, the bundled tree and `bundle.list`.
- `abc-export-*`: `abc --export`, the exported files, `add_to_vivado.tcl` and
  the replay `.abc`.
- `abc-xsim-*`: the direct XSim backend (`--sim-backend xsim`). The runner puts
  a stub Vivado 2024.1 (`vivado`, `xvlog`, `xelab`, `xsim`) in
  `ABC_VIVADO_ROOTS`; the stubs log their calls to `$TOOL_LOG`, which
  `verify.sh` checks: source collection and ordering, staged support files,
  simset properties, `--` user args, and the per-task fallback to Vivado for
  IP/project commands such as `create_ip`.
- `abc-verilator-*`: the Verilator backend. The runner runs `abc` under
  `env -i` with a PATH holding only `/usr/bin`, `/bin` and stub `verilator`,
  `verilator_coverage` and `genhtml`, so no Vivado is reachable.
