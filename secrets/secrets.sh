#!/usr/bin/env bash
#
# secrets.sh — an environment's secrets, from the secrets manager that holds
# them.
#
# platforms: linux
#
#   ./secrets.sh env --access-token-file ~/.config/bws/prod --project <id> --out .env
#   ./secrets.sh <action> --help        every option of that action
#
# Actions:
#   env   materialise secrets (and non-secret settings) as KEY='value' lines
#         ready to source
#
# Providers: bitwarden (Bitwarden Secrets Manager), the default.
set -euo pipefail
shopt -s inherit_errexit

# ============================================================================
# secrets.sh env
# ============================================================================

help_env() {
cat <<'HELP_END'
secrets.sh env — materialise an environment's configuration from a secrets
manager: secrets from one or more projects, plus optional non-secret
settings, as KEY='value' lines ready to source.


Providers: bitwarden (Bitwarden Secrets Manager, through its `bws` CLI).
The capability is the name; the vendor is a --provider, the way the OS is
for server.sh harden. Another provider is another branch here, not another script.

  ./secrets.sh env --access-token-file ~/.config/bws/production \
    --project <shared-project-id> --project <production-project-id> \
    --vars production.vars --out .env.production

  # in CI, the machine account's token on stdin:
  printf '%s' "$BWS_ACCESS_TOKEN" | ./secrets.sh env --access-token-file - --project <id>

  set -a; . ./.env.production; set +a        # use it

Later wins: the --vars file first, then each --project in the order given. So
list a shared project before an environment's own, and the environment can
override anything shared. Each key appears once in the output, sorted.

Options — every input is one; nothing is read from the environment:
  --provider <name>          where the secrets live: bitwarden (the default,
                             and the only one so far)
  --project <id>             a Secrets Manager project to read; repeatable,
                             later ones win (at least one required)
  --access-token-file <path> file holding the machine account's access
                             token, or - for stdin (required). A file, never
                             a value: argv is readable by every user via ps.
  --vars <file>              non-secret KEY=value lines, read first; # starts
                             a comment. For settings that belong in git.
  --out <file>               write here, mode 0600, instead of stdout. Written
                             whole or not at all. A directory is refused.
  --server-url <url>         bitwarden: a self-hosted server
  --attempts <n>             tries per project before giving up (default 3).
                             A read can fail transiently (bitwarden: a rerun
                             minutes later succeeds), so one failure is not
                             the end of a deploy.
  --retry-wait <seconds>     pause before the 2nd try, doubled before each
                             later one (default 3)
  -h, --help                 this text

Values are single-quoted for the shell, so spaces, quotes, $, backticks and
newlines — an SSH key, a cron expression — survive being sourced. A key that
is not a valid shell variable name stops the run, rather than breaking
whatever sources the output.

Needs jq, and for bitwarden its `bws` CLI. Runs on a workstation or
in CI, not on a target host.
HELP_END
}

action_env() {
# set -e does not reach inside $(…) without this; a failed bws call there
# would otherwise be carried past.
shopt -s inherit_errexit

die() { echo "error: $*" >&2; exit 1; }
usage() { help_env; }

PROVIDER="bitwarden" PROJECTS=() TOKEN_FILE="" VARS="" OUT="" SERVER_URL="" ATTEMPTS=3 RETRY_WAIT=3
while [ $# -gt 0 ]; do
  case "$1" in --*=*) set -- "${1%%=*}" "${1#*=}" "${@:2}" ;; esac
  case "$1" in
    --provider|--project|--access-token-file|--vars|--out|--server-url|--attempts|--retry-wait)
      [ $# -ge 2 ] && [ -n "$2" ] || die "$1 needs a value (try --help)" ;;
  esac
  case "$1" in
    --provider)          PROVIDER="$2"; shift 2 ;;
    --project)           PROJECTS+=("$2"); shift 2 ;;
    --access-token-file) TOKEN_FILE="$2"; shift 2 ;;
    --vars)              VARS="$2"; shift 2 ;;
    --out)               OUT="$2"; shift 2 ;;
    --server-url)        SERVER_URL="$2"; shift 2 ;;
    --attempts)          ATTEMPTS="$2"; shift 2 ;;
    --retry-wait)        RETRY_WAIT="$2"; shift 2 ;;
    -h|--help)           usage; exit 0 ;;
    *)                   die "unknown argument '$1' (try --help)" ;;
  esac
done
case "$PROVIDER" in
  bitwarden) ;;
  *) die "--provider '$PROVIDER' is not implemented. Implemented: bitwarden" ;;
esac
[ "${#PROJECTS[@]}" -gt 0 ] || die "--project is required (the Secrets Manager project id)"
[ -n "$TOKEN_FILE" ] || die "--access-token-file is required (a file, or - for stdin)"
[ -z "$VARS" ] || [ -r "$VARS" ] || die "--vars: cannot read $VARS"
# Checked before any secret is read. Given a directory, mv put the file of
# secrets inside it under a temporary name and the run reported success
# (LytronHQ/ops#126).
[[ ! -d "$OUT" && "$OUT" != */ ]] || die "--out: $OUT is a directory, not a file"
[ -z "$OUT" ] || [ -d "$(dirname "$OUT")" ] || die "--out: the directory $(dirname "$OUT") does not exist"
[[ "$ATTEMPTS" =~ ^[1-9][0-9]*$ ]] || die "--attempts must be a whole number of at least 1"
[[ "$RETRY_WAIT" =~ ^[0-9]+$ ]] || die "--retry-wait must be a whole number of seconds"

command -v bws >/dev/null 2>&1 || die "bws not installed: https://bitwarden.com/help/secrets-manager-cli/"
command -v jq >/dev/null 2>&1 || die "jq not installed"

if [ "$TOKEN_FILE" = "-" ]; then
  ACCESS_TOKEN="$(cat)"
else
  [ -r "$TOKEN_FILE" ] || die "--access-token-file: cannot read $TOKEN_FILE"
  ACCESS_TOKEN="$(cat "$TOKEN_FILE")"
fi
ACCESS_TOKEN="${ACCESS_TOKEN%%[[:space:]]}"
[ -n "$ACCESS_TOKEN" ] || die "--access-token-file: $TOKEN_FILE is empty"

# bws reads its token, server, profile and config file from the environment
# too. Clear them all and hand over exactly what this run was given, so an
# unrelated `export` in the caller's shell cannot point it somewhere else. The
# token goes in the child's environment — readable only by this user — never
# in any argv: passing it as `env BWS_ACCESS_TOKEN=…` put it on the external
# env's command line, visible to every local account (LytronHQ/ops#97).
bws_list() { # project-id
  ( unset BWS_ACCESS_TOKEN BWS_SERVER_URL BWS_PROFILE BWS_CONFIG_FILE
    export BWS_ACCESS_TOKEN="$ACCESS_TOKEN"
    [ -z "$SERVER_URL" ] || export BWS_SERVER_URL="$SERVER_URL"
    exec bws secret list "$1" --output json --color no )
}

# Everything is merged as one JSON object, later keys replacing earlier ones,
# so the output has each key once — not a file that is only right if the reader
# happens to let the last duplicate win.
merged='{}'

if [ -n "$VARS" ]; then
  vars_json="$(jq -Rn '
    [inputs
     | select(test("^\\s*(#|$)") | not)
     | if test("=") then . else error("--vars: not KEY=value: \(.)") end
     | capture("^(?<k>[^=]*)=(?<v>.*)$")
     | {(.k): .v}] | add // {}' <"$VARS")" \
    || die "--vars $VARS: every line must be KEY=value, a # comment or blank"
  merged="$(printf '%s\n%s\n' "$merged" "$vars_json" | jq -cs '.[0] + .[1]')"
fi

# A read is retried: in CI, about one Bitwarden read in four failed and the
# same run passed minutes later. bws prints "Error:" on its first line and the
# reason on the next ones, so the message keeps all of it, on one line; showing
# only the first line hid every reason (LytronHQ/ops#93).
#
# stdout and stderr are kept apart: merged, a warning beside a successful read
# made the JSON unreadable, and the error for that printed the start of the
# secrets (LytronHQ/ops#126). Only what bws wrote to stderr is ever shown.
read_project() ( # project-id -> its JSON on stdout. A subshell, for its own trap
  id="$1" wait="$RETRY_WAIT"
  errors="$(mktemp)"
  trap 'rm -f "$errors"' EXIT
  for try in $(seq 1 "$ATTEMPTS"); do
    if out="$(bws_list "$id" 2>"$errors")"; then
      cat "$errors" >&2
      printf '%s' "$out"
      exit 0
    fi
    if [ "$try" -lt "$ATTEMPTS" ]; then
      echo "secrets: reading project $id failed (try $try of $ATTEMPTS), retrying in ${wait}s" >&2
      sleep "$wait"
      wait=$((wait * 2))
    fi
  done
  die "bws could not read project $id after $ATTEMPTS tries — wrong access token, no access to that project, a wrong id, or the service failing: $(tr -s '[:space:]' ' ' <"$errors" | head -c 600)"
)

for id in "${PROJECTS[@]}"; do
  out="$(read_project "$id")"
  # Never show what it returned: it is the secrets.
  jq -e 'type == "array" and all(.[]; type == "object" and (.key | type) == "string" and (.value | type) == "string")' >/dev/null 2>&1 <<<"$out" \
    || die "bws returned something that is not a JSON list of secrets for project $id (${#out} characters, not shown: they may be secrets)"
  [ "$(jq 'length' <<<"$out")" -gt 0 ] || die "project $id returned no secrets — wrong project id?"
  # Both documents go in on stdin: as a --argjson value the project's secrets
  # sat in jq's argv, readable through /proc (LytronHQ/ops#97).
  merged="$(printf '%s\n%s\n' "$merged" "$out" | jq -cs '.[0] + (.[1] | map({(.key): .value}) | add)')"
done

# A key that is not a shell name would break `set -a; . file` for everything
# after it, far from here. Name them now. \A…\z, not ^…$: jq's $ also matches
# before a final newline, which let "NAME\n" through unquoted (LytronHQ/ops#97).
bad="$(jq -r 'keys[] | select(test("\\A[A-Za-z_][A-Za-z0-9_]*\\z") | not)' <<<"$merged")"
[ -z "$bad" ] || die "not valid variable names, rename them in Bitwarden or --vars: $(tr '\n' ' ' <<<"$bad")"

# @sh single-quotes the value and escapes any quote inside it.
render() { jq -r 'to_entries | sort_by(.key)[] | "\(.key)=\(.value | tostring | @sh)"' <<<"$merged"; }

if [ -z "$OUT" ]; then
  render
  exit 0
fi

# Written beside the target and moved into place: a run that fails half way
# leaves the previous file, never a truncated one, and the secrets are never
# on disk with a wider mode than 0600.
umask 077
tmp="$(mktemp "$(dirname "$OUT")/.secrets.XXXXXX")"
trap 'rm -f "$tmp"' EXIT
render >"$tmp"
chmod 600 "$tmp"
mv "$tmp" "$OUT"
trap - EXIT
echo "$OUT" >&2
}

# ============================================================================

subject_usage() { sed -n '3,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; }
case "${1:-}" in
  env) shift; action_env "$@" ;;
  -h|--help|help) subject_usage ;;
  "") subject_usage >&2; exit 1 ;;
  *) echo "secrets.sh: unknown action '$1'. Actions: env" >&2; exit 1 ;;
esac
