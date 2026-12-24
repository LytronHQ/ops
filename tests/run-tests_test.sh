#!/usr/bin/env bash
# run-tests_test.sh — run a copy of run-tests over made-up suites and check that
# a suite which did not run to its end is never counted as passed.
#
#   tests/run-tests_test.sh
#
# What it asserts:
#   1. PowerShell: a suite that does not parse, calls an unknown command, throws
#      or ends without an exit code fails (LytronHQ/ops#127)
#   2. exit 0, 77 and 3 count as passed, skipped and failed, in both languages
#   3. a failing suite's output is shown, and no suites at all is a failure
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
RUNNER="$HERE/../run-tests"
command -v pwsh >/dev/null || { echo "no pwsh, which is what this checks"; exit 77; }
W="$(mktemp -d)"
trap 'rm -rf "$W"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

suite() { # case file line… — a repository named <case> with one suite
  local dir="$W/$1" file="$2"; shift 2
  mkdir -p "$dir/tests"
  cp "$RUNNER" "$dir/run-tests"
  printf '%s\n' "$@" > "$dir/tests/$file"
}
expect() { # case status text
  local out rc=0
  out="$("$W/$1/run-tests" 2>&1)" || rc=$?
  [ "$rc" = "$2" ] || fail "$1: exit $rc, expected $2: $out"
  grep -q -- "$3" <<<"$out" || fail "$1: expected '$3', got: $out"
}

echo "== a PowerShell suite that did not run to its end fails =="
suite parse x_test.ps1 'function Broken {' '"never closed"'
expect parse 1 "Missing closing"
suite unknown x_test.ps1 'Get-NoSuchCommand'
expect unknown 1 "Get-NoSuchCommand"
suite unknown-exit0 x_test.ps1 'Get-NoSuchCommand' 'exit 0'
expect unknown-exit0 1 "Get-NoSuchCommand"
suite throws x_test.ps1 'throw "thrown-here"'
expect throws 1 "thrown-here"
suite noexit x_test.ps1 '"PASS"'
expect noexit 1 "without an exit code"

echo "== exit codes pass through =="
suite ok x_test.ps1 'exit 0'
expect ok 0 "all 1 passed"
suite skip x_test.ps1 '"not here"' 'exit 77'
expect skip 0 "skipped (not here)"
suite red x_test.ps1 '"shown-output"' 'exit 3'
expect red 1 "shown-output"
suite sh-ok x_test.sh 'exit 0'
expect sh-ok 0 "all 1 passed"
suite sh-red x_test.sh 'echo shown-output; exit 3'
expect sh-red 1 "shown-output"
suite sh-parse x_test.sh 'if true; then'
expect sh-parse 1 "syntax error"

echo "== no suites is a failure =="
suite none readme.txt ''
expect none 1 "no test suites found"

echo "PASS"
