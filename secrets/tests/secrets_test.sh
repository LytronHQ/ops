#!/usr/bin/env bash
# secrets_test.sh — run secrets.sh against a fake bws and check what is
# expensive to get wrong: a value mangled on the way to a service, the wrong
# project winning, or a token leaking.
#
#   secrets/tests/secrets_test.sh
#
# What it asserts:
#   1. awkward values (quotes, $, backticks, newlines, spaces) survive being
#      sourced exactly
#   2. precedence: --vars, then each --project in order, later wins; each key
#      once
#   3. --out writes mode 0600, and a failed run leaves the old file untouched
#   4. the token comes from a file or stdin, reaches bws in its environment and
#      never in its argv; a wrong one fails
#   5. BWS_* already in the caller's environment is not used
#   6. an unreadable project, an empty one, a bad key and bad input all fail
#   7. no child process gets the token or a secret value in its argv: env and
#      jq are shimmed to log their arguments, like bws (LytronHQ/ops#97)
#   8. a failed read is retried (--attempts, --retry-wait): a transient failure
#      recovers; a lasting one fails after exactly --attempts tries, and the
#      message carries bws's whole error, not only its "Error:" first line
#   9. a warning beside a successful read is passed on and changes nothing; output
#      that is not a list of secrets fails without being shown (LytronHQ/ops#126)
#  10. --out refuses a directory, and one that does not exist, before any read
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/../secrets.sh"
W="$(mktemp -d)"
trap 'rm -rf "$W"' EXIT

# bws on PATH is the fake, under its real name.
mkdir -p "$W/bin" "$W/bws"
cp "$HERE/fake-bws" "$W/bin/bws"
# env and jq log their argv too: a secret on any child's command line is
# readable by every local account through /proc, not only on bws's.
for tool in env jq; do
  real="$(command -v "$tool")"
  printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s/argv-all.log"\nexec %s "$@"\n' "$W" "$real" > "$W/bin/$tool"
  chmod +x "$W/bin/$tool"
done
export FAKE_BWS_DIR="$W/bws"
export PATH="$W/bin:$PATH"
printf 'machine-token-123\n' > "$W/bws/token"
cp "$W/bws/token" "$W/token"

# Written by python so the awkward values are exactly what the test says.
python3 - "$W/bws" <<'PY'
import json, sys
d = sys.argv[1]
shared = [
    {"key": "SHARED_ONLY", "value": "from-shared"},
    {"key": "OVERRIDDEN", "value": "shared-loses"},
    {"key": "QUOTES", "value": "it's \"quoted\""},
    {"key": "DOLLAR", "value": "$HOME `id` $(id)"},
    {"key": "MULTILINE", "value": "-----BEGIN KEY-----\nline two\n-----END KEY-----"},
    {"key": "SPACES", "value": "  padded  and   spaced  "},
]
env = [
    {"key": "OVERRIDDEN", "value": "env-wins"},
    {"key": "ENV_ONLY", "value": "from-env"},
    {"key": "FROM_VARS", "value": "project-beats-vars"},
]
json.dump(shared, open(f"{d}/shared.json", "w"))
json.dump(env, open(f"{d}/env.json", "w"))
json.dump([], open(f"{d}/empty.json", "w"))
json.dump([{"key": "OK", "value": "1"}, {"key": "BAD-NAME", "value": "x"},
           {"key": "1BAD", "value": "y"}], open(f"{d}/badkeys.json", "w"))
# jq's $ also matches before a final newline; this key must still be refused.
json.dump([{"key": "OK", "value": "1"}, {"key": "TRAILING\n", "value": "x"}],
          open(f"{d}/newlinekey.json", "w"))
PY
cat > "$W/app.vars" <<'VARS'
# non-secret settings
FROM_VARS=vars-loses
VARS_ONLY=plain value with = sign

LOG_LEVEL=info
VARS

# --retry-wait 0: a failing case would otherwise sleep through its retries.
run() { bash "$SCRIPT" env --retry-wait 0 --access-token-file "$W/token" "$@"; }
fail() { echo "FAIL: $*" >&2; exit 1; }
bad() { # expected-message args… — must fail
  local want="$1" out; shift
  out="$(bash "$SCRIPT" env --retry-wait 0 "$@" 2>&1 </dev/null)" && fail "accepted: $*"
  grep -q -- "$want" <<<"$out" || fail "$*: expected '$want', got: $out"
}

echo "== values survive being sourced, precedence holds =="
run --vars "$W/app.vars" --project shared --project env > "$W/out.env"
python3 - "$W/out.env" <<'PY' || fail "sourced values differ from Bitwarden's"
import subprocess, sys
got = subprocess.run(["bash", "-c", 'set -a; . "$1"; env -0', "_", sys.argv[1]],
                     capture_output=True, check=True).stdout.decode()
env = dict(kv.split("=", 1) for kv in got.split("\0") if "=" in kv)
want = {
    "SHARED_ONLY": "from-shared", "OVERRIDDEN": "env-wins", "ENV_ONLY": "from-env",
    "QUOTES": "it's \"quoted\"", "DOLLAR": "$HOME `id` $(id)",
    "MULTILINE": "-----BEGIN KEY-----\nline two\n-----END KEY-----",
    "SPACES": "  padded  and   spaced  ",
    "FROM_VARS": "project-beats-vars", "VARS_ONLY": "plain value with = sign",
    "LOG_LEVEL": "info",
}
for k, v in want.items():
    assert env.get(k) == v, (k, env.get(k), v)
PY
[ "$(grep -c '^OVERRIDDEN=' "$W/out.env")" = "1" ] || fail "a key appears more than once"

echo "== --out is 0600, and a failed run leaves the old file =="
run --project shared --out "$W/prod.env" 2>/dev/null
[ "$(stat -c %a "$W/prod.env")" = "600" ] || fail "--out mode is $(stat -c %a "$W/prod.env"), not 600"
cp "$W/prod.env" "$W/prod.before"
run --project shared --project no-such-project --out "$W/prod.env" 2>/dev/null && fail "unreadable project succeeded"
cmp -s "$W/prod.env" "$W/prod.before" || fail "a failed run changed the existing --out file"
[ -z "$(find "$W" -maxdepth 1 -name '.secrets.*')" ] || fail "a failed run left a temp file behind"

echo "== the token: file or stdin, in bws's environment, never its argv =="
: > "$W/bws/argv.log"
out="$(printf 'machine-token-123' | bash "$SCRIPT" env --access-token-file - --project env)" \
  || fail "--access-token-file - (stdin) did not work"
grep -q '^ENV_ONLY=' <<<"$out" || fail "stdin run printed nothing useful"
grep -q 'machine-token' "$W/bws/argv.log" && fail "the token was passed to bws as an argument"
printf 'wrong\n' > "$W/wrong"

echo "== no child gets the token or a secret value in its argv =="
: > "$W/argv-all.log"
run --vars "$W/app.vars" --project shared --project env >/dev/null
[ -s "$W/argv-all.log" ] || fail "the env/jq argv shims recorded nothing"
for secret in machine-token-123 from-shared env-wins padded; do
  grep -q -- "$secret" "$W/argv-all.log" && fail "'$secret' was on a child's command line"
done
bad "could not read project" --access-token-file "$W/wrong" --project env

echo "== BWS_* in the caller's environment is ignored =="
: > "$W/bws/server.log"
BWS_ACCESS_TOKEN=wrong BWS_SERVER_URL=https://evil.example run --project env >/dev/null \
  || fail "an exported BWS_ACCESS_TOKEN overrode --access-token-file"
[ -z "$(tr -d '\n' < "$W/bws/server.log")" ] || fail "an exported BWS_SERVER_URL reached bws"
run --project env --server-url https://vault.example >/dev/null
grep -qx 'https://vault.example' "$W/bws/server.log" || fail "--server-url did not reach bws"

echo "== bad projects, keys and input fail =="
bad "returned no secrets"            --access-token-file "$W/token" --project empty
bad "not valid variable names"       --access-token-file "$W/token" --project badkeys
bad "BAD-NAME"                       --access-token-file "$W/token" --project badkeys
bad "not valid variable names"       --access-token-file "$W/token" --project newlinekey
bad "--project is required"          --access-token-file "$W/token"
bad "--access-token-file is required" --project env
bad "cannot read"                    --access-token-file /nonexistent --project env
: > "$W/empty-token"
bad "is empty"                       --access-token-file "$W/empty-token" --project env
bad "unknown argument '--bogus'"     --access-token-file "$W/token" --project env --bogus
bad "--provider 'vault' is not implemented" --access-token-file "$W/token" --project env --provider vault
run --provider bitwarden --project env >/dev/null || fail "--provider bitwarden explicitly failed"
printf 'GOOD=1\nthis line has no equals\n' > "$W/broken.vars"
bad "must be KEY=value"              --access-token-file "$W/token" --project env --vars "$W/broken.vars"
PATH="/usr/bin:/bin" bad "bws not installed" --access-token-file "$W/token" --project env

echo "== a failed read is retried, and its whole error is shown =="
: > "$W/bws/failed.log"
echo 2 > "$W/bws/fail_next"
out="$(run --project env 2>"$W/retry.err")" || fail "two transient failures then success should succeed: $(cat "$W/retry.err")"
grep -q '^ENV_ONLY=' <<<"$out" || fail "the retried read returned nothing useful"
[ "$(grep -c . "$W/bws/failed.log")" = 2 ] || fail "expected 2 failed tries, got $(grep -c . "$W/bws/failed.log")"
grep -q 'try 1 of 3' "$W/retry.err" || fail "a retry is not reported: $(cat "$W/retry.err")"
: > "$W/bws/failed.log"
echo 9 > "$W/bws/fail_next"
bad "after 3 tries"                  --access-token-file "$W/token" --project env
[ "$(grep -c . "$W/bws/failed.log")" = 3 ] || fail "a lasting failure took $(grep -c . "$W/bws/failed.log") tries, not --attempts (3)"
: > "$W/bws/failed.log"
echo 9 > "$W/bws/fail_next"
bad "429 Too Many Requests"          --access-token-file "$W/token" --project env --attempts 2
[ "$(grep -c . "$W/bws/failed.log")" = 2 ] || fail "--attempts 2 took $(grep -c . "$W/bws/failed.log") tries"
echo 0 > "$W/bws/fail_next"
bad "--attempts must be"             --access-token-file "$W/token" --project env --attempts 0
bad "--retry-wait must be"           --access-token-file "$W/token" --project env --retry-wait soon

echo "== a warning on stderr does not break a successful read, or show secrets =="
echo 'warning: a new version of bws is available' > "$W/bws/warn"
out="$(run --project env 2>"$W/warn.err")" || fail "a warning beside a good read failed the run: $(cat "$W/warn.err")"
rm "$W/bws/warn"
[ "$out" = "$(run --project env)" ] || fail "a warning changed the output: $out"
grep -q 'a new version of bws' "$W/warn.err" || fail "the warning was swallowed"
grep -q 'env-wins' "$W/warn.err" && fail "a secret was printed to stderr"

echo "== output that is not a list of secrets is not shown =="
printf 'notice: [{"key": "A", "value": "hunter2-in-the-output"}]' > "$W/bws/garbage.json"
printf '["hunter2-in-the-output"]' > "$W/bws/strings.json"
printf '[{"key": "A"}]' > "$W/bws/novalue.json"
for p in garbage strings novalue; do
  run --project "$p" >"$W/g.out" 2>&1 && fail "$p: accepted"
  grep -q 'not a JSON list of secrets' "$W/g.out" || fail "$p: $(cat "$W/g.out")"
  grep -q 'hunter2' "$W/g.out" && fail "$p: the error shows a secret"
done

echo "== --out refuses a directory before reading anything =="
mkdir "$W/outdir"
: > "$W/bws/argv.log"
bad "is a directory"  --access-token-file "$W/token" --project env --out "$W/outdir"
[ -z "$(ls -A "$W/outdir")" ] || fail "secrets were left inside the directory: $(ls -A "$W/outdir")"
bad "does not exist"  --access-token-file "$W/token" --project env --out "$W/nonesuch/prod.env"
bad "is a directory"  --access-token-file "$W/token" --project env --out "$W/newdir/"
[ ! -s "$W/bws/argv.log" ] || fail "secrets were read before --out was checked"

echo "PASS"
