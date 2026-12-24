#!/usr/bin/env bash
#
# edge.sh — how traffic reaches a service from outside: a tunnel to it, and a
# gate in front of it that only lets machines with a service token through.
#
# platforms: linux
#
#   ./edge.sh tunnel --hostname app.example.com --origin http://app:8080 …
#   ./edge.sh access --hostname app.example.com --token ci …
#   ./edge.sh <action> --help        every option of that action
#
# Actions:
#   tunnel   make a private service reachable at a hostname without opening a
#            port, and print the connector token
#   access   put an Access application with one Service Auth policy and its
#            service tokens in front of a hostname, and print the tokens
#
# Providers: cloudflare (Cloudflare Tunnel, Cloudflare Access), the default.
#
# One file for both, so one fetch and one checksum cover the whole edge.
set -euo pipefail
shopt -s inherit_errexit

# ============================================================================
# edge.sh tunnel
# ============================================================================

help_tunnel() {
cat <<'HELP_END'
edge.sh tunnel — make a private service reachable at a hostname through a tunnel,
without opening a port: create, or find, the tunnel, point its ingress at the
service, publish the hostname, and print the connector token. Idempotent;
safe to re-run. With edge.sh access in front, only machines holding a service
token get through.


  ./edge.sh tunnel --hostname app.example.com --origin http://app:8080 \
    --account-id <id> --api-token-file ~/.config/cloudflare/token

  # with stdout saved to tunnel.env, wherever the connector runs. The token goes
  # in the environment: as --token it would be in argv, readable through ps.
  docker run --env-file tunnel.env cloudflare/cloudflared:latest \
    tunnel --no-autoupdate run

Prints `TUNNEL_TOKEN=<token>` on stdout and nothing else; progress goes to
stderr. The token lets anyone run a connector for this tunnel: store it as a
secret, never in a log.

Providers: cloudflare (Cloudflare Tunnel). The API token needs Cloudflare
Tunnel Edit (account) and DNS Edit (zone).

Options — every input is one; nothing is read from the environment:
  --provider <name>        cloudflare (the default, and the only one so far)
  --hostname <host>        the public name, e.g. app.example.com (required)
  --origin <url>           where the connector sends traffic, e.g.
                           http://app:8080 (required). See "The origin" below
  --account-id <id>        Cloudflare account id (required)
  --api-token-file <path>  file holding the API token, or - for stdin
                           (required). A file, never a value: argv is
                           readable by every user through ps
  --zone <name>            the DNS zone (default: found from the hostname)
  --name <name>            the tunnel's name (default: the hostname)
  --replace-dns            delete the A, AAAA and CNAME records at the hostname
                           that are not this tunnel's, the only types a CNAME
                           conflicts with. Without it, such a record stops the
                           run before anything is created. MX, TXT and other
                           records are always kept
  --api-base <url>         API base URL (default Cloudflare's; tests use a stub)
  -h, --help               this text

A tunnel can carry several hostnames: run once per hostname with the same
--name. The tunnel's other ingress rules and settings are kept; only the rule
for --hostname is added or changed. A tunnel configured by a local YAML file is
refused, and so is a hostname delegated elsewhere with NS records.

The origin. It is resolved where the connector runs, not here. When the
connector is a container beside the service, use the service's container
name (http://app:8080): Docker's DNS resolves it on their shared network.
The host's private address looks equivalent and is not — the traffic leaves
the container from the Docker bridge and meets the host firewall, which, if
it only allows the private subnet to that port, drops it: every request
times out while the service answers fine from the host itself.

Needs curl and jq (and bash 4.4+). Runs on a workstation or in CI.
HELP_END
}

action_tunnel() {

log() { echo "$*" >&2; }
die() { echo "error: $*" >&2; exit 1; }
usage() { help_tunnel; }

PROVIDER="cloudflare" HOSTNAME_="" ORIGIN="" ACCOUNT_ID="" TOKEN_FILE="" ZONE="" NAME=""
REPLACE_DNS=0 API="https://api.cloudflare.com/client/v4"
while [ $# -gt 0 ]; do
  case "$1" in --*=*) set -- "${1%%=*}" "${1#*=}" "${@:2}" ;; esac
  case "$1" in
    --provider|--hostname|--origin|--account-id|--api-token-file|--zone|--name|--api-base)
      [ $# -ge 2 ] && [ -n "$2" ] || die "$1 needs a value (try --help)" ;;
  esac
  case "$1" in
    --provider)       PROVIDER="$2"; shift 2 ;;
    --hostname)       HOSTNAME_="${2%.}"; shift 2 ;;
    --origin)         ORIGIN="$2"; shift 2 ;;
    --account-id)     ACCOUNT_ID="$2"; shift 2 ;;
    --api-token-file) TOKEN_FILE="$2"; shift 2 ;;
    --zone)           ZONE="${2%.}"; shift 2 ;;
    --name)           NAME="$2"; shift 2 ;;
    --replace-dns)    REPLACE_DNS=1; shift ;;
    --api-base)       API="$2"; shift 2 ;;
    -h|--help)        usage; exit 0 ;;
    *)                die "unknown argument '$1' (try --help)" ;;
  esac
done
case "$PROVIDER" in
  cloudflare) ;;
  *) die "--provider '$PROVIDER' is not implemented. Implemented: cloudflare" ;;
esac
[ -n "$HOSTNAME_" ]  || die "--hostname is required (e.g. app.example.com)"
[[ "$HOSTNAME_" =~ ^[a-zA-Z0-9]([a-zA-Z0-9.-]*[a-zA-Z0-9])?\.[a-zA-Z]{2,}$ ]] || die "--hostname '$HOSTNAME_' is not a hostname"
[ -n "$ORIGIN" ]     || die "--origin is required (e.g. http://app:8080)"
[[ "$ORIGIN" =~ ^(https?|tcp|ssh|rdp|unix)://. ]] || die "--origin '$ORIGIN' is not a URL (http://app:8080)"
[ -n "$ACCOUNT_ID" ] || die "--account-id is required"
[ -n "$TOKEN_FILE" ] || die "--api-token-file is required (a file, or - for stdin)"
NAME="${NAME:-$HOSTNAME_}"

if [ "$TOKEN_FILE" = "-" ]; then
  API_TOKEN="$(cat)"
else
  [ -r "$TOKEN_FILE" ] || die "--api-token-file: cannot read $TOKEN_FILE"
  API_TOKEN="$(cat "$TOKEN_FILE")"
fi
API_TOKEN="${API_TOKEN%%[[:space:]]}"
[ -n "$API_TOKEN" ] || die "--api-token-file: $TOKEN_FILE is empty"
command -v jq >/dev/null || die "missing jq"
command -v curl >/dev/null || die "missing curl"

# cf_raw METHOD PATH [json] — the reply as it is. The token reaches curl through
# a file descriptor, never its argv.
cf_raw() {
  local method="$1" path="$2" body="${3:-}" args=()
  # The body goes on stdin: a tunnel's whole configuration can be larger than
  # one argument may be.
  [ -z "$body" ] || args=(-H 'Content-Type: application/json' -d @-)
  curl -sS -X "$method" "$API$path" \
    -H @<(printf 'Authorization: Bearer %s\n' "$API_TOKEN") "${args[@]}" <<<"$body"
}
# cf METHOD PATH [json] — fail loudly on API errors, which come back inside a
# 200 body as {"success": false, "errors": [...]}.
cf() {
  local out
  out="$(cf_raw "$@")"
  jq -e '.success == true' >/dev/null <<<"$out" \
    || die "Cloudflare API $1 $2: $(jq -c '.errors // .' <<<"$out" 2>/dev/null || echo "$out")"
  echo "$out"
}

# cf_list PATH — every page of a list, as {"result": [...]}. Only the first page
# used to be read, so whatever was on the second did not exist: a token there
# was minted again (LytronHQ/ops#125). Not every endpoint says how many pages
# there are, so without a total the first page that is not full is the last.
cf_list() {
  local path="$1" sep='?' page=1 size=100 all='[]' out more
  case "$path" in *\?*) sep='&' ;; esac
  while :; do
    out="$(cf GET "${path}${sep}page=${page}&per_page=${size}")"
    all="$(printf '%s\n%s\n' "$all" "$out" | jq -cs '.[0] + (.[1].result // [])')"
    more="$(jq -r --argjson page "$page" --argjson size "$size" '
      (.result_info // {}) as $i | (.result // [] | length) as $n
      | if $n == 0 then false
        elif ($i.total_pages // 0) > 0 then $page < $i.total_pages
        elif ($i.total_count // 0) > 0 then $page * ($i.per_page // $size) < $i.total_count
        else $n >= $size end' <<<"$out")"
    [ "$more" = true ] || break
    page=$((page + 1))
    # An endpoint that ignored "page" would otherwise be read for ever.
    [ "$page" -le 1000 ] || die "Cloudflare API GET $path: more than 1000 pages"
  done
  jq -c '{result: .}' <<<"$all"
}
uri() { jq -rn --arg s "$1" '$s | @uri'; }

# --- the zone ---------------------------------------------------------------------
# Not given: the longest suffix of the hostname that is a zone this token sees,
# so app.eu.example.com finds eu.example.com if that is delegated, else
# example.com.
if [ -n "$ZONE" ]; then
  ZONE_ID="$(cf GET "/zones?name=$(uri "$ZONE")" | jq -r '.result[0].id // empty')"
  [ -n "$ZONE_ID" ] || die "zone '$ZONE' not found (is the DNS Edit permission scoped to it?)"
else
  # The hostname itself first — a tunnel can sit on a zone's apex — then each
  # shorter suffix down to two labels.
  candidate="$HOSTNAME_" ZONE_ID=""
  while :; do
    ZONE_ID="$(cf GET "/zones?name=$(uri "$candidate")" | jq -r '.result[0].id // empty')"
    if [ -n "$ZONE_ID" ]; then ZONE="$candidate"; break; fi
    [[ "$candidate" == *.*.* ]] || break
    candidate="${candidate#*.}"
  done
  [ -n "$ZONE_ID" ] || die "no zone found for $HOSTNAME_ — pass --zone, or check the token's DNS Edit scope"
fi
log "· zone $ZONE"

# --- the tunnel, found by name ----------------------------------------------------
# is_deleted=false: a deleted tunnel keeps its name and would shadow the lookup.
TUNNEL="$(cf GET "/accounts/${ACCOUNT_ID}/cfd_tunnel?name=$(uri "$NAME")&is_deleted=false")"
TUNNEL_ID="$(jq -r '.result[0].id // empty' <<<"$TUNNEL")"

# --- the tunnel's configuration, read BEFORE anything is changed ------------------
# The API only replaces a configuration whole. Writing one with just this
# hostname in it took every other hostname on the tunnel offline
# (LytronHQ/ops#125), so what is there is read first and merged into.
CONFIG='{}'
if [ -n "$TUNNEL_ID" ]; then
  LOCAL="tunnel $NAME ($TUNNEL_ID) is configured by a YAML file where it runs, which this would override. Nothing was changed. Add the hostname to that file, or pass another --name."
  [ "$(jq -r '.result[0].config_src // empty' <<<"$TUNNEL")" != local ] || die "$LOCAL"
  RAW="$(cf_raw GET "/accounts/${ACCOUNT_ID}/cfd_tunnel/${TUNNEL_ID}/configurations")"
  if jq -e '.success == true' >/dev/null 2>&1 <<<"$RAW"; then
    [ "$(jq -r '.result | objects | .source // empty' <<<"$RAW")" != local ] || die "$LOCAL"
    CONFIG="$(jq -c '(.result | objects | .config) // {}' <<<"$RAW")"
    [ -n "$CONFIG" ] || CONFIG='{}'
  # The tunnel was found just above, so "not found" can only be about its
  # configuration: a run that died between creating the tunnel and configuring it.
  elif ! jq -e '[.errors[]?.message // "" | test("not found"; "i")] | any' >/dev/null 2>&1 <<<"$RAW"; then
    die "could not read the configuration of tunnel $NAME: $(jq -c '.errors // .' <<<"$RAW" 2>/dev/null || echo "$RAW"). Nothing was changed."
  fi
fi

# This hostname's rule, changed in place or added. Rules match top down, so it
# must come before the first one that would catch the hostname anyway: a wildcard
# or the catch-all. A rule with a path is a separate route and is left alone. The
# catch-all 404 is required: a configuration without one is rejected.
# warp-routing is read-only in the API.
NEW_CONFIG="$(jq -c --arg h "$HOSTNAME_" --arg o "$ORIGIN" '
  def pathless: (.path // "") == "";
  def host: (.hostname // "") | ascii_downcase;
  ($h | ascii_downcase) as $want
  | def catches: pathless and (host as $r | $r == "" or $r == "*"
      or (($r | startswith("*.")) and ($want | endswith($r[1:]))));
  (.ingress // []) as $rules
  | ([$rules | to_entries[] | select(.value | pathless and host == $want) | .key][0]) as $at
  | ((if $at == null then {hostname: $h} else $rules[$at] end) + {service: $o}) as $rule
  | (if $at == null then $rules else $rules[:$at] + $rules[$at + 1:] end) as $rest
  | ([$rest | to_entries[] | select(.value | catches) | .key][0] // ($rest | length)) as $limit
  | ([$at // $limit, $limit] | min) as $pos
  | ($rest[:$pos] + [$rule] + $rest[$pos:]) as $merged
  | del(."warp-routing")
  | .ingress = $merged
      + (if ($merged[-1] | pathless and (host == "" or host == "*")) then [] else [{service: "http_status:404"}] end)
  ' <<<"$CONFIG")"
OTHER_RULES="$(jq -r --arg h "$HOSTNAME_" '[.ingress[]? | select((.hostname // "") != "")
  | select((.hostname | ascii_downcase) != ($h | ascii_downcase) or (.path // "") != "")
  | .hostname + (if (.path // "") == "" then "" else " (path \(.path))" end)] | join(", ")' <<<"$CONFIG")"

# --- DNS, checked BEFORE anything is created --------------------------------------
# A record already at this name that is not this tunnel's CNAME is someone's —
# the original of this script replaced it silently, A records included. Refuse
# unless told, and refuse before creating a tunnel, so a refusal changes nothing.
#
# Only A, AAAA and CNAME conflict with the CNAME this creates. --replace-dns used
# to delete every record at the name, mail (MX) and verification (TXT) included
# (LytronHQ/ops#125). NS is the exception: Cloudflare refuses a CNAME beside it,
# and it means the name is delegated, which --replace-dns does not cover. At the
# zone's own name NS is not a delegation, so the API is left to judge.
ALL_RECORDS="$(cf_list "/zones/${ZONE_ID}/dns_records?name=$(uri "$HOSTNAME_")")"
DELEGATED="$(jq -r '[.result[] | select(.type == "NS") | .content] | join(", ")' <<<"$ALL_RECORDS")"
if [ -n "$DELEGATED" ] && [ "${HOSTNAME_,,}" != "${ZONE,,}" ]; then
  die "$HOSTNAME_ is delegated with NS records ($DELEGATED), and a CNAME cannot be created beside them. Nothing was changed. Remove them yourself if the delegation is no longer used, or pick another hostname."
fi
RECORDS="$(jq -c '{result: [.result[] | select(.type | IN("A", "AAAA", "CNAME"))]}' <<<"$ALL_RECORDS")"
KEPT_RECORDS="$(jq -r '[.result[] | .type | select(IN("A", "AAAA", "CNAME") | not)] | unique | join(", ")' <<<"$ALL_RECORDS")"
mine() { # record-json -> true when it is the CNAME of THIS tunnel
  [ -n "$TUNNEL_ID" ] && jq -e --arg t "${TUNNEL_ID}.cfargotunnel.com" '.type == "CNAME" and .content == $t' >/dev/null <<<"$1"
}
FOREIGN="$(jq -c '.result[]' <<<"$RECORDS" | while read -r r; do mine "$r" || jq -r '"\(.type) \(.content)"' <<<"$r"; done)"
if [ -n "$FOREIGN" ] && [ "$REPLACE_DNS" != 1 ]; then
  die "$HOSTNAME_ already has DNS records that are not this tunnel's: $(tr '\n' ';' <<<"$FOREIGN" | sed 's/;$//; s/;/; /g'). Nothing was changed. Pass --replace-dns to replace them."
fi

if [ -n "$TUNNEL_ID" ]; then
  log "· tunnel $NAME exists ($TUNNEL_ID)"
else
  log "==> creating tunnel $NAME"
  # config_src=cloudflare: remotely managed, so the ingress lives in the API and
  # the connector needs nothing but the token.
  TUNNEL_ID="$(cf POST "/accounts/${ACCOUNT_ID}/cfd_tunnel" \
    "$(jq -nc --arg n "$NAME" '{name: $n, config_src: "cloudflare"}')" | jq -r '.result.id')"
  log "   created ($TUNNEL_ID)"
fi

# --- ingress ------------------------------------------------------------------------
log "==> ingress: $HOSTNAME_ -> $ORIGIN"
[ -z "$OTHER_RULES" ] || log "· keeping the tunnel's other rules: $OTHER_RULES"
cf PUT "/accounts/${ACCOUNT_ID}/cfd_tunnel/${TUNNEL_ID}/configurations" \
  "$(jq -c '{config: .}' <<<"$NEW_CONFIG")" >/dev/null

# --- DNS ----------------------------------------------------------------------------
# Proxied, always: an unproxied record would publish the tunnel's address and
# skip everything Cloudflare puts in front of it, Access included.
TARGET="${TUNNEL_ID}.cfargotunnel.com"
BODY="$(jq -nc --arg n "$HOSTNAME_" --arg c "$TARGET" '{type: "CNAME", name: $n, content: $c, proxied: true, comment: "edge.sh tunnel"}')"
[ -z "$KEPT_RECORDS" ] || log "· keeping the other records at $HOSTNAME_: $KEPT_RECORDS"
OURS=""
while read -r r; do
  [ -n "$r" ] || continue
  id="$(jq -r .id <<<"$r")"
  if jq -e --arg t "$TARGET" '.type == "CNAME" and .content == $t' >/dev/null <<<"$r"; then
    OURS="$id"
  else
    # Only reached with --replace-dns. A CNAME cannot sit beside an A, AAAA or
    # another CNAME of the same name, so every one goes, not just the first.
    log "==> removing $(jq -r '"\(.type) \(.content)"' <<<"$r") at $HOSTNAME_ (--replace-dns)"
    cf DELETE "/zones/${ZONE_ID}/dns_records/${id}" >/dev/null
  fi
done < <(jq -c '.result[]' <<<"$RECORDS")
if [ -n "$OURS" ]; then
  log "· DNS $HOSTNAME_ -> $TARGET (made proxied if it was not)"
  cf PUT "/zones/${ZONE_ID}/dns_records/${OURS}" "$BODY" >/dev/null
else
  log "==> creating DNS $HOSTNAME_ -> $TARGET"
  cf POST "/zones/${ZONE_ID}/dns_records" "$BODY" >/dev/null
fi

TOKEN="$(cf GET "/accounts/${ACCOUNT_ID}/cfd_tunnel/${TUNNEL_ID}/token" | jq -r '.result // empty')"
[ -n "$TOKEN" ] || die "the tunnel exists but no connector token was returned"
log "==> done. The tunnel is DOWN until a connector runs with this token."
echo "TUNNEL_TOKEN=${TOKEN}"
}

# ============================================================================
# edge.sh access
# ============================================================================

help_access() {
cat <<'HELP_END'
edge.sh access — gate a hostname so only machines holding a service token get
through. Idempotent; safe to re-run. Replaces the dashboard walkthrough.


Providers: cloudflare (Cloudflare Access) — creates, or finds, the Access
application, ONE Service Auth policy, and the service tokens it admits.
The capability is the name; the vendor is a --provider, the way the OS is
for server.sh harden. Another provider is another branch here, not another script.

  ./edge.sh access --hostname api.example.com --account-id <id> \
    --api-token-file ~/.config/cloudflare/token --token ci --token backup

  # in CI, the secret on stdin:
  printf '%s' "$CF_API_TOKEN" | ./edge.sh access --api-token-file - …

cloudflare: the API token needs Access: Apps and Policies Write + Access: Service Tokens
Edit (both account-level).

Prints, on stdout, for each --token:
  CF_ACCESS_CLIENT_ID_<NAME>=…
  CF_ACCESS_CLIENT_SECRET_<NAME>=…   ONLY when this run created or rotated it
<NAME> is the token name upper-cased, anything not A-Z0-9 turned into _.
Cloudflare returns a secret exactly once, at creation, so a re-run cannot
reprint it: store what you see, and never redirect a re-run onto the file that
holds the secrets, which would empty it. Everything else goes to stderr.

Options — every input is one; nothing is read from the environment:
  --provider <name>        who provides the gate: cloudflare (the default,
                           and the only one so far)
  --hostname <host>        the hostname to protect (required)
  --account-id <id>        cloudflare: account id (required)
  --api-token-file <path>  file holding the API token, or - for stdin
                           (required). A file, never a value: argv is
                           readable by every user through ps.
  --token <name>           a service token this run manages, created if
                           missing; repeatable (default "<app name>-client")
  --rotate <name>          rotate one of the --token names: a new secret, and
                           the old one stops working immediately; repeatable
  --app-name <name>        application name (default: the hostname)
  --policy-name <name>     policy name (default "service-tokens")
  --session <duration>     application session duration (default "24h")
  --api-base <url>         API base URL (default Cloudflare's; tests use a stub)
  -h, --help               this text

Tokens already in the policy but not named in this run are KEPT, as long as
they still exist. So each consumer can manage its own token from wherever its
secret needs to end up, and one run cannot lock another consumer out. The
policy's other settings (require, exclude, session duration) are kept too.

Refused before anything is changed, and named: another policy on the
application, two policies with the managed name, and an include rule in the
managed policy that is not a service token. Each is another way in.

Needs curl and jq (and bash 4.4+). Runs on a workstation or in CI, not on a
target host.
HELP_END
}

action_access() {
# Without this, set -e does not apply INSIDE $(…): a failed API call in the
# middle of ensure_token let it carry on and return success, and the run went
# on with an empty token id. Found by the test that makes a mint fail.
shopt -s inherit_errexit

log() { echo "$*" >&2; }
die() { echo "error: $*" >&2; exit 1; }
usage() { help_access; }

PROVIDER="cloudflare" HOSTNAME_="" ACCOUNT_ID="" TOKEN_FILE="" APP_NAME="" POLICY_NAME="service-tokens"
SESSION="24h" API="https://api.cloudflare.com/client/v4" TOKENS=() ROTATE=()
while [ $# -gt 0 ]; do
  case "$1" in --*=*) set -- "${1%%=*}" "${1#*=}" "${@:2}" ;; esac
  case "$1" in
    --provider|--hostname|--account-id|--api-token-file|--token|--rotate|--app-name|--policy-name|--session|--api-base)
      [ $# -ge 2 ] && [ -n "$2" ] || die "$1 needs a value (try --help)" ;;
  esac
  case "$1" in
    --provider)       PROVIDER="$2"; shift 2 ;;
    --hostname)       HOSTNAME_="$2"; shift 2 ;;
    --account-id)     ACCOUNT_ID="$2"; shift 2 ;;
    --api-token-file) TOKEN_FILE="$2"; shift 2 ;;
    --token)          TOKENS+=("$2"); shift 2 ;;
    --rotate)         ROTATE+=("$2"); shift 2 ;;
    --app-name)       APP_NAME="$2"; shift 2 ;;
    --policy-name)    POLICY_NAME="$2"; shift 2 ;;
    --session)        SESSION="$2"; shift 2 ;;
    --api-base)       API="$2"; shift 2 ;;
    -h|--help)        usage; exit 0 ;;
    *)                die "unknown argument '$1' (try --help)" ;;
  esac
done
case "$PROVIDER" in
  cloudflare) ;;
  *) die "--provider '$PROVIDER' is not implemented. Implemented: cloudflare" ;;
esac
[ -n "$HOSTNAME_" ]  || die "--hostname is required (e.g. api.example.com)"
[ -n "$ACCOUNT_ID" ] || die "--account-id is required"
[ -n "$TOKEN_FILE" ] || die "--api-token-file is required (a file, or - for stdin)"
APP_NAME="${APP_NAME:-$HOSTNAME_}"
# Default derives from the application, so two applications never share a
# token by accident. They used to, where this came from: a secret is retrievable
# only at creation, so the second application found the first one's token,
# reused it, stored a client id with no secret, and could not authenticate —
# while rotating it to fix one silently broke the other.
[ "${#TOKENS[@]}" -gt 0 ] || TOKENS=("${APP_NAME}-client")
# Compared name by name: matched against the names joined with spaces, --rotate
# "ci backup" also rotated "ci", whose old secret stopped working at once
# (LytronHQ/ops#125).
is_in() { # value items…
  local want="$1" item; shift
  for item in "$@"; do if [ "$item" = "$want" ]; then return 0; fi; done
  return 1
}
# A name given twice was minted twice on a first run.
dup="$(printf '%s\n' "${TOKENS[@]}" | sort | uniq -d | head -1)"
[ -z "$dup" ] || die "--token '$dup' is given more than once"
for r in "${ROTATE[@]}"; do
  is_in "$r" "${TOKENS[@]}" || die "--rotate '$r' is not one of the --token names"
done

if [ "$TOKEN_FILE" = "-" ]; then
  API_TOKEN="$(cat)"
else
  [ -r "$TOKEN_FILE" ] || die "--api-token-file: cannot read $TOKEN_FILE"
  API_TOKEN="$(cat "$TOKEN_FILE")"
fi
API_TOKEN="${API_TOKEN%%[[:space:]]}"
[ -n "$API_TOKEN" ] || die "--api-token-file: $TOKEN_FILE is empty"

command -v jq >/dev/null || die "missing jq"
command -v curl >/dev/null || die "missing curl"

cf() {
  local method="$1" path="$2" body="${3:-}" out args=()
  # The body goes on stdin: a tunnel's whole configuration can be larger than
  # one argument may be.
  [ -z "$body" ] || args=(-H 'Content-Type: application/json' -d @-)
  # The token goes to curl through a file descriptor (-H @file), not as an
  # argument: `-H "Authorization: Bearer …"` put it in curl's argv, readable by
  # every user through ps for as long as each request ran.
  out="$(curl -sS -X "$method" "$API$path" \
    -H @<(printf 'Authorization: Bearer %s\n' "$API_TOKEN") "${args[@]}" <<<"$body")"
  jq -e '.success == true' >/dev/null <<<"$out" \
    || die "Cloudflare API $method $path: $(jq -c '.errors // .' <<<"$out" 2>/dev/null || echo "$out")"
  echo "$out"
}

# cf_list PATH — every page of a list, as {"result": [...]}. Only the first page
# used to be read, so whatever was on the second did not exist: a token there
# was minted again (LytronHQ/ops#125). Not every endpoint says how many pages
# there are, so without a total the first page that is not full is the last.
cf_list() {
  local path="$1" sep='?' page=1 size=100 all='[]' out more
  case "$path" in *\?*) sep='&' ;; esac
  while :; do
    out="$(cf GET "${path}${sep}page=${page}&per_page=${size}")"
    all="$(printf '%s\n%s\n' "$all" "$out" | jq -cs '.[0] + (.[1].result // [])')"
    more="$(jq -r --argjson page "$page" --argjson size "$size" '
      (.result_info // {}) as $i | (.result // [] | length) as $n
      | if $n == 0 then false
        elif ($i.total_pages // 0) > 0 then $page < $i.total_pages
        elif ($i.total_count // 0) > 0 then $page * ($i.per_page // $size) < $i.total_count
        else $n >= $size end' <<<"$out")"
    [ "$more" = true ] || break
    page=$((page + 1))
    # An endpoint that ignored "page" would otherwise be read for ever.
    [ "$page" -le 1000 ] || die "Cloudflare API GET $path: more than 1000 pages"
  done
  jq -c '{result: .}' <<<"$all"
}

var_name() { printf '%s' "$1" | tr '[:lower:]' '[:upper:]' | tr -c 'A-Z0-9' '_'; }

# A minted secret exists exactly once, in this process. Every Cloudflare call
# after the mint can fail, so a first run that died later used to leave a token
# whose secret was gone for good: every re-run took the reuse branch and could
# never recover it. One failed run permanently burned the token.
#
# So whatever has been minted is printed on ANY exit path. A later failure costs
# a re-run rather than a credential; the caller stores what it sees, then honours
# the exit status.
#
# To the stdout the script STARTED with, saved here as fd 3 — not to whatever
# stdout is current when it dies. The policy update is `cf … >/dev/null`; a
# `die` inside it runs this trap with that redirection still in force, and the
# secret went into /dev/null while the log said it was being printed (#85).
OUTPUT="" MINTED=0 EMITTED=0
exec 3>&1
on_exit() {
  local rc=$?
  if [ "$EMITTED" = "0" ] && [ "$MINTED" = "1" ]; then
    log "!! exiting with status $rc AFTER minting a service-token secret."
    log "!! printing it anyway — it cannot be retrieved again."
    printf '%s' "$OUTPUT" >&3
  fi
}
trap on_exit EXIT

# --- what is already there, checked BEFORE anything is changed -----------------
# These checks used to run last, or not at all: a refused run had already minted
# tokens and rewritten the policy (LytronHQ/ops#125).
#
# Access ORs policies, and ORs the include rules inside one, so anything here
# that is not a service token in THE policy is another way past the tokens.
# Refuse rather than remove: someone put it there.
check_policies() { # uses POLICIES
  local others same doors
  others="$(jq -r --arg n "$POLICY_NAME" '[.result[] | select(.name != $n) | .name] | join(", ")' <<<"$POLICIES")"
  [ -z "$others" ] || die "extra policies on this application: ${others}. Access ORs policies, so each one is another way past the service tokens. Remove them and re-run."
  same="$(jq -r --arg n "$POLICY_NAME" '[.result[] | select(.name == $n) | .id] | if length > 1 then join(", ") else empty end' <<<"$POLICIES")"
  [ -z "$same" ] || die "more than one policy on this application is named '$POLICY_NAME': ${same}. Only one can be managed, and Access ORs them, so the others are another way past the service tokens. Remove all but one and re-run."
  doors="$(jq -r '[.result[].include[]? | keys[] | select(. != "service_token")] | unique | join(", ")' <<<"$POLICIES")"
  [ -z "$doors" ] || die "policy '$POLICY_NAME' also includes rules that are not service tokens: ${doors}. Include rules are ORed, so each one is another way past the service tokens. Remove them and re-run."
}

ALL_TOKENS="$(cf_list "/accounts/${ACCOUNT_ID}/access/service_tokens")"
APPS="$(cf_list "/accounts/${ACCOUNT_ID}/access/apps")"
APP_ID="$(jq -r --arg d "$HOSTNAME_" '[.result[] | select(.domain==$d) | .id][0] // empty' <<<"$APPS")"
POLICIES='{"result":[]}'
if [ -n "$APP_ID" ]; then
  POLICIES="$(cf_list "/accounts/${ACCOUNT_ID}/access/apps/${APP_ID}/policies")"
  check_policies
fi

# --- service tokens ----------------------------------------------------------

# ensure_token NAME ROTATE -> "<token_id> <client_id> <client_secret>"; the
# secret is empty when an existing token was reused.
ensure_token() {
  local name="$1" rotate="$2" id cid csec="" res
  id="$(jq -r --arg n "$name" '.result[] | select(.name==$n) | .id' <<<"$ALL_TOKENS" | head -1)"
  if [ -z "$id" ]; then
    log "==> creating service token $name"
    res="$(cf POST "/accounts/${ACCOUNT_ID}/access/service_tokens" \
      "$(jq -nc --arg n "$name" '{name:$n, duration:"forever"}')")"
    id="$(jq -r '.result.id' <<<"$res")"
    cid="$(jq -r '.result.client_id' <<<"$res")"
    csec="$(jq -r '.result.client_secret' <<<"$res")"
  elif [ "$rotate" = "1" ]; then
    log "==> rotating service token $name (the old secret stops working NOW)"
    res="$(cf POST "/accounts/${ACCOUNT_ID}/access/service_tokens/${id}/rotate")"
    cid="$(jq -r '.result.client_id' <<<"$res")"
    csec="$(jq -r '.result.client_secret' <<<"$res")"
  else
    log "· service token $name exists — secret not retrievable (rotate it to mint a new one)"
    cid="$(jq -r --arg n "$name" '.result[] | select(.name==$n) | .client_id' <<<"$ALL_TOKENS" | head -1)"
  fi
  echo "$id $cid $csec"
}

MANAGED_IDS=()
for name in "${TOKENS[@]}"; do
  rotate=0
  if is_in "$name" "${ROTATE[@]}"; then rotate=1; fi
  # Assigned, not `read <<<"$(…)"`: set -e ignores a failed command substitution
  # inside a here-string, so a failed mint used to carry on with an empty id.
  res="$(ensure_token "$name" "$rotate")"
  read -r id cid csec <<<"$res"
  MANAGED_IDS+=("$id")
  v="$(var_name "$name")"
  OUTPUT+="CF_ACCESS_CLIENT_ID_${v}=${cid}"$'\n'
  if [ -n "$csec" ]; then
    OUTPUT+="CF_ACCESS_CLIENT_SECRET_${v}=${csec}"$'\n'
    MINTED=1
  fi
done

# --- application --------------------------------------------------------------
if [ -z "$APP_ID" ]; then
  log "==> creating Access application for $HOSTNAME_"
  body="$(jq -nc --arg n "$APP_NAME" --arg d "$HOSTNAME_" --arg s "$SESSION" \
    '{name:$n, domain:$d, type:"self_hosted", session_duration:$s}')"
  res="$(cf POST "/accounts/${ACCOUNT_ID}/access/apps" "$body")"
  APP_ID="$(jq -r '.result.id' <<<"$res")"
  POLICIES="$(cf_list "/accounts/${ACCOUNT_ID}/access/apps/${APP_ID}/policies")"
  check_policies
else
  log "· Access application for $HOSTNAME_ exists ($APP_ID)"
fi

# --- policy -------------------------------------------------------------------
# decision=non_identity is what makes a service-token rule actually gate: an
# "allow" policy would also admit browser identity flows, which is a second door.
POLICY="$(jq -c '.result[0] // {}' <<<"$POLICIES")" # at most one, checked above
POLICY_ID="$(jq -r '.id // empty' <<<"$POLICY")"
# A reusable policy is listed under the application but can only be changed at
# the account level: Cloudflare refuses the app endpoint for it with error
# 12130 (#85). A legacy, app-scoped policy is still updated where it lives.
POLICY_REUSABLE="$(jq -r '.reusable // false' <<<"$POLICY")"

# Every token in ONE policy: include entries are ORed, so this admits any of
# them and nothing else, and revoking one leaves the rest working. The tokens
# this run manages, plus any already in the policy that still exist — rewriting
# the policy from this run's list alone would lock out every consumer that
# manages its token elsewhere, silently and from somewhere unrelated.
#
# `if`, not `grep … && echo`: when the last token in the policy had been deleted
# the loop ended with grep's status, and set -e stopped the run with no message,
# on every re-run (LytronHQ/ops#125).
KEPT="$(jq -r '.include[]? | .service_token.token_id // empty' <<<"$POLICY")"
EXISTING="$(jq -r '.result[].id' <<<"$ALL_TOKENS")"
ids=("${MANAGED_IDS[@]}")
for k in $KEPT; do
  if is_in "$k" "${ids[@]}"; then continue; fi
  if grep -qxF "$k" <<<"$EXISTING"; then
    log "· keeping token $k already in the policy"
    ids+=("$k")
  else
    log "· dropping token $k from the policy: it no longer exists"
  fi
done

# An update replaces the policy, so what this script does not manage is copied
# from the one that is there. Leaving out `require` or `exclude` would weaken the
# gate (LytronHQ/ops#125). These are the optional fields the API accepts;
# precedence only exists on a policy that belongs to one application.
pbody="$(jq -c --arg n "$POLICY_NAME" '
  . as $old
  | [("require", "exclude", "session_duration", "approval_groups", "approval_required",
      "connection_rules", "isolation_required", "mfa_config",
      "policy_resolution_account_id",
      "purpose_justification_prompt", "purpose_justification_required",
      (if $old.reusable == true then empty else "precedence" end)) as $k
     | select($old[$k] | . != null and . != false and . != "" and . != [] and . != {})
     | {($k): $old[$k]}]
  | (add // {}) + {name: $n, decision: "non_identity",
      include: [$ARGS.positional[] | {service_token: {token_id: .}}]}
  ' --args "${ids[@]}" <<<"$POLICY")"
if [ -z "$POLICY_ID" ]; then
  log "==> creating Service Auth policy $POLICY_NAME"
  cf POST "/accounts/${ACCOUNT_ID}/access/apps/${APP_ID}/policies" "$pbody" >/dev/null
else
  if [ "$POLICY_REUSABLE" = "true" ]; then
    log "==> updating Service Auth policy $POLICY_NAME (reusable)"
    cf PUT "/accounts/${ACCOUNT_ID}/access/policies/${POLICY_ID}" "$pbody" >/dev/null
  else
    log "==> updating Service Auth policy $POLICY_NAME"
    cf PUT "/accounts/${ACCOUNT_ID}/access/apps/${APP_ID}/policies/${POLICY_ID}" "$pbody" >/dev/null
  fi
fi

log "==> done."
EMITTED=1
printf '%s' "$OUTPUT"
}

# ============================================================================

subject_usage() { sed -n '3,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; }
case "${1:-}" in
  tunnel) shift; action_tunnel "$@" ;;
  access) shift; action_access "$@" ;;
  -h|--help|help) subject_usage ;;
  "") subject_usage >&2; exit 1 ;;
  *) echo "edge.sh: unknown action '$1'. Actions: tunnel, access" >&2; exit 1 ;;
esac
