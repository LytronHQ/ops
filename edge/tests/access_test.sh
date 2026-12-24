#!/usr/bin/env bash
# access_test.sh — run edge.sh access against a stub Cloudflare API and check
# the things that are expensive to get wrong in production.
#
#   access/tests/access_test.sh
#
# What it asserts:
#   1. a first run creates the app, ONE non_identity policy and the tokens, and
#      prints every secret
#   2. a re-run creates nothing and prints no secret it cannot know
#   3. a run managing only some tokens keeps the others in the policy — and
#      drops a token that no longer exists
#   4. rotation is scoped to the tokens named
#   5. a run that dies after minting still prints what it minted
#   6. an extra policy on the application is refused
#   9. a REUSABLE policy is updated at the account-level endpoint (the app
#      endpoint refuses it), keeping its tokens
#  10. a failure in a call whose stdout is redirected still hands the minted
#      secret to the caller
#   7. bad input is refused before any API call
#   8. the API token is read from --api-token-file (a file or stdin) and sent,
#      and never appears in curl's arguments
#  11. a deleted token that is last in the policy does not stop the run
#  12. --rotate matches whole names: "ci backup" does not rotate "ci"
#  13. two policies with the managed name, an extra policy and an include rule
#      that is not a service token are refused BEFORE anything is changed
#  14. an update keeps the policy's require, exclude and other settings
#  15. tokens, applications and policies on later pages are found, with and
#      without a page count in the reply
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/../edge.sh"
STATE="$(mktemp -d)"
trap 'rm -rf "$STATE"; [ -n "${STUB_PID:-}" ] && kill "$STUB_PID" 2>/dev/null || true' EXIT

PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"
printf 'stub-api-token\n' > "$STATE/api-token"
python3 "$HERE/cloudflare_access_stub.py" "$PORT" "$STATE" stub-api-token &
STUB_PID=$!
for _ in $(seq 1 50); do
  curl -fsS "http://127.0.0.1:${PORT}/health" >/dev/null 2>&1 && break
  sleep 0.1
done

# curl through a shim that records its arguments, to prove the token is not one.
mkdir -p "$STATE/bin"
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s/curl.argv"\nexec %s "$@"\n' "$STATE" "$(command -v curl)" > "$STATE/bin/curl"
chmod +x "$STATE/bin/curl"

run() { # extra flags as args; stdout only
  PATH="$STATE/bin:$PATH" bash "$SCRIPT" access --api-base "http://127.0.0.1:${PORT}" --api-token-file "$STATE/api-token" \
    --account-id acct --hostname api.test.local "$@" 2>"$STATE/stderr"
}

count() { python3 -c "import json;print(len(json.load(open('$STATE/$1.json'))))"; }
token_id() { python3 -c "
import json
print([t['id'] for t in json.load(open('$STATE/tokens.json')).values() if t['name']=='$1'][0])"; }
policy_ids() { python3 -c "
import json
p = list(json.load(open('$STATE/policies.json')).values())[0]
print(' '.join(sorted(i['service_token']['token_id'] for i in p['include'])))"; }

fail() { echo "FAIL: $*" >&2; exit 1; }

echo "== the default is one token named after the application =="
out="$(run)"
grep -q '^CF_ACCESS_CLIENT_ID_API_TEST_LOCAL_CLIENT=' <<<"$out"     || fail "no client id for the default token: $out"
grep -q '^CF_ACCESS_CLIENT_SECRET_API_TEST_LOCAL_CLIENT=' <<<"$out" || fail "no secret for the default token"
[ "$(count apps)" = "1" ] && [ "$(count policies)" = "1" ] || fail "expected one app and one policy"
[ -s "$STATE/curl.argv" ] || fail "the curl argv shim recorded nothing"
grep -q stub-api-token "$STATE/curl.argv" && fail "the API token appeared in curl's arguments"

echo "== a first run with named tokens prints every secret =="
out="$(run --token ci --token backup)"
for n in CI BACKUP; do
  grep -q "^CF_ACCESS_CLIENT_ID_${n}=" <<<"$out"     || fail "no client id for $n"
  grep -q "^CF_ACCESS_CLIENT_SECRET_${n}=" <<<"$out" || fail "no secret for $n"
done
[ "$(count tokens)" = "3" ] || fail "expected 3 tokens, got $(count tokens)"

echo "== the policy: one, non_identity, every token =="
python3 - "$STATE" <<'PY' || fail "policy shape is wrong"
import json, sys
ps = list(json.load(open(sys.argv[1] + '/policies.json')).values())
assert len(ps) == 1, ps
p = ps[0]
assert p['decision'] == 'non_identity', p['decision']
ids = [i['service_token']['token_id'] for i in p['include']]
assert len(ids) == 3 and len(set(ids)) == 3, ids
PY

echo "== a re-run creates nothing and prints no secret =="
out="$(run --token ci --token backup)"
[ "$(count tokens)" = "3" ] && [ "$(count apps)" = "1" ] && [ "$(count policies)" = "1" ] \
  || fail "a re-run created something"
grep -q '^CF_ACCESS_CLIENT_SECRET_' <<<"$out" && fail "a re-run printed a secret it cannot know"
grep -q '^CF_ACCESS_CLIENT_ID_CI=' <<<"$out" || fail "a re-run must still print client ids"

echo "== a run managing one token keeps the others in the policy =="
before="$(policy_ids)"
run --token ci >/dev/null
[ "$(policy_ids)" = "$before" ] || fail "a partial run changed the policy: [$before] -> [$(policy_ids)]"

echo "== ...but drops a token that no longer exists =="
gone="$(token_id backup)"
python3 - "$STATE" "$gone" <<'PY'
import json, sys
path = sys.argv[1] + '/tokens.json'
tokens = json.load(open(path)); del tokens[sys.argv[2]]; json.dump(tokens, open(path, 'w'))
PY
run --token ci >/dev/null
grep -qw "$gone" <<<"$(policy_ids)" && fail "a deleted token is still in the policy"
[ "$(wc -w <<<"$(policy_ids)")" = "2" ] || fail "expected 2 tokens left, have: $(policy_ids)"

echo "== rotation is scoped =="
out="$(run --token ci --token api.test.local-client --rotate ci)"
grep -q '^CF_ACCESS_CLIENT_SECRET_CI=' <<<"$out" || fail "ACCESS_ROTATE=ci did not mint a secret for ci"
grep -q '^CF_ACCESS_CLIENT_SECRET_API_TEST_LOCAL_CLIENT=' <<<"$out" && fail "rotating ci rotated the other token too"

echo "== a run that dies after minting still prints the secret =="
set +e
out="$(run --token fresh --token then-fail)"; rc=$?
set -e
[ "$rc" != "0" ] || fail "a failed mint did not fail the run"
grep -q '^CF_ACCESS_CLIENT_SECRET_FRESH=' <<<"$out" || fail "the secret minted before the failure was lost"
python3 -c "
import json
assert all(t['name'] != 'then-fail' for t in json.load(open('$STATE/tokens.json')).values())" \
  || fail "the stub created the failing token"

echo "== bad input is refused before any API call =="
# Captured first: piped straight into grep, pipefail would report the script's
# (correct) non-zero exit as a failed match.
bad() { # expected-message flags… — must fail before any API call
  local want="$1" out; shift
  out="$(bash "$SCRIPT" access --api-base "http://127.0.0.1:1" "$@" 2>&1 </dev/null)" && fail "accepted: $*"
  grep -q -- "$want" <<<"$out" || fail "$*: expected '$want', got: $out"
}
base=(--hostname x --account-id x --api-token-file "$STATE/api-token")
bad "is not one of the --token names" "${base[@]}" --token a --rotate b
bad "given more than once"           "${base[@]}" --token a --token a
bad "unknown argument '--bogus'"      "${base[@]}" --bogus
bad "--provider 'aws' is not implemented" "${base[@]}" --provider aws
out="$(run --provider cloudflare --token ci)" || fail "--provider cloudflare explicitly failed"
bad "--hostname is required"          --account-id x --api-token-file "$STATE/api-token"
bad "--api-token-file is required"    --hostname x --account-id x
bad "cannot read"                     --hostname x --account-id x --api-token-file /nonexistent
: > "$STATE/empty-token"
bad "is empty"                        --hostname x --account-id x --api-token-file "$STATE/empty-token"

echo "== the API token comes from the file, and a wrong one is rejected =="
printf 'wrong-token' > "$STATE/wrong-token"
bash "$SCRIPT" access --api-base "http://127.0.0.1:${PORT}" --api-token-file "$STATE/wrong-token" \
  --account-id acct --hostname api.test.local --token ci >/dev/null 2>&1 \
  && fail "a wrong API token was accepted — is the token being sent?"
out="$(printf 'stub-api-token' | bash "$SCRIPT" access --api-base "http://127.0.0.1:${PORT}" \
  --api-token-file - --account-id acct --hostname api.test.local --token ci 2>/dev/null)" \
  || fail "--api-token-file - (stdin) did not work"
grep -q '^CF_ACCESS_CLIENT_ID_CI=' <<<"$out" || fail "stdin run printed no client id"

echo "== a reusable policy is updated where Cloudflare allows it =="
# Cloudflare lists a reusable policy under the application but refuses a PUT
# there (error 12130); it has to go to /access/policies/{id}. The stub does the
# same, so a script that only knows the app endpoint fails here.
python3 - "$STATE" <<'PY'
import json, sys
path = sys.argv[1] + '/policies.json'
ps = json.load(open(path))
for p in ps.values():
    p['reusable'] = True
json.dump(ps, open(path, 'w'))
PY
before="$(policy_ids)"
out="$(run --token ci --token reusable-new)" || fail "a run against a reusable policy failed"
grep -q '^CF_ACCESS_CLIENT_SECRET_REUSABLE_NEW=' <<<"$out" || fail "no secret for the token minted against a reusable policy"
python3 - "$STATE" "$(token_id reusable-new)" "$before" <<'PY' || fail "the reusable policy was not updated in place, with every token"
import json, sys
ps = list(json.load(open(sys.argv[1] + '/policies.json')).values())
assert len(ps) == 1, ps
p = ps[0]
assert p.get('reusable') is True, p
assert p.get('updated_via') == 'account', p.get('updated_via')
ids = {i['service_token']['token_id'] for i in p['include']}
assert sys.argv[2] in ids, (sys.argv[2], ids)
assert set(sys.argv[3].split()) <= ids, ('a token was dropped', sys.argv[3], ids)
PY

echo "== a failure inside a redirected call still prints the minted secret =="
# The policy update runs as `cf ... >/dev/null`. Dying in there used to run the
# EXIT trap with that redirection still active, so "printing it anyway" printed
# into /dev/null and the only copy of the secret was gone.
python3 - "$STATE" <<'PY'
import json, sys
path = sys.argv[1] + '/policies.json'
ps = json.load(open(path))
for p in ps.values():
    p['name'] = 'fail-on-update'
json.dump(ps, open(path, 'w'))
PY
set +e
out="$(run --policy-name fail-on-update --token ci --token minted-then-lost)"; rc=$?
set -e
[ "$rc" != "0" ] || fail "a failed policy update did not fail the run"
grep -q '^CF_ACCESS_CLIENT_SECRET_MINTED_THEN_LOST=' <<<"$out" \
  || fail "the secret minted before the failed policy update did not reach the caller: $out"
python3 - "$STATE" <<'PY'
import json, sys
path = sys.argv[1] + '/policies.json'
ps = json.load(open(path))
for p in ps.values():
    p['name'] = 'service-tokens'
json.dump(ps, open(path, 'w'))
PY

echo "== an extra policy is refused =="
python3 - "$STATE" <<'PY'
import json, sys
path = sys.argv[1] + '/policies.json'
ps = json.load(open(path))
app = list(ps.values())[0]['app']
ps['rogue'] = {'id': 'rogue', 'app': app, 'name': 'a-second-door', 'decision': 'allow', 'include': []}
json.dump(ps, open(path, 'w'))
PY
if run --token ci >/dev/null 2>&1; then
  fail "accepted an application with a second policy"
fi

# From here each case has its own application, so none depends on another.
seed() { # name [policy-json…] — an application <name>.test.local with these policies
  python3 - "$STATE" "$@" <<'PY'
import json, sys
state, name, policies = sys.argv[1], sys.argv[2], sys.argv[3:]
def add(kind, items):
    path = f"{state}/{kind}.json"
    d = json.load(open(path)); d.update(items); json.dump(d, open(path, "w"))
add("apps", {name: {"id": name, "name": name, "domain": name + ".test.local"}})
ps = {}
for n, p in enumerate(policies):
    pid = f"{name}-p{n}"
    ps[pid] = {"id": pid, "app": name, "name": "service-tokens", "decision": "non_identity", "include": [], **json.loads(p)}
add("policies", ps)
PY
}
add_tokens() { # name… — tokens that exist already, with id t-<name>
  python3 - "$STATE" "$@" <<'PY'
import json, sys
path = sys.argv[1] + "/tokens.json"
d = json.load(open(path))
for n in sys.argv[2:]:
    tid = "t-" + n.replace(" ", "-"); d[tid] = {"id": tid, "name": n, "client_id": tid + ".access"}
json.dump(d, open(path, "w"))
PY
}
policy() { # id python-assertion on p
  python3 -c "import json; p=json.load(open('$STATE/policies.json'))['$1']; $2"
}
st() { printf '{"service_token": {"token_id": "%s"}}' "$1"; }
state() { cat "$STATE/tokens.json" "$STATE/apps.json" "$STATE/policies.json"; }

echo "== a deleted token last in the policy does not stop the run =="
add_tokens last-kept
seed last "{\"include\": [$(st t-last-kept), $(st deleted-token)]}"
out="$(run --hostname last.test.local --token last-new)" || fail "the run died: [$(cat "$STATE/stderr")]"
policy last-p0 "ids=[i['service_token']['token_id'] for i in p['include']]; assert len(ids)==2 and 't-last-kept' in ids and 'deleted-token' not in ids, ids" \
  || fail "the new token was not admitted, or the deleted one was kept"

echo "== --rotate matches whole names =="
add_tokens "rot" "rot backup"
seed rotate
out="$(run --hostname rotate.test.local --token rot --token "rot backup" --rotate "rot backup")" || fail "rotate: $(cat "$STATE/stderr")"
grep -q '^CF_ACCESS_CLIENT_SECRET_ROT_BACKUP=' <<<"$out" || fail "'rot backup' was not rotated"
grep -q '^CF_ACCESS_CLIENT_SECRET_ROT=' <<<"$out" && fail "--rotate 'rot backup' also rotated 'rot'"
bad "is not one of the --token names" "${base[@]}" --token "a b" --token c --rotate "b c"

echo "== other ways in are refused before anything is changed =="
refused() { # app expected-in-stderr
  local before; before="$(state)"
  run --hostname "$1.test.local" --token "$1-new" >/dev/null && fail "$1: accepted"
  grep -q -- "$2" "$STATE/stderr" || fail "$1: expected '$2', got: $(cat "$STATE/stderr")"
  [ "$(state)" = "$before" ] || fail "$1: a refused run changed something"
}
seed twice '{}' '{"decision": "allow", "include": [{"everyone": {}}]}'
refused twice "twice-p0, twice-p1"
seed extra '{}' '{"name": "another-door", "decision": "allow"}'
refused extra "another-door"
seed door "{\"include\": [$(st t-last-kept), {\"any_valid_service_token\": {}}]}"
refused door "any_valid_service_token"

echo "== an update keeps what this script does not manage =="
extra='"require": [{"geo": {"country_code": "GB"}}], "exclude": [{"ip": {"ip": "192.0.2.0/24"}}], "session_duration": "1h"'
seed keep "{$extra, \"precedence\": 3, \"approval_required\": false, \"created_at\": \"x\"}"
extra="$extra, \"policy_resolution_account_id\": \"other-account\""
seed keep "{$extra, \"precedence\": 3, \"approval_required\": false, \"created_at\": \"x\"}"
run --hostname keep.test.local --token keep-new >/dev/null || fail "keep: $(cat "$STATE/stderr")"
policy keep-p0 "assert p.get('require')==[{'geo':{'country_code':'GB'}}] and p.get('exclude')==[{'ip':{'ip':'192.0.2.0/24'}}] and p.get('session_duration')=='1h' and p.get('policy_resolution_account_id')=='other-account' and p.get('precedence')==3 and 'created_at' not in p and len(p['include'])==1, p" \
  || fail "an update dropped settings of the policy"
seed keepr "{$extra, \"precedence\": 3, \"reusable\": true}"
run --hostname keepr.test.local --token keep-new >/dev/null || fail "keepr: $(cat "$STATE/stderr")"
policy keepr-p0 "assert p.get('require') and p.get('exclude') and p['updated_via']=='account' and 'precedence' not in p, p" \
  || fail "an update of a reusable policy dropped settings, or sent precedence"

echo "== tokens, applications and policies on later pages are found =="
seed paged '{}'
add_tokens on-the-last-page
echo 2 > "$STATE/page_size"
for info in with without; do
  if [ "$info" = without ]; then
    # No page count: only a page that is not full ends the list, so the page
    # size must be the one the script asked for.
    rm "$STATE/page_size"; : > "$STATE/no_result_info"
    # shellcheck disable=SC2046
    add_tokens $(seq -f 'filler-%g' 1 120); add_tokens beyond-100
  fi
  before="$(state)"
  name=on-the-last-page; [ "$info" = with ] || name=beyond-100
  run --hostname paged.test.local --token "$name" >/dev/null || fail "paged ($info): $(cat "$STATE/stderr")"
  [ "$(count tokens)" = "$(python3 -c 'import json,sys; print(len(json.JSONDecoder().raw_decode(sys.stdin.read())[0]))' <<<"$before")" ] \
    || fail "a token on a later page was minted again ($info result_info)"
  [ "$(python3 -c "import json; print(sum(a['domain']=='paged.test.local' for a in json.load(open('$STATE/apps.json')).values()))")" = 1 ] \
    || fail "an application on a later page was created again"
done
rm "$STATE/no_result_info"
echo 1 > "$STATE/page_size"
seed pagedpol '{}' '{"name": "door-on-page-2", "decision": "allow"}'
refused pagedpol "door-on-page-2"
rm "$STATE/page_size"

grep -q stub-api-token "$STATE/curl.argv" && fail "the API token appeared in curl's arguments"

echo "PASS"
