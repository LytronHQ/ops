#!/usr/bin/env bash
# upgrade_test.sh — run container.sh upgrade against a fake docker and a health stub,
# and check the branches that decide whether data survives.
#
#   upgrade/tests/upgrade_test.sh
#
# The fake's every start "migrates" the data (see fake-docker), so a rollback
# that restores only the image, not the data, is caught.
#
# What it asserts:
#   1. a healthy upgrade: new version running, version written, snapshot kept
#   2. a new version that starts, migrates, and is unhealthy: rolled back, and
#      the data is exactly what it was before the upgrade
#   3. a new version that fails to start: rolled back
#   4. a snapshot without the expected file: no upgrade, service restarted
#   5. the service coming back on other storage: stopped loudly
#   6. --app pocketbase: logs in with a password holding a quote, JSON-escaped,
#      and the password never in curl's arguments
#   7. old snapshots pruned to --keep; bad input refused
#   8. a new snapshot directory is 0700 and its archives 0600
#   9. the failure paths of #119: exits after starting, broken or partial
#      snapshots, awkward env files, a shared snapshot directory, a wrong
#      --version-var, secrets in argv, and an interrupted run
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/../container.sh"
W="$(mktemp -d)"
trap 'rm -rf "$W"; [ -n "${STUB_PID:-}" ] && kill "$STUB_PID" 2>/dev/null || true' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$W/bin"; cp "$HERE/fake-docker" "$W/bin/docker"
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s/curl.argv"\nexec %s "$@"\n' "$W" "$(command -v curl)" > "$W/bin/curl"
chmod +x "$W/bin/curl"
export FAKE_DOCKER="$W/docker"
reset() { # version
  rm -rf "$FAKE_DOCKER"; mkdir -p "$FAKE_DOCKER/volumes/vol1"
  echo vol1 > "$FAKE_DOCKER/mount"; echo 1 > "$FAKE_DOCKER/running"; echo "$1" > "$FAKE_DOCKER/version"
  printf 'original data\n' > "$FAKE_DOCKER/volumes/vol1/data.db"
  printf 'APPV=%s\nOTHER=kept\n' "$1" > "$W/app.env"
}

# Health: 200 unless the running version is "unhealthy". PocketBase's login
# endpoint accepts exactly the expected identity and password, sent as JSON.
PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"
python3 - "$PORT" "$FAKE_DOCKER" <<'PY' &
import json, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
port, state = int(sys.argv[1]), sys.argv[2]
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def reply(self, code, body=b"{}"):
        self.send_response(code); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def do_GET(self):
        try: v = open(state + "/version").read().strip()
        except OSError: v = ""
        if self.path.startswith("/api/collections/notes/records"):
            return self.reply(200 if self.headers.get("Authorization") == "tok123" else 401)
        self.reply(503 if v in ("unhealthy", "crashes") else 200)
    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0)
        try: body = json.loads(self.rfile.read(n))
        except ValueError: return self.reply(400)
        ok = body == {"identity": "admin@example.com", "password": 'p"ss #w0rd!'}
        self.reply(200 if ok else 400, b'{"token":"tok123"}' if ok else b"{}")
HTTPServer(("127.0.0.1", port), H).serve_forever()
PY
STUB_PID=$!
for _ in $(seq 1 50); do curl -fsS "http://127.0.0.1:$PORT/" >/dev/null 2>&1 && break; sleep 0.1; done
touch "$W/compose.yml"

run() { PATH="$W/bin:$PATH" bash "$SCRIPT" upgrade --compose "$W/compose.yml" --service app --version-var APPV \
          --env-file "$W/app.env" --data /data --expect data.db --snapshots "$W/snaps" \
          --health-url "http://127.0.0.1:$PORT/health" --health-retries 2 --helper-image fake "$@" 2>"${ERR:-$W/stderr}"; }
data() { cat "$FAKE_DOCKER/volumes/$(cat "$FAKE_DOCKER/mount")/data.db"; }

echo "== a healthy upgrade =="
reset 1.0
run --to 2.0 || fail "upgrade failed: $(cat "$W/stderr")"
[ "$(cat "$FAKE_DOCKER/version")" = 2.0 ] || fail "not running 2.0"
grep -qx 'APPV=2.0' "$W/app.env" && grep -qx 'OTHER=kept' "$W/app.env" || fail "env file: $(cat "$W/app.env")"
[ "$(ls "$W/snaps" | wc -l)" = 1 ] || fail "expected one snapshot"
tar tzf "$W/snaps"/*.tar.gz | grep -q 'data.db' || fail "the snapshot has no data.db"
# A copy of the data must be no more readable than the data (LytronHQ/ops#104).
[ "$(stat -c %a "$W/snaps")" = 700 ] || fail "snapshot directory is $(stat -c %a "$W/snaps"), not 700"
[ "$(stat -c %a "$W/snaps"/*.tar.gz)" = 600 ] || fail "snapshot is $(stat -c %a "$W/snaps"/*.tar.gz), not 600"

echo "== started, migrated, unhealthy: the data is rolled back too =="
reset 2.0
before="$(data)"
run --to unhealthy && fail "an unhealthy version was kept"
[ "$(cat "$FAKE_DOCKER/version")" = 2.0 ] || fail "not back on 2.0"
grep -q "migrated by unhealthy" <<<"$(data)" && fail "the data the bad version migrated was kept: $(data)"
[ "$(data | head -c ${#before})" = "$before" ] || fail "the data was not restored: $(data)"
grep -qx 'APPV=2.0' "$W/app.env" || fail "the env file moved to the failed version"
grep -q "rolled back: 2.0 is healthy" "$W/stderr" || fail "no rollback reported: $(cat "$W/stderr")"

echo "== fails to start: rolled back =="
reset 2.0
run --to broken && fail "a version that would not start was kept"
[ "$(cat "$FAKE_DOCKER/version")" = 2.0 ] && [ "$(cat "$FAKE_DOCKER/running")" = 1 ] || fail "2.0 is not running again"

echo "== a snapshot without the expected file: no upgrade, service restarted =="
reset 2.0
rm "$FAKE_DOCKER/volumes/vol1/data.db"; echo other > "$FAKE_DOCKER/volumes/vol1/other.txt"
run --to 3.0 && fail "upgraded without a usable snapshot"
grep -q "has no data.db" "$W/stderr" || fail "not said: $(cat "$W/stderr")"
[ "$(cat "$FAKE_DOCKER/running")" = 1 ] && [ "$(cat "$FAKE_DOCKER/version")" = 2.0 ] || fail "the service was left stopped"
grep -q "up -d app" "$FAKE_DOCKER/calls" || fail "the service was not started again"

echo "== coming back on other storage: stopped loudly =="
reset 2.0
run --to moves && fail "accepted the service on different storage"
grep -q "moved during the upgrade" "$W/stderr" || fail "not said: $(cat "$W/stderr")"

echo "== --app pocketbase: login with a quoted password, never in argv =="
reset 2.0
printf 'PB_SUPERUSER_EMAIL=admin@example.com\nPB_SUPERUSER_PASSWORD=p"ss #w0rd!\n' > "$W/creds"
: > "$W/curl.argv"
run --to 3.0 --app pocketbase --url "http://127.0.0.1:$PORT" --credentials-file "$W/creds" --health-collection notes --min-snapshot-bytes 1 \
  || fail "pocketbase health failed: $(cat "$W/stderr")"
grep -q 'w0rd' "$W/curl.argv" && fail "the password appeared in curl's arguments"
grep -q 'tok123' "$W/curl.argv" && fail "the auth token appeared in curl's arguments"
printf 'PB_SUPERUSER_EMAIL=admin@example.com\nPB_SUPERUSER_PASSWORD=wrong\n' > "$W/creds"
reset 2.0
run --to 3.0 --app pocketbase --url "http://127.0.0.1:$PORT" --credentials-file "$W/creds" --min-snapshot-bytes 1 \
  && fail "a failed login counted as healthy"

echo "== --keep prunes old snapshots =="
rm -rf "$W/snaps"; reset 1.0
for v in 2 3 4 5; do run --to "$v.0" --keep 2 || fail "upgrade to $v.0: $(cat "$W/stderr")"; sleep 1; done
[ "$(ls "$W/snaps" | wc -l)" = 2 ] || fail "--keep 2 left $(ls "$W/snaps" | wc -l)"

echo "== bad input =="
bad() { local want="$1" out; shift; out="$(PATH="$W/bin:$PATH" bash "$SCRIPT" upgrade "$@" 2>&1)" && fail "accepted: $*"; grep -q -- "$want" <<<"$out" || fail "$*: $out"; }
bad "--to is required"       --compose "$W/compose.yml" --service app --data /d --health-url http://x
bad "--health-url is required" --compose "$W/compose.yml" --service app --to 2 --data /d
bad "is not a version"       --compose "$W/compose.yml" --service app --to 'a b' --data /d --health-url http://x
bad "known applications"     --compose "$W/compose.yml" --service app --to 2 --app wordpress
bad "need --app"             --compose "$W/compose.yml" --service app --to 2 --data /d --health-url http://x --credentials-file "$W/creds"
reset 2.0; rm "$W/app.env"
bad "current version is unknown" --compose "$W/compose.yml" --service app --to 3 --data /d --health-url http://x

set +e
# Each check below is independent, so all of them report before the suite fails.
FAILED=0
check() { local what="$1"; shift; if ! "$@"; then echo "FAIL: $what" >&2; FAILED=1; fi; }
up_on() { [ "$(cat "$FAKE_DOCKER/running")" = 1 ] && [ "$(cat "$FAKE_DOCKER/version")" = "$1" ]; }

echo "== exits right after starting: rolled back =="
rm -rf "$W/snaps"; reset 2.0; before="$(data)"
run --to crashes; rc=$?
check "a crashed version: exit $rc" [ "$rc" != 0 ]
check "a crashed version is not rolled back: $(cat "$W/stderr")" up_on 2.0
check "data not restored after a crash" eval '! grep -q "migrated by crashes" <<<"$(data)"'

echo "== a truncated snapshot stops the upgrade before it starts =="
rm -rf "$W/snaps"; reset 2.0; touch "$FAKE_DOCKER/truncate-snapshot"
run --to unhealthy --expect data.db
check "upgraded on a truncated snapshot: $(cat "$W/stderr")" eval '! grep -q "up -d app.*unhealthy\|starting app unhealthy" "$W/stderr"'
check "data lost" eval 'grep -q "original data" <<<"$(data)"'
check "not back up" up_on 2.0

echo "== a failed snapshot leaves no partial archive =="
rm -rf "$W/snaps"; reset 2.0; touch "$FAKE_DOCKER/fail-snapshot"
run --to 3.0
check "partial archive kept: $(ls "$W/snaps")" [ -z "$(ls "$W/snaps")" ]
check "not back up after a failed snapshot" up_on 2.0

echo "== an env file without a final newline =="
rm -rf "$W/snaps"; reset 1.0; printf 'OTHER=kept\nAPPV=1.0' > "$W/app.env"
run --to 2.0; check "upgrade with no final newline: $(cat "$W/stderr")" up_on 2.0
reset 1.0; printf 'APPV=1.0\nLASTVAR=vol-name' > "$W/app.env"
run --to 2.0; check "the last line without a newline never reached compose" grep -qx vol-name "$FAKE_DOCKER/lastvar"
reset 1.0; printf 'SECRET=hunter2' > "$W/app.env"
run --from 1.0 --to 2.0
check "version glued onto the last line: $(cat "$W/app.env")" grep -qx 'SECRET=hunter2' "$W/app.env"
check "version not written" grep -qx 'APPV=2.0' "$W/app.env"

echo "== inline comment, and a current version that is not one =="
reset 1.0; printf 'APPV=1.0 # pinned\n' > "$W/app.env"
run --to 2.0; check "inline comment: $(cat "$W/stderr")" up_on 2.0
reset 1.0; printf 'APPV=1.0;touch %s/INJECTED;true\n' "$W" > "$W/app.env"
# No slash in the value: with one, the snapshot's file name is invalid and the
# old script failed before it could run anything.
printf 'APPV=1.0;touch INJECTED;true\n' > "$W/app.env"
cd "$W"; run --to 2.0; rc=$?; cd "$OLDPWD"
check "a shell command accepted as the current version" [ "$rc" != 0 ]
check "the env file's value was executed" [ ! -e "$W/INJECTED" ]

echo "== another service's snapshots in a shared directory =="
rm -rf "$W/snaps"; mkdir "$W/snaps"; reset 1.0
touch -d '2 days ago' "$W/snaps/app-worker-20260101T000000Z-1.tar.gz" "$W/snaps/app-worker-20260102T000000Z-1.tar.gz"
run --to 2.0 --keep 1
check "another service's snapshots pruned: $(ls "$W/snaps")" [ "$(ls "$W/snaps" | grep -c worker)" = 2 ]

echo "== a --version-var the compose file does not use =="
reset 1.0; printf 'APPV=1.0\n' > "$W/app.env"
run --from 1.0 --to 2.0 --version-var WRONG; rc=$?
check "reported an upgrade that changed nothing" [ "$rc" != 0 ]
check "the service was stopped for it" eval '! grep -q " stop " "$FAKE_DOCKER/calls"'

echo "== env-file secrets stay off command lines =="
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s/env.argv"\nexec /usr/bin/env "$@"\n' "$W" > "$W/bin/env"; chmod +x "$W/bin/env"
reset 1.0; printf 'APPV=1.0\nAPP_SECRET=s3cr3t-value\nEPOCH_API_KEY=s3cr3t-epoch\nBASHFUL_SECRET=s3cr3t-bash\nUID=1000\n' > "$W/app.env"; : > "$W/env.argv"
run --to 2.0; check "upgrade with a UID line: $(cat "$W/stderr")" up_on 2.0
check "a secret reached env's arguments" eval '! grep -q s3cr3t "$W/env.argv"'
rm "$W/bin/env"

echo "== interrupted: the service is not left down =="
reset 2.0; touch "$FAKE_DOCKER/kill-in-snapshot"
run --to 3.0; rc=$?
check "interrupted snapshot reported success" [ "$rc" != 0 ]
check "left down after an interrupt during the snapshot" up_on 2.0
reset 2.0; before="$(data)"
run --to interrupted; rc=$?
check "interrupted upgrade reported success" [ "$rc" != 0 ]
check "not rolled back after an interrupt: $(cat "$W/stderr")" up_on 2.0
check "data not restored after an interrupt" eval '! grep -q "migrated by interrupted" <<<"$(data)"'

echo "== the terminal goes away during the health wait: still rolled back =="
rm -rf "$W/snaps"; reset 2.0; rm -f "$W/err.fifo"; mkfifo "$W/err.fifo"
sed '/starting app unhealthy/q' "$W/err.fifo" >/dev/null &
reader=$!
ERR="$W/err.fifo" run --to unhealthy
wait "$reader"
check "not rolled back once stderr was gone" up_on 2.0
check "data not restored once stderr was gone" eval '! grep -q "migrated by unhealthy" <<<"$(data)"'

echo "== a signal after part of the archive is written =="
rm -rf "$W/snaps"; reset 2.0; touch "$FAKE_DOCKER/kill-mid-snapshot"
run --to 3.0
check "partial archive kept after a signal: $(ls "$W/snaps")" [ -z "$(ls "$W/snaps")" ]
check "not back up" up_on 2.0

echo "== env-file names that are also the script's =="
reset 1.0; printf 'APPV=1.0\nCOMPOSE=other.yml\nkv=abc\nfixed=abc\nGROUPS=g\n' > "$W/app.env"
run --to 2.0; check "upgrade with COMPOSE/kv/fixed lines: $(cat "$W/stderr")" up_on 2.0
check "an env-file line changed the compose file used" eval '! grep -q "other.yml" "$FAKE_DOCKER/calls"'

echo "== the snapshot is only readable inside the helper (non-root, docker group) =="
printf '#!/bin/sh\ncase "$1" in tzf) [ -n "${IN_HELPER:-}" ] || exit 2 ;; esac\nexec %s "$@"\n' "$(command -v tar)" > "$W/bin/tar"; chmod +x "$W/bin/tar"
rm -rf "$W/snaps"; reset 2.0
run --to 3.0; check "refused a snapshot the host cannot read: $(cat "$W/stderr")" up_on 3.0
rm "$W/bin/tar"

echo "== a service behind a compose profile =="
rm -rf "$W/snaps"; reset 1.0; touch "$FAKE_DOCKER/profiled"
run --from 1.0 --to 2.0; check "a profiled service refused: $(cat "$W/stderr")" up_on 2.0

echo "== a second # in a comment =="
reset 1.0; printf 'APPV=1.0 # pinned # by me\n' > "$W/app.env"
run --to 2.0; check "two # in the comment: $(cat "$W/stderr")" up_on 2.0

[ "$FAILED" = 0 ] || exit 1
echo "PASS"
