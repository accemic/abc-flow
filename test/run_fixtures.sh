#!/usr/bin/env bash
# Run the fixture cases test/abc-*/ (or those whose names start with one of
# the given prefixes, e.g. `run_fixtures.sh abc-deps abc-xsim-basic`).
#
# Each case copies repo/ into a fresh git repo, runs from inside it
#   $TOOL "${ABC_CALL[@]}"            (TOOL defaults to abc; abc-deps etc. test the shims)
# and checks the exit code, expected/ and an optional verify.sh. See test/README.md.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_ROOT="$REPO_ROOT/test"
TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "$TMP_ROOT"' EXIT
PASS_COUNT=0
FAIL_COUNT=0

fail() {
	echo "    $*" >&2
	return 1
}

check_contains() {
	local needles_file="$1" target="$2" needle
	while IFS= read -r needle || [[ -n "$needle" ]]; do
		[[ -z "$needle" || "$needle" == \#* ]] && continue
		grep -Fq -- "$needle" "$target" || fail "expected '$needle' in $(basename "$target")"
	done <"$needles_file"
}

list_files() {
	[[ -d "$1" ]] || return 0
	(cd "$1" && find . -type f | sed 's#^\./##' | LC_ALL=C sort)
}

# Stub Vivado 2024.1 (vivado, xvlog, xelab, xsim, glbl.v) that logs its calls.
setup_xsim_stubs() {
	local bin="$1/2024.1/bin" tool
	mkdir -p "$bin" "$1/2024.1/data/verilog/src"
	printf 'module glbl;\nendmodule\n' >"$1/2024.1/data/verilog/src/glbl.v"
	cat >"$bin/vivado" <<'EOF'
#!/usr/bin/env bash
if [[ ${1:-} == "-version" ]]; then echo "Vivado v2024.1 (64-bit)"; exit 0; fi
printf 'vivado %s\n' "$*" >>"$ABC_TOOL_LOG"
EOF
	for tool in xvlog xelab; do
		printf '#!/usr/bin/env bash\nprintf "%s %%s\\n" "$*" >>"$ABC_TOOL_LOG"\n' "$tool" >"$bin/$tool"
	done
	cat >"$bin/xsim" <<'EOF'
#!/usr/bin/env bash
printf 'xsim %s\n' "$*" >>"$ABC_TOOL_LOG"
printf 'xsim_cwd %s\n' "$PWD" >>"$ABC_TOOL_LOG"
find . -maxdepth 3 \( -type f -o -type l \) | LC_ALL=C sort | sed 's#^\./#xsim_file #' >>"$ABC_TOOL_LOG"
echo "stub xsim ok"
EOF
	chmod +x "$bin"/*
}

# Stub verilator (its binary logs and writes a dump and coverage data),
# verilator_coverage and genhtml.
setup_verilator_stubs() {
	local bin="$1/bin"
	mkdir -p "$bin"
	cat >"$bin/verilator" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'verilator %s\n' "$*" >>"$ABC_TOOL_LOG"
obj_dir="" out_name=""
while [[ $# -gt 0 ]]; do
	case "$1" in
		-Mdir) obj_dir="$2"; shift 2;;
		-o) out_name="$2"; shift 2;;
		*) shift;;
	esac
done
[[ -n "$obj_dir" && -n "$out_name" ]] || exit 0
mkdir -p "$obj_dir"
cat >"$obj_dir/$out_name" <<'BIN'
#!/usr/bin/env bash
printf 'verilator_sim %s\n' "$*" >>"$ABC_TOOL_LOG"
printf 'verilator_sim_cwd %s\n' "$PWD" >>"$ABC_TOOL_LOG"
for arg in "$@"; do
	case "$arg" in +verilator+coverage+file+*) : >"$PWD/${arg#+verilator+coverage+file+}";; esac
done
echo "stub-dump" >"$PWD/sim_dump.out"
find . -maxdepth 3 \( -type f -o -type l \) | LC_ALL=C sort | sed 's#^\./#verilator_sim_file #' >>"$ABC_TOOL_LOG"
echo "stub verilator sim ok"
BIN
chmod +x "$obj_dir/$out_name"
EOF
	cat >"$bin/verilator_coverage" <<'EOF'
#!/usr/bin/env bash
printf 'verilator_coverage %s\n' "$*" >>"$ABC_TOOL_LOG"
while [[ $# -gt 0 ]]; do
	case "$1" in
		--write-info) : >"$2"; shift 2;;
		--annotate) mkdir -p "$2"; shift 2;;
		*) shift;;
	esac
done
EOF
	cat >"$bin/genhtml" <<'EOF'
#!/usr/bin/env bash
printf 'genhtml %s\n' "$*" >>"$ABC_TOOL_LOG"
out=""
while [[ $# -gt 0 ]]; do
	case "$1" in -o) out="$2"; shift 2;; *) shift;; esac
done
[[ -z "$out" ]] || { mkdir -p "$out"; : >"$out/index.html"; }
EOF
	chmod +x "$bin"/*
}

run_case() (
	set -euo pipefail
	local case_dir="$1" name expected status rel
	name="$(basename "$case_dir")"
	expected="$case_dir/expected"
	WORK_DIR="$TMP_ROOT/$name"
	REPO="$WORK_DIR/repo"
	OUT_DIR="$WORK_DIR/export"
	TOOL_ROOT="$WORK_DIR/tools"
	STDOUT_FILE="$WORK_DIR/stdout.txt"
	STDERR_FILE="$WORK_DIR/stderr.txt"
	TOOL_LOG="$WORK_DIR/tool.log"

	TOOL=abc
	ABC_CALL=()
	EXPECT_EXIT_CODE=0
	EXPECT_EXPORT_DIR=""
	WITH_VERILATOR=1
	# shellcheck source=/dev/null
	source "$case_dir/case.conf"
	[[ ${#ABC_CALL[@]} -gt 0 ]] || fail "missing ABC_CALL in $name/case.conf"

	mkdir -p "$REPO"
	cp -R "$case_dir/repo"/. "$REPO"
	git -C "$REPO" init -q
	: >"$TOOL_LOG"

	local env_cmd=(env ABC_TOOL_LOG="$TOOL_LOG")
	case "$name" in
		abc-xsim-*)
			setup_xsim_stubs "$TOOL_ROOT"
			env_cmd+=(ABC_VIVADO_ROOTS="$TOOL_ROOT")
			;;
		abc-verilator-*)
			# Deliberately no Vivado on PATH: the verilator backend must not need it.
			setup_verilator_stubs "$TOOL_ROOT"
			local path=/usr/bin:/bin
			[[ "$WITH_VERILATOR" != 1 ]] || path="$TOOL_ROOT/bin:$path"
			env_cmd=(env -i HOME="$HOME" PATH="$path" ABC_TOOL_LOG="$TOOL_LOG")
			;;
	esac

	# Run from the fixture repo, so its .abc.config is found.
	cd "$REPO"
	set +e
	"${env_cmd[@]}" "$REPO_ROOT/abc/$TOOL" "${ABC_CALL[@]}" >"$STDOUT_FILE" 2>"$STDERR_FILE"
	status=$?
	set -e

	if [[ "$status" != "$EXPECT_EXIT_CODE" ]]; then
		sed 's/^/    stderr: /' "$STDERR_FILE" >&2
		fail "exit code $status, expected $EXPECT_EXIT_CODE"
	fi
	if [[ -f "$expected/stdout.txt" ]]; then
		diff -u "$expected/stdout.txt" "$STDOUT_FILE" >&2 || fail "stdout differs"
	fi
	if [[ -f "$expected/stdout.contains.txt" ]]; then
		check_contains "$expected/stdout.contains.txt" "$STDOUT_FILE"
	fi
	if [[ -f "$expected/stderr.contains.txt" ]]; then
		check_contains "$expected/stderr.contains.txt" "$STDERR_FILE"
	fi
	case "$EXPECT_EXPORT_DIR" in
		"") ;;
		absent) [[ ! -e "$OUT_DIR" ]] || fail "expected no $OUT_DIR" ;;
		empty) [[ -d "$OUT_DIR" && -z "$(list_files "$OUT_DIR")" ]] || fail "expected an empty $OUT_DIR" ;;
		present) [[ -d "$OUT_DIR" ]] || fail "expected $OUT_DIR" ;;
		*) fail "unknown EXPECT_EXPORT_DIR: $EXPECT_EXPORT_DIR" ;;
	esac
	if [[ -f "$expected/export.files" ]]; then
		diff -u "$expected/export.files" <(list_files "$OUT_DIR") >&2 || fail "export.files differs"
	fi
	if [[ -d "$expected/export" ]]; then
		while IFS= read -r rel; do
			diff -u "$expected/export/$rel" "$OUT_DIR/$rel" >&2 || fail "export/$rel differs"
		done < <(list_files "$expected/export")
	fi
	if [[ -f "$case_dir/verify.sh" ]]; then
		CASE_DIR="$case_dir" REPO="$REPO" OUT_DIR="$OUT_DIR" WORK_DIR="$WORK_DIR" \
			STDOUT_FILE="$STDOUT_FILE" STDERR_FILE="$STDERR_FILE" TOOL_LOG="$TOOL_LOG" \
			bash "$case_dir/verify.sh"
	fi
)

main() {
	local case_dir name prefix status
	local prefixes=("${@:-abc-}")
	for case_dir in "$TEST_ROOT"/abc-*/; do
		case_dir="${case_dir%/}"
		name="$(basename "$case_dir")"
		[[ -f "$case_dir/case.conf" ]] || continue
		for prefix in "${prefixes[@]}"; do
			[[ "$name" == "$prefix"* ]] || continue
			# Not `if run_case`: that would switch off set -e inside the case.
			set +e
			run_case "$case_dir"
			status=$?
			set -e
			if [[ $status -eq 0 ]]; then
				echo "ok - $name"
				PASS_COUNT=$((PASS_COUNT + 1))
			else
				echo "not ok - $name"
				FAIL_COUNT=$((FAIL_COUNT + 1))
			fi
			break
		done
	done
	echo
	echo "Passed: $PASS_COUNT"
	echo "Failed: $FAIL_COUNT"
	[[ $((PASS_COUNT + FAIL_COUNT)) -gt 0 && "$FAIL_COUNT" -eq 0 ]]
}

main "$@"
