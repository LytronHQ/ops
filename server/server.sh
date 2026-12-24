#!/usr/bin/env bash
#
# server.sh — preparing and looking after a Linux machine: harden it, clean it
# up, take stock of what is installed on it.
#
# platforms: linux
#
#   sudo ./server.sh harden --allow 10.0.0.0/16:5432
#   ./server.sh cleanup                 # a report; --apply to clean
#   ./server.sh inventory --wide
#   ./server.sh <action> --help         every option of that action
#
# Actions:
#   harden     firewall, automatic security updates, fail2ban, key-only SSH —
#              without locking out whoever runs it
#   cleanup    reclaim disk space from caches, old temp files, the journal, old
#              logs, dumps; reports first
#   inventory  what is installed, and which package manager put it there
#
# Windows has server.ps1, with cleanup and inventory.
set -euo pipefail
shopt -s inherit_errexit

# PATH without its empty and relative entries. Each of those means "wherever
# this was started", which root should not run programs from, and GNU find
# refuses -execdir with one: cleanup deleted nothing and exited 0
# (LytronHQ/ops#123). sbin is added because `su` leaves it out.
clean_path=""
IFS=: read -r -a dirs <<<"${PATH:-}"
for d in "${dirs[@]}" /usr/sbin /usr/bin /sbin /bin; do
  case "$d:$clean_path:" in /*:*":$d:"*|[!/]*|:*) ;; *) clean_path+=":$d" ;; esac
done
export PATH="${clean_path#:}"
unset clean_path dirs d

# ============================================================================
# server.sh harden
# ============================================================================

help_harden() {
cat <<'HELP_END'
server.sh harden — bring a fresh Linux host to a sane baseline. Idempotent; safe to
run again to re-apply.


  sudo ./server.sh harden [options]
  sudo ./server.sh harden --allow 10.0.0.0/16:5432 --allow 203.0.113.4:8090/udp

Options — every input is one; nothing else is read from the environment
except who ran sudo:
  --allow <source>:<port>[/tcp|udp]
                    keep this port open to this source. Repeatable, or
                    comma separated. Inbound is denied by default; a rule ufw
                    already had stays, and ports Docker publishes bypass ufw.
                    An error together with --skip firewall.
  --skip <step>     leave a step alone: firewall, updates, fail2ban or ssh.
                    Repeatable, or comma separated.
  --login-user <u>  whose key must exist before password SSH is turned off
                    (default: the user who ran sudo, else root)
  --ssh-tag <name>  names the sshd drop-in and fail2ban jail file it writes
                    (default: hardening)
  -h, --help        this text

SELF-CONTAINED ON PURPOSE. It knows nothing about the project deploying it, so
it can be copied into an unrelated one as-is. Everything project-specific is
one of the options above.

What it does: a firewall denying inbound except SSH, unattended security
updates, fail2ban, and key-only SSH.

LOCKOUT SAFETY, which is the part worth copying. Every way this script used to
be able to cut off the person running it was found by running it, not by
reading it, and each now has a check:
  * the firewall allows the port sshd ACTUALLY listens on, not "port 22"
  * password SSH is only disabled when the person running this has a key that
    sshd will accept: key login on and enough by itself, the account not turned
    away, the key a valid one without a forced command, and its file readable
    by that user and not writable by anyone else. If in doubt, passwords stay
  * the sshd drop-in is validated with `sshd -t` and, if that fails, the one
    that was there before is put back; the service is RELOADED, not restarted,
    so this session survives
It exits non-zero whenever it declined or failed to do something, so a
provisioning run cannot mistake a half-hardened host for a hardened one.
HELP_END
}

action_harden() {
# ufw translates its output, and this reads it.
export LC_ALL=C

say()  { echo "==> [harden] $*"; }
die()  { echo "!! [harden] $*" >&2; exit 1; }
problems=0
warn() { echo "!! [harden] $*" >&2; problems=$((problems + 1)); }

usage() { help_harden; }

# --- options, parsed and validated before anything changes -------------------
# Flags, not environment variables: a misspelt variable is silently ignored,
# a misspelt flag is an error, and the command line shows everything a run used.
allow_args=() skip=() login_user="" ssh_tag="hardening"
while [ $# -gt 0 ]; do
  case "$1" in --*=*) set -- "${1%%=*}" "${1#*=}" "${@:2}" ;; esac
  case "$1" in
    --allow|--skip|--login-user|--ssh-tag)
      [ $# -ge 2 ] && [ -n "$2" ] || die "$1 needs a value (try --help)" ;;
  esac
  case "$1" in
    --allow)      IFS=', ' read -r -a v <<<"$2"; allow_args+=("${v[@]}"); shift 2 ;;
    --skip)       IFS=', ' read -r -a v <<<"$2"; skip+=("${v[@]}"); shift 2 ;;
    --login-user) login_user="$2"; shift 2 ;;
    --ssh-tag)    ssh_tag="$2"; shift 2 ;;
    -h|--help)    usage; exit 0 ;;
    *)            die "unknown argument '$1' (try --help)" ;;
  esac
done
for st in "${skip[@]}"; do
  case "$st" in firewall|updates|fail2ban|ssh) ;; *) die "--skip: unknown step '$st' (firewall, updates, fail2ban, ssh)" ;; esac
done
[[ "$ssh_tag" =~ ^[A-Za-z0-9_-]+$ ]] || die "--ssh-tag: '$ssh_tag' must be letters, digits, - or _ (it becomes a file name)"

[ "$(id -u)" = "0" ] || die "must run as root"

skipped() { case " ${skip[*]} " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }
# Two flags that contradict each other: dropping the rule without a word left a
# service unreachable, or thought to be restricted when it was not.
if skipped firewall && [ "${#allow_args[@]}" -gt 0 ]; then
  die "--allow is a firewall rule, and --skip firewall leaves the firewall alone. Drop one of them. Nothing was changed."
fi

# --- platform ----------------------------------------------------------------
# Only what differs between distributions sits behind $family: how packages are
# installed. The rest — which ports, the lockout checks, the verification — is
# the same everywhere, so supporting another family means a new case here, not a
# second script. Not a dispatcher fetching per-distro scripts either: ops-get
# verifies exactly one file, and anything this fetched would run unverified.
os_id="" os_like="" os_name=""
if [ -r /etc/os-release ]; then
  os_id="$(. /etc/os-release; echo "${ID:-}")"
  os_like="$(. /etc/os-release; echo "${ID_LIKE:-}")"
  os_name="$(. /etc/os-release; echo "${PRETTY_NAME:-}")"
fi
case " $os_id $os_like " in
  *" debian "*|*" ubuntu "*) family=debian ;;
  *) die "unsupported OS '${os_name:-unknown}'. Implemented: the Debian family (Debian, Ubuntu). Nothing was changed." ;;
esac

# A freshly booted server is exactly when this runs, and exactly when cloud-init
# or apt-daily is still holding apt's locks. Waiting is the only right answer;
# failing makes the first run on every new host a coin toss.
APT_LOCK_WAIT=600

# apt/dpkg print hundreds of lines that bury this script's own warnings. Keep
# their output and show it only if they fail.
quietly() { # description cmd...
  local what="$1" out; shift
  out="$("$@" 2>&1)" || { echo "$out" >&2; die "$what failed"; }
}

apt_update() {
  # DPkg::Lock::Timeout makes `apt-get install` wait for the lock, but not
  # `apt-get update` (apt 2.8), which fails at once. So update waits here.
  local waited=0 out
  until out="$(apt-get -q update 2>&1)"; do
    case "$out" in
      *"Could not get lock"*|*"Unable to lock"*) ;;
      *) echo "$out" >&2; die "apt-get update failed" ;;
    esac
    [ "$waited" -lt "$APT_LOCK_WAIT" ] || { echo "$out" >&2; die "apt is still locked after ${APT_LOCK_WAIT}s"; }
    [ "$waited" -gt 0 ] || say "apt is busy (another update is running); waiting up to $((APT_LOCK_WAIT / 60)) min"
    sleep 5; waited=$((waited + 5))
  done
}

install_packages() {
  case "$family" in
    debian)
      export DEBIAN_FRONTEND=noninteractive
      apt_update
      quietly "installing $*" apt-get -q -y -o DPkg::Lock::Timeout="$APT_LOCK_WAIT" install "$@"
      ;;
  esac
}

# --- inputs, validated before anything changes ---------------------------------
# A rule the caller asked for and did not get is an unreachable service with
# nothing saying why. So a bad rule stops the run here, while the host is still
# untouched, rather than being skipped with a note that scrolls away.
rules=()
for rule in "${allow_args[@]}"; do
  case "$rule" in *:*) ;; *) die "--allow '$rule' is not <source>:<port>[/proto]. Nothing was changed." ;; esac
  # Split on the LAST colon, so an IPv6 source (2001:db8::/32:5432) survives.
  src="${rule%:*}"; portproto="${rule##*:}"
  port="${portproto%%/*}"; proto="tcp"
  case "$portproto" in */*) proto="${portproto##*/}" ;; esac
  case "$port" in ''|*[!0-9]*) die "--allow '$rule': '$port' is not a port. Nothing was changed." ;; esac
  { [ "$port" -ge 1 ] && [ "$port" -le 65535 ]; } || die "--allow '$rule': port $port is out of range. Nothing was changed."
  case "$proto" in tcp|udp) ;; *) die "--allow '$rule': protocol must be tcp or udp. Nothing was changed." ;; esac
  [ -n "$src" ] || die "--allow '$rule' has no source. Nothing was changed."
  rules+=("$src $port $proto")
done

# Whoever has to be able to log in again afterwards: the person running this,
# unless told otherwise. SUDO_USER is not configuration — sudo sets it to say
# who invoked it.
operator="${login_user:-${SUDO_USER:-$(id -un)}}"
getent passwd "$operator" >/dev/null || die "--login-user: no such user '$operator'"
# What sshd does for a login by nobody in particular, and for the operator's.
# Every -C field is given: with a `Match LocalPort` or `LocalAddress` block,
# sshd -T refuses to answer without the port and address.
sshd_any() { sshd -T -C "user=ops-nobody,host=invalid,addr=0.0.0.0,laddr=0.0.0.0,lport=1"; }
sshd_as() { sshd -T -C "user=$operator,host=localhost,addr=127.0.0.1,laddr=127.0.0.1,lport=${ssh_port:-22}"; }

# Whether a password gets anyone in, in the global settings or the operator's.
# keyboard-interactive counts: through PAM it asks for the same password.
password_login() {
  local eff
  eff="$({ sshd_any; sshd_as; } 2>/dev/null | awk '$1 == "passwordauthentication" || $1 == "kbdinteractiveauthentication" {print $2}' | sort -u || true)"
  [ "$eff" != no ] || sshd_cli_passwords
}
# One setting, from the output of the two above ($eff: the operator's).
setting() { awk -v k="$1" '$1 == k { $1 = ""; sub(/^ /, ""); print }'; }
sshd_global() { sshd_any 2>/dev/null | setting "$1"; }
eff=""
effective() { setting "$1" <<<"$eff"; }

# sshd's StrictModes: it ignores a key when the file, or a directory from there
# up to the home, belongs to someone else or is writable by group or others.
# Prints the first thing wrong. Debian's sshd tolerates a group with no other
# member; this does not, because a wrong "no" here only keeps passwords on.
strictmodes_problem() { # file home uid
  local p home owner mode st
  p="$(realpath -e -- "$1")" || { echo "$1 cannot be resolved"; return 0; }
  home="$(realpath -e -- "$2" || true)"
  while :; do
    st="$(stat -c '%u %a' -- "$p")" || { echo "$p cannot be read"; return 0; }
    read -r owner mode <<<"$st"
    if [ "$owner" != 0 ] && [ "$owner" != "$3" ]; then echo "$p belongs to another user"; return 0; fi
    if [ $((8#$mode & 8#22)) -ne 0 ]; then echo "$p is writable by group or others (chmod go-w '$p')"; return 0; fi
    if [ "$p" = "$home" ] || [ "$p" = / ]; then return 0; fi
    p="$(dirname -- "$p")"
  done
}

# sshd opens the key file as the user, not as root: a key an admin put there
# with sudo, 600 and owned by root, is no key. Prints what is in the way. From
# the modes, not by trying, because root cannot always become that user.
unreadable_by_operator() { # path uid
  local p st owner group mode bits need=4 verb="read"
  [ "$2" != 0 ] || return 0
  p="$1"
  while :; do
    st="$(stat -L -c '%u %g %a' -- "$p")" || { echo "$p cannot be read"; return 0; }
    read -r owner group mode <<<"$st"
    if [ "$owner" = "$2" ]; then bits=$((8#$mode >> 6))
    elif [[ " $operator_gids " == *" $group "* ]]; then bits=$((8#$mode >> 3))
    else bits=$((8#$mode)); fi
    if [ $((bits & need)) -eq 0 ]; then
      echo "'$operator' cannot $verb $p (owner $(stat -L -c '%U, mode %a' -- "$p")), and sshd reads it as that user"; return 0
    fi
    [ "$p" != / ] || return 0
    p="$(dirname -- "$p")"; need=1 verb="enter"
  done
}

# sshd's pattern match for one name: only * and ? are special.
name_matches() { # name pattern
  local pat="$2"
  pat="${pat//\\/\\\\}"; pat="${pat//\[/\\[}"; pat="${pat//(/\\(}"
  # shellcheck disable=SC2053  # a pattern on purpose
  [[ "$1" == $pat ]]
}

# Why sshd would turn the operator away whatever key they have; nothing when it
# would not. user@host patterns depend on where the login comes from, which is
# not known here: in a Deny list they count, in an Allow list they do not.
account_problem() { # uid shell
  local p g ok root_login groups=()
  root_login="$(effective permitrootlogin)"
  if [ "$1" = 0 ]; then
    case "$root_login" in
      no|forced-commands-only) echo "sshd does not let root log in (PermitRootLogin $root_login)"; return 0 ;;
    esac
  fi
  case "$2" in */nologin|*/false) echo "'$operator' has no login shell ($2)"; return 0 ;; esac
  [ -x "${2:-/bin/sh}" ] || { echo "the login shell of '$operator' ($2) cannot be run"; return 0; }
  if [ "$(effective usepam)" != yes ] && [[ "$(getent shadow "$operator" | cut -d: -f2)" == '!'* ]]; then
    echo "the account '$operator' is locked, and without UsePAM sshd refuses it"; return 0
  fi
  p="$(effective forcecommand)"
  if [ -n "$p" ] && [ "$p" != none ]; then echo "sshd runs a fixed command for '$operator' instead of a shell (ForceCommand $p)"; return 0; fi

  for g in $operator_gids; do groups+=("$(getent group "$g" | cut -d: -f1)"); done
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    if name_matches "$operator" "$p" || name_matches "$operator" "${p%@*}"; then echo "DenyUsers $p covers '$operator'"; return 0; fi
  done <<<"$(effective denyusers)"
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    for g in "${groups[@]}"; do if name_matches "$g" "$p"; then echo "DenyGroups $p covers '$operator'"; return 0; fi; done
  done <<<"$(effective denygroups)"
  ok=1
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    [ "$ok" = yes ] || ok=no
    if name_matches "$operator" "${p%@\*}"; then ok=yes; fi
  done <<<"$(effective allowusers)"
  [ "$ok" != no ] || { echo "AllowUsers does not name '$operator' for every address"; return 0; }
  ok=1
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    [ "$ok" = yes ] || ok=no
    for g in "${groups[@]}"; do if name_matches "$g" "$p"; then ok=yes; fi; done
  done <<<"$(effective allowgroups)"
  [ "$ok" != no ] || echo "AllowGroups names no group of '$operator'"
}

# Whether one authorized_keys line gets its owner a shell from anywhere; why not
# in $key_problem. An option not known to be harmless counts against the key:
# command= (what cloud images put on root's), from=, cert-authority, or a typo,
# for which sshd drops the line.
key_problem=""
usable_key() { # line
  local line="$1" opts="" type o bits names algs min blob
  local with_opts='^(([^[:space:]"]|"([^"\\]|\\.)*")+)[[:space:]]+(.*)$' key_type='^(ssh-|ecdsa-|sk-)[a-z0-9@.-]+$'
  type="${line%%[[:space:]]*}"
  if ! [[ "$type" =~ $key_type ]]; then
    [[ "$line" =~ $with_opts ]] || { key_problem="a line is not a key"; return 1; }
    opts="${BASH_REMATCH[1]}"; line="${BASH_REMATCH[4]}"; type="${line%%[[:space:]]*}"
  fi
  bits="$(ssh-keygen -l -f - <<<"$line" 2>/dev/null)" || { key_problem="a line is not a valid key"; return 1; }
  bits="${bits%% *}"
  names="$(sed -E 's/"([^"\\]|\\.)*"//g' <<<"${opts,,}")"
  # sshd goes by the first line that has the key, so after a forced command the
  # same key without one still runs that command.
  read -r _ blob _ <<<"$line"
  case ",$names," in *,command=,*) forced_keys+="$blob " ;; esac
  case "$forced_keys" in *" $blob "*) key_problem="a key has the option 'command' where sshd reads it first, so it does not give a login shell"; return 1 ;; esac
  while IFS= read -r o; do
    case "$o" in
      ''|restrict|pty|no-pty|agent-forwarding|no-agent-forwarding|port-forwarding|no-port-forwarding|x11-forwarding|no-x11-forwarding|user-rc|no-user-rc|environment=|permitopen=|permitlisten=|tunnel=|no-touch-required) ;;
      expiry-time=)
        [[ "${opts,,}" =~ expiry-time=\"([0-9]{8}) ]] && [ "${BASH_REMATCH[1]}" -gt "$(date +%Y%m%d)" ] \
          || { key_problem="a key has expired (expiry-time)"; return 1; } ;;
      *) key_problem="a key has the option '${o%=}', so it may not give a login shell from everywhere"; return 1 ;;
    esac
  done <<<"${names//,/$'\n'}"
  algs=",$(effective pubkeyacceptedalgorithms)$(effective pubkeyacceptedkeytypes),"   # the second: before OpenSSH 8.5
  case "$type" in ssh-rsa) o="rsa-sha2-" ;; *) o="$type," ;; esac
  [[ "$algs" == *",$o"* ]] || { key_problem="sshd does not accept keys of type $type"; return 1; }
  min="$(effective requiredrsasize)"
  if [ "$type" = ssh-rsa ] && [ "$bits" -lt "${min:-1024}" ]; then key_problem="an RSA key of $bits bits is too short for sshd"; return 1; fi
}

# Whether the operator can log in with a key once passwords are off, as far as
# can be told from here; says why not in $why. "Cannot tell" is a no: a wrong no
# leaves passwords on, a wrong yes locks the operator out (LytronHQ/ops#122).
why="" operator_gids="" forced_keys=" "
key_login_works() {
  local entry home uid files f m alone=0 bad line found lines
  if ! eff="$(sshd_as 2>/dev/null)"; then
    why="sshd does not say what applies to '$operator': $(sshd_as 2>&1 >/dev/null | tail -1)"
    return 1
  fi
  entry="$(getent passwd "$operator")"
  home="$(cut -d: -f6 <<<"$entry")"; uid="$(cut -d: -f3 <<<"$entry")"; operator_gids="$(id -G "$operator")"
  if [ "$(effective pubkeyauthentication)" != yes ]; then
    why="sshd does not accept keys for '$operator' (PubkeyAuthentication is not yes), so the next login would be refused. Turn it on and run this again."
    return 1
  fi
  # AuthenticationMethods: alternatives by spaces, all of one alternative needed.
  # "publickey,keyboard-interactive" is key + one-time code, and turning off
  # keyboard-interactive would end every login.
  files="$(effective authenticationmethods)"
  for m in ${files:-any}; do case "$m" in any|publickey|publickey,publickey) alone=1 ;; esac; done
  if [ "$alone" = 0 ]; then
    why="AuthenticationMethods ($files) wants more than a key from '$operator', so the next login would be refused."
    return 1
  fi
  bad="$(account_problem "$uid" "$(cut -d: -f7 <<<"$entry")")"
  if [ -n "$bad" ]; then why="$bad, so the next login would be refused. If you log in as another user, pass --login-user <user>."; return 1; fi
  # All of the above is what applies to a login from 127.0.0.1. Where a block for
  # certain addresses changes any of it, the answer for the operator is unknown.
  lines="$(match_settings /etc/ssh/sshd_config 0 0 | awk -v uid="$uid" '
    $1 == 2 && ($2 ~ /^(pubkeyauthentication|authenticationmethods|allowusers|denyusers|allowgroups|denygroups|authorizedkeysfile|forcecommand|refuseconnection|pubkeyaccepted(algorithms|keytypes))$/ ||
      ($2 == "permitrootlogin" && uid == 0)) { $1 = $2 = $3 = ""; sub(/^ +/, ""); print }' | paste -sd' ' -)"
  if [ -n "$lines" ]; then
    why="a Match block decides by address or port how '$operator' may log in, so whether a key is enough cannot be told from here: $lines"
    return 1
  fi

  why="'$operator' has no authorised SSH key, so the next login would be refused. Add one (ssh-copy-id) and run this again, or pass --login-user <user> if you log in as a different user who has one."
  # Keys from a command (LDAP, a CA lookup) cannot be seen from here.
  f="$(effective authorizedkeyscommand)"
  if [ -n "$f" ] && [ "$f" != none ]; then
    why="'$operator' has no authorised SSH key in a file, and whether AuthorizedKeysCommand ($f) gives one cannot be checked here. Add one (ssh-copy-id) and run this again, or pass --login-user <user> with a user who has one."
  fi
  [ -n "$home" ] || return 1
  forced_keys=" "
  # Ask sshd where it looks rather than assuming ~/.ssh/authorized_keys.
  files="$(effective authorizedkeysfile)"
  for f in ${files:-.ssh/authorized_keys}; do
    f="${f//%h/$home}"; f="${f//%u/$operator}"; f="${f//%U/$uid}"; f="${f//%%/%}"
    case "$f" in /*) ;; *) f="$home/$f" ;; esac
    { [ -f "$f" ] && [ -r "$f" ]; } || continue
    found="" key_problem=""
    while IFS= read -r line || [ -n "$line" ]; do
      line="${line#"${line%%[![:space:]]*}"}"; line="${line%$'\r'}"
      case "$line" in ''|'#'*) continue ;; esac
      if usable_key "$line"; then found=1; break; fi
    done < "$f"
    if [ -z "$found" ]; then
      [ -z "$key_problem" ] || why="$f has no key that surely lets '$operator' log in: $key_problem. Add one (ssh-copy-id) and run this again."
      continue
    fi
    # Both the path sshd opens and, if it is a link, where that leads.
    bad="$(unreadable_by_operator "$f" "$uid")"
    [ -n "$bad" ] || bad="$(unreadable_by_operator "$(realpath -e -- "$f")" "$uid")"
    if [ -z "$bad" ] && [ "$(effective strictmodes)" != no ]; then bad="$(strictmodes_problem "$f" "$home" "$uid")"; fi
    [ -n "$bad" ] || return 0
    why="sshd will ignore the key of '$operator': $bad. Fix that and run this again."
  done
  return 1
}

# The settings inside Match blocks, following Include as sshd does: one line
# each, "<1, or 2 when the block depends on address or port> <key> <value>
# <file>:<line>". `sshd -T` answers for one user from one address, so a block
# for anyone else is invisible to it.
match_settings() { # file in-match depth
  local file="$1" in="$2" depth="$3" line n=0 key rest w f
  local by_address='(^|[[:space:]])(address|host|localaddress|localport|rdomain)([[:space:]=]|$)'
  { [ "$depth" -le 16 ] && [ -r "$file" ]; } || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1)); line="${line%$'\r'}"
    [[ "$line" =~ ^[[:space:]]*([A-Za-z0-9]+)([[:space:]]*=[[:space:]]*|[[:space:]]+)(.*)$ ]] || continue
    key="${BASH_REMATCH[1],,}"; rest="${BASH_REMATCH[3]//\"/}"
    case "$key" in
      match) if [[ "${rest,,}" =~ $by_address ]]; then in=2; else in=1; fi ;;
      include)
        for w in $rest; do
          case "$w" in '#'*) break ;; /*) ;; *) w="/etc/ssh/$w" ;; esac
          for f in $w; do if [ -f "$f" ]; then match_settings "$f" "$in" $((depth + 1)); fi; done
        done ;;
      *) read -r w _ <<<"$rest"
         if [ "$in" != 0 ]; then echo "$in $key ${w:--} $file:$n"; fi ;;
    esac
  done < "$file"
  return 0
}
# "file:line" of each one that turns password login on.
match_passwords() {
  match_settings /etc/ssh/sshd_config 0 0 | awk '
    $2 ~ /^(passwordauthentication|kbdinteractiveauthentication|challengeresponseauthentication)$/ && tolower($3) == "yes" {
      $1 = $2 = $3 = ""; sub(/^ +/, ""); print }'
}

# The listening sockets of the running sshd, as "pid address:port". Only root's:
# anyone can run an sshd of their own on a high port, and it is not this host's.
# Not the sessions, which hold the ports users forward: they are called
# "sshd: user@pts/0", the listener "sshd: /usr/sbin/sshd -D [listener] …", or in
# older versions its plain command.
sshd_listeners() {
  local line addr pid cmd
  command -v ss >/dev/null || return 0
  ss -Hltnp 2>/dev/null | { grep -F '"sshd"' || true; } | while IFS= read -r line; do
    read -r _ _ _ addr _ <<<"$line"
    for pid in $(grep -oE '"sshd",pid=[0-9]+' <<<"$line" | grep -oE '[0-9]+$'); do
      [ "$(stat -c %u "/proc/$pid" 2>/dev/null)" = 0 ] || continue
      cmd="$(tr '\0' ' ' 2>/dev/null <"/proc/$pid/cmdline" || true)"
      case "$cmd" in "sshd: "*"[listener]"*) ;; "sshd"*": "*) continue ;; esac
      echo "$pid $addr"
    done
  done
}

# Loopback is left out: nobody outside reaches it, so it needs no hole.
running_ssh_ports() {
  sshd_listeners | awk '$2 !~ /^(127\.|\[::1\]|\[::ffff:127\.)/ { sub(/.*:/, "", $2); print $2 }'
}

# Whether sshd was started with an option that turns passwords on. It beats
# every file, and sshd -T knows nothing about it.
sshd_cli_passwords() {
  local pid
  for pid in $(sshd_listeners | awk '{print $1}' | sort -u); do
    tr '\0' ' ' 2>/dev/null <"/proc/$pid/cmdline" \
      | grep -qiE -- '-o ?"?(PasswordAuthentication|KbdInteractiveAuthentication|ChallengeResponseAuthentication)[= ]+yes' && return 0
  done
  return 1
}

# Every port sshd listens on. The ufw "OpenSSH" profile means port 22, and a
# host with sshd elsewhere was locked out the moment the firewall came up.
# listenaddress, not port: `ListenAddress 0.0.0.0:2222` leaves "port 22" in
# sshd -T while nothing listens there, and the firewall blocked 2222
# (LytronHQ/ops#122). A socket-activated sshd (Ubuntu 24.04+) listens where
# ssh.socket says, which normally matches its config but is what decides. And a
# port on its command line (SSHD_OPTS="-p 2222") is in no config at all, so the
# sockets of the running one count too — in addition: after a reload it may
# well listen where the config says.
ssh_ports() {
  {
    running_ssh_ports
    sshd_any 2>/dev/null | awk '
      $1 == "listenaddress" && $2 ~ /:[0-9]+$/ { sub(/.*:/, "", $2); print $2; n++ }
      $1 == "port" { port[++p] = $2 }
      END { if (!n) for (i = 1; i <= p; i++) print port[i] }'
    # Only when it is active: Debian ships ssh.socket disabled, still saying
    # port 22, and counting it opened 22 on a host whose sshd was on 2222.
    if systemctl is-active --quiet ssh.socket 2>/dev/null; then
      systemctl show -p Listen ssh.socket | { grep -oE ':[0-9]+ ' || true; } | tr -d ': '
    fi
  } | sort -un
}

# Everything but the updates step asks sshd what it does. sshd refuses even that
# without its privilege separation directory, which its service creates — so
# with a socket-activated sshd nobody has connected to yet, it is missing. The
# run used to end right there without a word.
if ! { skipped firewall && skipped fail2ban && skipped ssh; }; then
  command -v sshd >/dev/null || die "sshd is not installed, and firewall, fail2ban and ssh are about it. Nothing was changed."
  [ -d /run/sshd ] || mkdir -m 0755 /run/sshd || die "cannot create /run/sshd, which sshd needs"
  out="$(sshd_any 2>&1 >/dev/null)" || die "sshd cannot read its own configuration, so what it does is unknown. Nothing was changed. It says: $out"
  read -r ssh_port _ <<<"$(ssh_ports | paste -sd' ' -)"
fi

say "packages"
# python3-systemd lets fail2ban read journald, below; iproute2 has the ss that
# says which ports the running sshd listens on.
install_packages ufw unattended-upgrades fail2ban python3-systemd iproute2

if ! skipped firewall; then
  ports="$(ssh_ports)"
  [ -n "$ports" ] || die "cannot tell which port sshd listens on; not enabling a firewall that might cut it off"

  # Dry-run every extra rule first: ufw is the one that knows a valid source
  # address, and a rejection here still leaves the firewall as it was.
  for r in "${rules[@]}"; do
    read -r src port proto <<<"$r"
    out="$(ufw --dry-run allow from "$src" to any port "$port" proto "$proto" 2>&1)" \
      || die "ufw rejects --allow $src:$port/$proto: $out. Firewall not changed."
  done

  for p in $ports; do
    quietly "ufw allow $p/tcp" ufw allow "$p/tcp"
    say "firewall: allow SSH on $p/tcp"
  done
  for r in "${rules[@]}"; do
    read -r src port proto <<<"$r"
    quietly "ufw allow from $src" ufw allow from "$src" to any port "$port" proto "$proto"
    say "firewall: allow $src -> $port/$proto"
  done

  quietly "ufw default deny incoming" ufw --force default deny incoming
  quietly "ufw default allow outgoing" ufw --force default allow outgoing
  quietly "ufw enable" ufw --force enable
  # ufw can exit 0 and leave nothing filtering. Read it back.
  status="$(ufw status verbose 2>&1 || true)"
  if ! grep -q '^Status: active' <<<"$status"; then
    warn "the firewall is NOT active after ufw enable: $(head -1 <<<"$status")"
  elif ! grep -q 'deny (incoming)' <<<"$status"; then
    warn "the firewall is on but does not deny inbound by default (ufw status verbose)"
  else
    say "firewall: on, inbound denied by default"
  fi
fi

if ! skipped updates; then
  say "automatic security updates"
  cat >/etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Enable "1";
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
  systemctl enable --now unattended-upgrades >/dev/null 2>&1 || true
  systemctl is-active --quiet unattended-upgrades || warn "unattended-upgrades is not running (systemctl status unattended-upgrades)"
  # That service only finishes upgrades at shutdown. What starts them is these
  # two timers, and what they do is up to APT::Periodic, where a file sorting
  # after ours wins. Either can be off while the service says "active".
  for t in apt-daily.timer apt-daily-upgrade.timer; do
    systemctl enable --now "$t" >/dev/null 2>&1 || true
    { systemctl is-active --quiet "$t" && systemctl is-enabled --quiet "$t"; } 2>/dev/null \
      || warn "$t is not running, so updates never start (systemctl status $t)"
  done
  for k in Enable Update-Package-Lists Unattended-Upgrade; do
    periodic="$(apt-config dump --format '%v%n' "APT::Periodic::$k" 2>/dev/null || true)"
    case "$periodic" in ''|0) warn "APT::Periodic::$k is '${periodic:-unset}' in effect, so automatic updates are off; a file in /etc/apt/apt.conf.d after 20auto-upgrades overrides it" ;; esac
  done
fi

if ! skipped fail2ban; then
  say "fail2ban"
  # The stock sshd jail fails on both counts that matter. It reads
  # /var/log/auth.log, which Debian 12 does not have — journald only — so
  # fail2ban refused to start there. And it bans port 22, so with sshd
  # elsewhere it banned a port nobody uses. Name the jail's source and ports
  # explicitly; journald has sshd's log on every systemd distribution.
  f2b_ports="$(ssh_ports | paste -sd, -)"
  cat >"/etc/fail2ban/jail.d/${ssh_tag}.local" <<EOF
[sshd]
enabled = true
backend = systemd
port    = ${f2b_ports:-ssh}
EOF
  systemctl enable fail2ban >/dev/null 2>&1 || true
  # Restart, not enable --now: a fail2ban already running would not re-read
  # the jail. Restarting it does not touch sshd or this session.
  systemctl restart fail2ban >/dev/null 2>&1 || true
  # The server answers before its jails are loaded; give it a moment.
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    fail2ban-client status sshd >/dev/null 2>&1 && break
    sleep 1
  done
  fail2ban-client status sshd >/dev/null 2>&1 \
    || warn "fail2ban's sshd jail is not running (journalctl -u fail2ban)"
fi

if ! skipped ssh; then
  if ! key_login_works; then
    # The session running this would survive, and the next login would not. A
    # VPS handed over as root + password is exactly this case.
    warn "SSH: NOT disabling password login — $why"
  else
    say "SSH: key-only (password auth off)"
    dropin="/etc/ssh/sshd_config.d/10-${ssh_tag}.conf"
    mkdir -p /etc/ssh/sshd_config.d
    # An earlier run's drop-in is set aside, not overwritten: it is what goes
    # back if sshd rejects the new one, however this run ends. The name does
    # not end in .conf, so sshd does not read it.
    backup=""
    restore_dropin() { if [ -n "$backup" ]; then mv -f -- "$backup" "$dropin"; backup=""; fi; }
    if [ -e "$dropin" ]; then
      backup="$(mktemp /etc/ssh/sshd_config.d/.ops-previous.XXXXXX)"
      trap restore_dropin EXIT
      mv -f -- "$dropin" "$backup"
    fi
    # Root login is tightened only from "yes". Ours is read first and the first
    # value wins, so writing it always turned a stricter "no" further down into
    # prohibit-password. Asked with our own file out of the way.
    root_login="$(sshd_global permitrootlogin)" || die "SSH: sshd cannot read its configuration; nothing changed there"
    {
      echo "PasswordAuthentication no"
      echo "KbdInteractiveAuthentication no"
      echo "ChallengeResponseAuthentication no"
      if [ "$root_login" = yes ]; then echo "PermitRootLogin prohibit-password"; fi
    } >"$dropin"
    # Validate BEFORE reloading, and undo rather than leave a host that refuses
    # every login. Reload, never restart: a restart would drop this session.
    # Then ask again whether a key gets the operator in: with an earlier version's
    # PermitRootLogin line gone, it may not.
    if ! out="$(sshd -t 2>&1)"; then
      rm -f -- "$dropin"
      restore_dropin
      warn "SSH: sshd rejected the config, change reverted, auth left untouched: $out"
    elif ! key_login_works; then
      rm -f -- "$dropin"
      restore_dropin
      warn "SSH: NOT disabling password login, change reverted, auth left untouched — $why"
    else
      if [ -n "$backup" ]; then rm -f -- "$backup"; backup=""; fi
      # Until sshd reloads, it goes on with the old settings, whatever -T says.
      reloaded=""
      for u in ssh sshd; do
        systemctl is-active --quiet "$u" 2>/dev/null || continue
        reloaded=no
        if out="$(systemctl reload "$u" 2>&1)" && systemctl is-active --quiet "$u"; then reloaded=yes; fi
        break
      done
      # Socket-activated and not started yet: it reads the new file when it is.
      if [ -z "$reloaded" ] && systemctl is-active --quiet ssh.socket 2>/dev/null; then reloaded=yes; fi
      if [ "$reloaded" != yes ]; then
        warn "SSH: sshd did not reload, so it still runs with the old settings: ${out:-no running ssh or sshd service found}"
      fi
      # sshd keeps the FIRST value it reads, so any file sorting before ours
      # that says "yes" wins, and writing ours changed nothing. Check what sshd
      # will actually do instead of trusting that the file was written.
      if password_login; then
        warn "SSH: password login is STILL ON — a setting read before $dropin, or an -o option on sshd's command line, overrides it. sshd keeps the first value it finds; look at:"
        grep -lsiE '^[[:space:]]*(PasswordAuthentication|KbdInteractiveAuthentication)[[:space:]]+yes' \
          /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf | sed 's/^/     /' >&2 || true
      fi
      if [ "$(sshd_global permitrootlogin)" = yes ]; then
        warn "SSH: root login with a password is still allowed — a PermitRootLogin yes read before $dropin overrides it"
      fi
      blocks="$(match_passwords)"
      if [ -n "$blocks" ]; then
        warn "SSH: password login is STILL ON for some logins — a Match block turns it on, and a Match block overrides $dropin:"
        sed 's/^/     /' <<<"$blocks" >&2
      fi
    fi
  fi
fi

# What the host looks like now, read back from the system rather than echoed
# from what this script meant to do.
summary() {
  local pw=off blocks
  echo "--- [harden] this host now"
  if ufw status 2>/dev/null | grep -q '^Status: active'; then
    echo "firewall   on, inbound allowed only to:"
    ufw status | awk '/ALLOW/ {printf "             %s\n", $0}'
    if command -v docker >/dev/null 2>&1; then
      echo "             and any port Docker publishes: Docker's own rules come before ufw's"
    fi
  else
    echo "firewall   OFF"
  fi
  echo "updates    unattended-upgrades $(systemctl is-active unattended-upgrades 2>/dev/null || true)"
  echo "fail2ban   $(systemctl is-active fail2ban 2>/dev/null || true)"
  blocks="$(match_passwords | paste -sd' ' -)"
  if password_login; then pw=ON; elif [ -n "$blocks" ]; then pw="ON for some logins (Match block: $blocks)"; fi
  if [ "$pw" = off ] && [ "${reloaded:-yes}" != yes ]; then pw="off in the config, but sshd has not reloaded it"; fi
  echo "ssh        password login $pw"
}
summary

if [ "$problems" -gt 0 ]; then
  echo "!! [harden] finished with $problems problem(s) above — this host is NOT fully hardened" >&2
  exit 1
fi
say "done"
}

# ============================================================================
# server.sh cleanup
# ============================================================================

help_cleanup() {
cat <<'HELP_END'
server.sh cleanup — reclaim disk space from what a Linux machine accumulates and
does not need: package caches, old temp files, an oversized journal, old
rotated logs, crash dumps, thumbnails. REPORTS BY DEFAULT; deletes nothing
without --apply.


  ./server.sh cleanup                      # what each category would free
  sudo ./server.sh cleanup --apply         # clean, and report what was freed
  ./server.sh cleanup --only journal,temp
  sudo ./server.sh cleanup --apply --older-than 14

Categories (all run unless --only or --skip says otherwise):
  package-cache  downloaded packages: apt-get clean, dnf clean packages,
                 pacman -Sc (keeps the versions installed)
  temp           files in /tmp and /var/tmp untouched (modified, accessed,
                 changed) for 7 days; never service-private directories,
                 sockets or the X11 directories
  journal        the systemd journal above --journal-max, via journalctl
                 --vacuum-size
  rotated-logs   logs in /var/log as logrotate names them (x.1, x.2.gz,
                 x-20260131.gz, x.old), older than 30 days; not other
                 numbered files, such as MySQL's binary logs
  crash-dumps    /var/crash and systemd coredumps older than 7 days
  thumbnails     each user's ~/.cache/thumbnails, regenerated on demand;
                 not where a symlink leads

Opt-in categories, run only when named with --include (or --only):
  docker         dangling images and the build cache — never tagged images,
                 containers, volumes or networks
  autoremove     packages installed only as dependencies of something since
                 removed, old kernels included: apt-get autoremove, dnf
                 autoremove, pacman orphans. Opt-in because "a dependency" is
                 the package manager's record, not the user's intent
  snap-revisions disabled snap revisions, kept by snapd after each refresh

With --root, autoremove and snap-revisions are reported and never applied:
apt's -o Dir moves where it reads, but removing still runs the host's dpkg.

Never touched: documents, downloads, the trash, anything a user made.

Options — every input is one; nothing else is read from the environment
except HOME (whose thumbnails, when not root):
  --apply              clean; without it nothing is deleted. Without root,
                       only what needs none (thumbnails, docker) is cleaned,
                       and the rest is said to need root
  --only <list>        only these categories; repeatable or commas
  --skip <list>        all but these
  --include <list>     add opt-in categories to the default ones
  --older-than <days>  one age limit for temp, rotated-logs and crash-dumps
                       (default 7, 30, 7). 0 means any age — for emptying a
                       machine about to become an image, not a live one
  --journal-max <size> keep the journal to this size (default 500M); K, M, G
  --format <f>         table (default), tsv or json
  --root <dir>         clean the system mounted at <dir> instead of this one
  -h, --help           this text

The cleaning is done by each package manager's own tool where there is one:
it knows what is in use. What was freed is measured, not assumed: each
category is sized again afterwards. Exits 1 when a category could not be sized
or cleaned, a file that could not be deleted included.
HELP_END
}

action_cleanup() {

die()  { echo "cleanup: $*" >&2; exit 1; }
note() { echo "cleanup: $*" >&2; }
usage() { help_cleanup; }

ALL="package-cache temp journal rotated-logs crash-dumps thumbnails"
OPTIN="docker autoremove snap-revisions"
# What can be cleaned without root: a user's own files, and a Docker daemon
# the user can reach — rootless, or through the docker group.
USERLEVEL="thumbnails docker"
APPLY=0 ONLY=() SKIP=() INCLUDE=() AGE="" JMAX="500M" FORMAT="table" ROOT=""
while [ $# -gt 0 ]; do
  case "$1" in --*=*) set -- "${1%%=*}" "${1#*=}" "${@:2}" ;; esac
  case "$1" in
    --only|--skip|--include|--older-than|--journal-max|--format|--root)
      [ $# -ge 2 ] && [ -n "$2" ] || die "$1 needs a value (try --help)" ;;
  esac
  case "$1" in
    --apply)       APPLY=1; shift ;;
    --only)        IFS=', ' read -r -a v <<<"$2"; ONLY+=("${v[@]}"); shift 2 ;;
    --skip)        IFS=', ' read -r -a v <<<"$2"; SKIP+=("${v[@]}"); shift 2 ;;
    --include)     IFS=', ' read -r -a v <<<"$2"; INCLUDE+=("${v[@]}"); shift 2 ;;
    --older-than)  [[ "$2" =~ ^[0-9]+$ ]] || die "--older-than '$2' is not a number of days"; AGE="$2"; shift 2 ;;
    --journal-max) [[ "$2" =~ ^[0-9]+[KMG]?$ ]] || die "--journal-max '$2': a size like 500M or 2G"; JMAX="$2"; shift 2 ;;
    --format)      FORMAT="$2"; shift 2 ;;
    --root)        ROOT="${2%/}"; shift 2 ;;
    -h|--help)     usage; exit 0 ;;
    *)             die "unknown argument '$1' (try --help)" ;;
  esac
done
case "$FORMAT" in table|tsv|json) ;; *) die "--format '$FORMAT': table, tsv or json" ;; esac
for c in "${ONLY[@]}" "${SKIP[@]}" "${INCLUDE[@]}"; do
  case " $ALL $OPTIN " in *" $c "*) ;; *) die "unknown category '$c'. Categories: $ALL; opt-in: $OPTIN" ;; esac
done
[ -z "$ROOT" ] || [ -d "$ROOT" ] || die "--root: $ROOT is not a directory"
IS_ROOT=0; [ "$(id -u)" = 0 ] && IS_ROOT=1
# A directory of the system being cleaned, reached without a symlink. Under
# --root a link such as var/log -> /var/log leads out, to THIS machine. Without
# --root these paths are root's own, and a link there is how it was set up.
plain_dir() { # path under the root
  [ -d "$ROOT/$1" ] || return 1
  [ -n "$ROOT" ] || return 0
  [ "$(realpath -e -- "$ROOT/$1")" = "$(realpath -e -- "$ROOT")/$1" ]
}
# Without root, --apply cleans what needs none and leaves the rest, saying so —
# as server.ps1 cleanup does on Windows.
NOROOT_APPLY=0
[ "$APPLY" = 1 ] && [ "$IS_ROOT" = 0 ] && [ -z "$ROOT" ] && NOROOT_APPLY=1

TEMP_AGE="${AGE:-7}" LOG_AGE="${AGE:-30}" DUMP_AGE="${AGE:-7}"
# find arguments for "older than N days by every measure"; nothing for 0.
older() { # days measure…
  local d="$1"; shift
  [ "$d" = 0 ] && return 0
  local m; for m in "$@"; do printf -- '-%s\0+%s\0' "$m" "$d"; done
}
# Read into arrays once, so paths and flags stay separate words.
mapfile -d '' TEMP_OLD < <(older "$TEMP_AGE" mtime atime ctime)
mapfile -d '' LOG_OLD < <(older "$LOG_AGE" mtime)
mapfile -d '' DUMP_OLD < <(older "$DUMP_AGE" mtime)

# Default categories run unless left out; opt-in ones only when named.
selected() {
  local c="$1"
  if [ "${#ONLY[@]}" -gt 0 ]; then case " ${ONLY[*]} " in *" $c "*) ;; *) return 1 ;; esac
  else
    case " $OPTIN " in *" $c "*) case " ${INCLUDE[*]} " in *" $c "*) ;; *) return 1 ;; esac ;; esac
  fi
  case " ${SKIP[*]} " in *" $c "*) return 1 ;; esac
  return 0
}

# Every category is two functions: size_<c> prints "<bytes> <items>" for what
# would go, clean_<c> removes it. Freed is size before minus size after.
#
# clean_<c> runs inside `if !`, and there bash switches set -e off for the
# whole function: a failed apt-get was carried past and reported as success.
# So every step checks its own result, `|| return 1`, instead of relying on it.

# Sum of sizes and count from a NUL-separated list of files.
sum_sizes() { awk '{ b += $1; n++ } END { printf "%d %d\n", b, n }'; } # one size a line
sum_files() { xargs -0 -r stat -c %s -- 2>/dev/null | awk '{ b += $1; n++ } END { printf "%d %d\n", b, n }'; }
bytes_of() { # 500M -> bytes
  local n="${1%[KMG]}"
  case "$1" in *K) echo $((n * 1024)) ;; *M) echo $((n * 1048576)) ;; *G) echo $((n * 1073741824)) ;; *) echo "$n" ;; esac
}

# --- package-cache --------------------------------------------------------------

# archives too: a link there takes apt-get clean out of --root just the same.
apt_cache() { plain_dir var/cache/apt && { [ ! -e "$ROOT/var/cache/apt/archives" ] || plain_dir var/cache/apt/archives; }; }
dnf_cache() { plain_dir var/cache/dnf || plain_dir var/cache/libdnf5; }
pacman_cache() { plain_dir var/cache/pacman/pkg; }
apt_cache_files() {
  apt_cache || return 0
  find "$ROOT/var/cache/apt" -xdev \( -path "$ROOT/var/cache/apt/archives/*.deb" -o \
    -path "$ROOT/var/cache/apt/archives/partial/*" -o -name '*.bin' \) -type f -print0 2>/dev/null || true
}
dnf_cache_files() {
  dnf_cache || return 0
  find "$ROOT/var/cache/dnf" "$ROOT/var/cache/libdnf5" -xdev -type f -name '*.rpm' -print0 2>/dev/null || true
}
# pacman -Sc keeps the version of each package that is installed and removes
# the rest; sized by the same rule, read from the local database.
pacman_cache_files() {
  local cache="$ROOT/var/cache/pacman/pkg" f base rest arch rel ver name
  pacman_cache || return 0
  for f in "$cache"/*.pkg.tar.*; do
    [ -f "$f" ] || continue
    case "$f" in *.sig) continue ;; esac
    base="$(basename "$f")"; rest="${base%.pkg.tar.*}"
    arch="${rest##*-}"; rest="${rest%-*}"; rel="${rest##*-}"; rest="${rest%-*}"
    ver="${rest##*-}"; name="${rest%-*}"
    [ -d "$ROOT/var/lib/pacman/local/$name-$ver-$rel" ] && continue
    printf '%s\0' "$f"
    # An if, not `[ ] && printf`: as the loop's last command, a package with no
    # signature made the whole function fail, and the cache "could not be sized".
    if [ -f "$f.sig" ]; then printf '%s\0' "$f.sig"; fi
  done
  return 0
}
size_package_cache() {
  { apt_cache_files; dnf_cache_files; pacman_cache_files; } | sum_files
}
how_package_cache() {
  local h=()
  apt_cache && h+=("apt-get clean")
  dnf_cache && h+=("dnf clean packages")
  pacman_cache && h+=("pacman -Sc")
  local IFS=,; echo "${h[*]:-no package manager cache}"
}
clean_package_cache() {
  if apt_cache && command -v apt-get >/dev/null 2>&1; then
    if [ -n "$ROOT" ]; then apt-get -o "Dir=$ROOT/" clean || return 1; else apt-get clean || return 1; fi
  fi
  if dnf_cache && command -v dnf >/dev/null 2>&1; then
    dnf ${ROOT:+--installroot "$ROOT"} -q clean packages >/dev/null || return 1
  fi
  if pacman_cache && command -v pacman >/dev/null 2>&1; then
    pacman ${ROOT:+--root "$ROOT" --cachedir "$ROOT/var/cache/pacman/pkg"} -Sc --noconfirm >/dev/null || return 1
  fi
}

# --- temp ---------------------------------------------------------------------

# Untouched by every measure systemd-tmpfiles uses — modified, accessed, and
# changed — and never inside what belongs to a running service or a session.
# The *_files functions print each file's size, or, given find actions
# (the clean_* functions pass $DELETE), run those instead. Removing by a path
# printed earlier re-resolved every directory in it, so a user who swapped one
# of their own directories for a symlink in between redirected root's unlink
# to another directory (LytronHQ/ops#103). -execdir runs rm inside the
# directory find itself walked, on ./name, so nothing is resolved again.
# rm's errors go to stdout because find's own go nowhere: a file vanishing
# mid-walk is normal, a file that would not go is a failure to report.
DELETE=(-execdir sh -c 'rm -f -- "$@" 2>&1' sh {} +)
# Run a *_files function to delete; anything printed is a delete that failed.
delete_with() {
  local out; out="$("$1" "${DELETE[@]}")"
  [ -z "$out" ] || { echo "$out"; return 1; }
}
temp_files() {
  local d act=(-printf '%s\n'); [ $# -eq 0 ] || act=("$@")
  for d in tmp var/tmp; do
    plain_dir "$d" || continue
    find "$ROOT/$d" -xdev -mindepth 1 \
      \( -name 'systemd-private-*' -o -name 'snap-private-tmp' -o -name '.X11-unix' -o -name '.ICE-unix' \
         -o -name '.XIM-unix' -o -name '.font-unix' -o -name '.Test-unix' \) -prune -o \
      -type f "${TEMP_OLD[@]}" "${act[@]}" 2>/dev/null || true
  done
}
size_temp() { temp_files | sum_sizes; }
how_temp() { [ "$TEMP_AGE" = 0 ] && echo "any age" || echo "untouched for ${TEMP_AGE}+ days"; }
clean_temp() {
  # Directories old enough to go once empty — listed BEFORE their files are
  # removed, because removing a file makes its directory new again, and then
  # it stayed behind. Listed by device and inode, not by name: a newline in a
  # name made two paths of one, and rmdir acted on the second, outside /tmp
  # (LytronHQ/ops#123). find walks again, deepest first, and rmdir runs inside
  # the directory it is in, on ./name; it only ever removes an empty one, and
  # says when that fails. A mount point, or one filled meanwhile, is left alone.
  # The list is an unlinked file: in /tmp, --older-than 0 would delete it.
  local d list rc=0 out
  list="$(mktemp)" || return 1
  { rm -f -- "$list"
    for d in tmp var/tmp; do
      plain_dir "$d" || continue
      find "$ROOT/$d" -xdev -mindepth 1 \( -name 'systemd-private-*' -o -name 'snap-private-tmp' -o -name '.*-unix' \) -prune -o \
        -type d "${TEMP_OLD[@]:0:2}" -printf '%D:%i\n' 2>/dev/null >&9 || true
    done
    delete_with temp_files || rc=1
    for d in tmp var/tmp; do
      plain_dir "$d" || continue
      out="$(find "$ROOT/$d" -xdev -mindepth 1 -depth -type d -empty -execdir sh -c \
        'grep -qxF -- "$(stat -c %d:%i -- "$1")" /proc/self/fd/9 && ! mountpoint -q -- "$1" || exit 0
         e="$(rmdir -- "$1" 2>&1)" || [ ! -d "$1" ] || [ -n "$(ls -A -- "$1")" ] || echo "$PWD: $e"' sh {} \; 2>/dev/null || true)"
      [ -z "$out" ] || { echo "$out"; rc=1; }
    done
  } 9<>"$list"
  return "$rc"
}

# --- journal ------------------------------------------------------------------

journal_dir() {
  if [ -n "$ROOT" ]; then echo "$ROOT/var/log/journal"
  elif [ -d /var/log/journal ]; then echo /var/log/journal
  else echo /run/log/journal; fi
}
journal_usage() { # bytes the journal takes
  local d; d="$(journal_dir)"
  [ -z "$ROOT" ] || plain_dir var/log/journal || { echo 0; return; }
  [ -d "$d" ] && command -v journalctl >/dev/null 2>&1 || { echo 0; return; }
  local out
  out="$(journalctl -D "$d" --disk-usage 2>/dev/null | sed -n 's/.*take up \([0-9.]*[BKMGT]\?\).*/\1/p')"
  awk -v s="${out:-0}" 'BEGIN {
    n = s + 0; u = substr(s, length(s))
    if (u == "K") n *= 1024; else if (u == "M") n *= 1048576; else if (u == "G") n *= 1073741824; else if (u == "T") n *= 1099511627776
    printf "%d\n", n }'
}
# Only ARCHIVED journal files can be vacuumed; the active ones stay whatever
# the limit. So what can go is the excess over the limit, but never more than
# the archived files hold — otherwise the report promised space that no
# cleaning could ever free, and said so again after every run.
size_journal() {
  local used max d archived
  used="$(journal_usage)"; max="$(bytes_of "$JMAX")"; d="$(journal_dir)"
  [ "$used" -gt "$max" ] || { echo "0 -"; return; }
  archived="$(find "$d" -xdev -type f \( -name '*@*.journal' -o -name '*.journal~' \) -print0 2>/dev/null | sum_files | cut -d' ' -f1 || true)"
  archived="${archived:-0}"
  local excess=$((used - max))
  if [ "$archived" -lt "$excess" ]; then echo "$archived -"; else echo "$excess -"; fi
}
how_journal() { echo "kept to $JMAX (journalctl --vacuum-size)"; }
clean_journal() {
  local d; d="$(journal_dir)"
  [ -d "$d" ] || return 0
  [ -z "$ROOT" ] || plain_dir var/log/journal || return 0
  journalctl -D "$d" --vacuum-size="$JMAX" >/dev/null 2>&1 || return 1
}

# --- rotated-logs -------------------------------------------------------------

rotated_files() {
  local act=(-printf '%s\n'); [ $# -eq 0 ] || act=("$@")
  plain_dir var/log || return 0
  # Only names logrotate gives: a rotation number of up to three digits, or a
  # date. "Any number" also took mysql-bin.000001 — a MySQL or MariaDB binary
  # log, needed for replication and recovery (LytronHQ/ops#123) — and "any .gz"
  # took whatever else someone keeps compressed in there.
  # Unreadable directories are expected without root, which is said once up
  # front; they must not make a category look failed. Hence || true on finds.
  find "$ROOT/var/log" -xdev -regextype posix-extended -path "$ROOT/var/log/journal" -prune -o -type f \
    \( -regex '.*\.(0|[1-9][0-9]{0,2})(\.(gz|xz|bz2|zst))?' -o -regex '.*-[0-9]{8,10}(\.log)?\.(gz|xz|bz2|zst)' \
       -o -regex '.*\.old(\.(gz|xz|bz2|zst))?' \) \
    "${LOG_OLD[@]}" "${act[@]}" 2>/dev/null || true
}
size_rotated_logs() { rotated_files | sum_sizes; }
how_rotated_logs() { [ "$LOG_AGE" = 0 ] && echo "any age" || echo "older than $LOG_AGE days"; }
clean_rotated_logs() { delete_with rotated_files; }

# --- crash-dumps --------------------------------------------------------------

dump_files() {
  local d act=(-printf '%s\n'); [ $# -eq 0 ] || act=("$@")
  for d in var/crash var/lib/systemd/coredump; do
    plain_dir "$d" || continue
    find "$ROOT/$d" -xdev -mindepth 1 -type f "${DUMP_OLD[@]}" "${act[@]}" 2>/dev/null || true
  done
}
size_crash_dumps() { dump_files | sum_sizes; }
how_crash_dumps() { [ "$DUMP_AGE" = 0 ] && echo "any age" || echo "older than $DUMP_AGE days"; }
clean_crash_dumps() { delete_with dump_files; }

# --- thumbnails ---------------------------------------------------------------

# The home directories to look in, NUL-separated.
thumbnail_homes() {
  local d
  if [ "$IS_ROOT" = 1 ] || [ -n "$ROOT" ]; then
    for d in "$ROOT"/home/* "$ROOT/root"; do
      if plain_dir "${d#"$ROOT/"}" && [ ! -L "$d" ]; then printf '%s\0' "$d"; fi
    done
  elif [ -d "$HOME" ]; then
    printf '%s\0' "$HOME"
  fi
  return 0
}
# find starts at the home, which its owner cannot replace, and walks down to
# .cache/thumbnails itself, because it never follows a symlink it meets. Started
# at .cache/thumbnails, it was already past a .cache linked to someone else's
# directory, and root deleted the thumbnails there (LytronHQ/ops#123).
thumbnail_files() {
  local h act=(-printf '%s\n'); [ $# -eq 0 ] || act=("$@")
  while IFS= read -r -d '' h; do
    (cd -- "$h" 2>/dev/null && find . -xdev -regextype posix-extended \
      -type d ! -regex '\.(/\.cache(/thumbnails(/.*)?)?)?' -prune -o \
      -type f -path './.cache/thumbnails/*' "${act[@]}" 2>/dev/null) || true
  done < <(thumbnail_homes)
}
size_thumbnails() { thumbnail_files | sum_sizes; }
how_thumbnails() { echo "regenerated on demand"; }
clean_thumbnails() { delete_with thumbnail_files; }

# --- docker (opt-in) ------------------------------------------------------------

# Only what nothing refers to: images left untagged by a newer build, and the
# build cache. Docker's own reclaimable figure counts every unused image and
# every unused volume — data, as far as this script can know — so it is not
# what is offered here.
docker_ok() { [ -z "$ROOT" ] && command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; }
docker_bytes() { # Docker's "1.2GB" (decimal units) -> bytes
  awk -v s="$1" 'BEGIN { n = s + 0; u = s; sub(/^[0-9.]+/, "", u)
    m = (u == "kB" || u == "KB") ? 1e3 : (u == "MB") ? 1e6 : (u == "GB") ? 1e9 : (u == "TB") ? 1e12 : 1
    printf "%d\n", n * m }'
}
size_docker() {
  docker_ok || { echo "0 0"; return 0; }
  # Each image's UNIQUE size — layers no other image shares. Adding up their
  # plain sizes counted shared base layers once per image: 10.3G claimed where
  # Docker itself put every unused image together at 5.1G.
  local img cache
  img="$(docker system df -v --format '{{range .Images}}{{.Repository}}|{{.Tag}}|{{.UniqueSize}}{{println}}{{end}}' |
    awk -F'|' '$1 == "<none>" && $2 == "<none>" { print $3 }')"
  cache="$(docker system df --format '{{.Type}}|{{.Reclaimable}}|{{.TotalCount}}' | awk -F'|' '$1 == "Build Cache" { split($2, a, " "); print a[1] "|" $3 }')"
  local bytes=0 n=0 u
  while read -r u; do [ -n "$u" ] || continue; bytes=$((bytes + $(docker_bytes "$u"))); n=$((n + 1)); done <<<"$img"
  bytes=$((bytes + $(docker_bytes "${cache%%|*}")))
  echo "$bytes $((n + ${cache##*|}))"
}
how_docker() { docker_ok && echo "dangling images, build cache" || echo "no Docker daemon reachable"; }
clean_docker() {
  docker image prune --force >/dev/null || return 1
  docker builder prune --force >/dev/null || return 1
}

# --- autoremove (opt-in) -------------------------------------------------------

# "<manager> <package>" for each package its manager would autoremove.
autoremove_list() {
  if command -v apt-get >/dev/null 2>&1 && [ -e "$ROOT/var/lib/dpkg/status" ]; then
    local aptopts=()
    [ -z "$ROOT" ] || aptopts=(-o "Dir=$ROOT/" -o "Dir::State::status=$ROOT/var/lib/dpkg/status")
    apt-get "${aptopts[@]}" -s autoremove 2>/dev/null | awk '$1 == "Remv" { print "apt " $2 }' || true
  fi
  if command -v dnf >/dev/null 2>&1 && command -v rpm >/dev/null 2>&1; then
    dnf ${ROOT:+--installroot "$ROOT"} -C -q repoquery --unneeded --qf '%{name}\n' 2>/dev/null | awk 'NF { print "dnf " $1 }' || true
  fi
  if [ -d "$ROOT/var/lib/pacman/local" ] && command -v pacman >/dev/null 2>&1; then
    pacman ${ROOT:+--root "$ROOT"} -Qtdq 2>/dev/null | awk 'NF { print "pacman " $1 }' || true
  fi
  return 0
}
size_autoremove() {
  local list; list="$(autoremove_list)"
  [ -n "$list" ] || { echo "0 0"; return 0; }
  local apt dnf pac kb=0 b=0
  apt="$(awk '$1 == "apt" { print $2 }' <<<"$list")"
  dnf="$(awk '$1 == "dnf" { print $2 }' <<<"$list")"
  pac="$(awk '$1 == "pacman" { print $2 }' <<<"$list")"
  if [ -n "$apt" ]; then
    kb="$(dpkg-query --admindir="$ROOT/var/lib/dpkg" -W -f='${Installed-Size}\n' $apt 2>/dev/null | awk '{ s += $1 } END { printf "%d", s }')"
    b=$((b + kb * 1024))
  fi
  if [ -n "$dnf" ]; then
    b=$((b + $(rpm ${ROOT:+--root "$ROOT"} -q --qf '%{SIZE}\n' $dnf 2>/dev/null | awk '{ s += $1 } END { printf "%d", s }')))
  fi
  if [ -n "$pac" ]; then
    b=$((b + $(find "$ROOT/var/lib/pacman/local" -mindepth 2 -maxdepth 2 -name desc -print0 | xargs -0 -r awk -v want=" $(tr '\n' ' ' <<<"$pac")" '
      FNR == 1 { if (keep) s += size; keep = 0; size = 0 }
      /^%NAME%$/ { getline; keep = index(want, " " $0 " ") > 0 }
      /^%SIZE%$/ { getline; size = $0 }
      END { if (keep) s += size; printf "%d", s }')))
  fi
  echo "$b $(wc -l <<<"$list")"
}
how_autoremove() {
  local m=()
  command -v apt-get >/dev/null 2>&1 && [ -e "$ROOT/var/lib/dpkg/status" ] && m+=("apt-get autoremove")
  command -v dnf >/dev/null 2>&1 && m+=("dnf autoremove")
  [ -d "$ROOT/var/lib/pacman/local" ] && m+=("pacman orphans")
  local IFS=,; local h="${m[*]:-no package manager}"
  [ -z "$ROOT" ] || h="$h; reported only under --root"
  echo "$h"
}
clean_autoremove() {
  [ -z "$ROOT" ] || return 0             # see the header: never under --root
  local list; list="$(autoremove_list)"
  if grep -q '^apt ' <<<"$list"; then
    DEBIAN_FRONTEND=noninteractive apt-get -y -q autoremove >/dev/null || return 1
  fi
  if grep -q '^dnf ' <<<"$list"; then dnf -y -q autoremove >/dev/null || return 1; fi
  if grep -q '^pacman ' <<<"$list"; then
    # shellcheck disable=SC2046
    pacman -Rns --noconfirm $(awk '$1 == "pacman" { print $2 }' <<<"$list") >/dev/null || return 1
  fi
}

# --- snap-revisions (opt-in) ---------------------------------------------------

# "<name> <revision>" for each revision snap lists as disabled. snapd answers
# only for the running system, so nothing under --root.
snap_disabled() {
  [ -z "$ROOT" ] && command -v snap >/dev/null 2>&1 || return 0
  snap list --all --unicode=never --color=never 2>/dev/null | awk 'NR > 1 && $NF ~ /(^|,)disabled(,|$)/ { print $1, $3 }' || true
}
size_snap_revisions() {
  local b=0 n=0 name rev f
  while read -r name rev; do
    [ -n "$name" ] || continue
    n=$((n + 1)); f="/var/lib/snapd/snaps/${name}_${rev}.snap"
    [ -f "$f" ] && b=$((b + $(stat -c %s "$f")))
  done < <(snap_disabled)
  echo "$b $n"
}
how_snap_revisions() { echo "snap remove --revision, disabled ones only"; }
clean_snap_revisions() {
  local name rev
  while read -r name rev; do
    [ -n "$name" ] || continue
    snap remove "$name" --revision="$rev" >/dev/null || return 1
  done < <(snap_disabled)
}

# --- run -----------------------------------------------------------------------

[ "$IS_ROOT" = 1 ] || [ -n "$ROOT" ] || note "not root: some files cannot be read, so sizes may be incomplete"
FAILED="" RESULTS="" LEFT=""
# A place that was refused is a place that was not cleaned: named, and exit 1.
refuse_linked() { # category path…
  local c="$1" p; shift
  selected "$c" || return 0
  for p in "$@"; do
    if [ -d "$ROOT/$p" ] && ! plain_dir "$p"; then
      note "$c: $ROOT/$p is reached through a symlink, which may lead out of --root; left alone"; FAILED+=" $c"
    fi
  done
}
refuse_linked package-cache var/cache/apt var/cache/apt/archives var/cache/dnf var/cache/libdnf5 var/cache/pacman/pkg
refuse_linked temp tmp var/tmp
refuse_linked journal var/log/journal
refuse_linked rotated-logs var/log
refuse_linked crash-dumps var/crash var/lib/systemd/coredump
for c in $ALL $OPTIN; do
  selected "$c" || continue
  fn="${c//-/_}"
  if [ "$NOROOT_APPLY" = 1 ]; then
    case " $USERLEVEL " in *" $c "*) ;; *) LEFT+=" $c"; continue ;; esac
  fi
  if ! before="$("size_$fn")"; then note "could not size $c"; FAILED+=" $c"; continue; fi
  read -r bytes items <<<"$before"
  how="$("how_$fn")"
  # Something to clean: bytes, or items whose size could not be read.
  if [ "$APPLY" = 1 ] && { [ "$bytes" -gt 0 ] || { [ "$items" != "-" ] && [ "$items" -gt 0 ]; }; }; then
    if ! err="$("clean_$fn" 2>&1)"; then
      note "could not clean $c: $(head -1 <<<"$err")"; FAILED+=" $c"
    fi
    read -r after _ <<<"$("size_$fn")"
    bytes=$((bytes - after))
  fi
  RESULTS+="$c	$bytes	$items	$how"$'\n'
done

[ -z "$LEFT" ] || note "not root: left for root:$LEFT"
awk -F'\t' -v fmt="$FORMAT" -v apply="$APPLY" '
  function human(b) {
    if (b >= 1073741824) return sprintf("%.1fG", b / 1073741824)
    if (b >= 1048576) return sprintf("%.1fM", b / 1048576)
    if (b >= 1024) return sprintf("%.1fK", b / 1024)
    return b "B"
  }
  function js(s) { gsub(/\\/, "\\\\", s); gsub(/"/, "\\\"", s); return "\"" s "\"" }
  NF >= 4 { n++; c[n] = $1; b[n] = $2; it[n] = $3; h[n] = $4; total += $2 }
  END {
    col = apply ? "FREED" : "RECLAIMABLE"
    if (fmt == "tsv") {
      print "category\t" tolower(col) "_bytes\titems\thow"
      for (i = 1; i <= n; i++) print c[i] "\t" b[i] "\t" it[i] "\t" h[i]
    } else if (fmt == "json") {
      printf "{\"applied\": %s, \"total_bytes\": %d, \"categories\": [", (apply ? "true" : "false"), total
      for (i = 1; i <= n; i++)
        printf "%s\n  {\"category\": %s, \"bytes\": %d, \"items\": %s, \"how\": %s}", (i > 1 ? "," : ""), js(c[i]), b[i], (it[i] == "-" ? "null" : it[i]), js(h[i])
      print (n ? "\n]}" : "]}")
    } else {
      w = 8; for (i = 1; i <= n; i++) if (length(c[i]) > w) w = length(c[i])
      printf "%-" w "s  %11s  %6s  %s\n", "CATEGORY", col, "ITEMS", "HOW"
      for (i = 1; i <= n; i++) printf "%-" w "s  %11s  %6s  %s\n", c[i], human(b[i]), it[i], h[i]
      printf "%-" w "s  %11s\n", "total", human(total)
      if (!apply) print "(a report: nothing was deleted. --apply to clean.)" > "/dev/stderr"
    }
  }' <<<"$RESULTS"

[ -z "$FAILED" ] || exit 1
}

# ============================================================================
# server.sh inventory
# ============================================================================

help_inventory() {
cat <<'HELP_END'
server.sh inventory — list the software installed on this machine, and which package
manager put each piece there.


  ./server.sh inventory                         # name, version, package manager
  ./server.sh inventory --wide                  # + arch, size, installed, explicit, source, update, summary
  ./server.sh inventory --pm snap,flatpak --search firefox
  ./server.sh inventory --explicit              # only what someone installed on purpose
  ./server.sh inventory --format json > inventory.json
  ./server.sh inventory --refresh               # rescan instead of reading the saved list

Every scan is saved IN FULL — every column, whatever format was asked for —
and later runs read that saved list instead of scanning again. --refresh
rescans; --no-cache neither reads nor writes it.

Package managers (PM column):
  apt      a .deb from a configured repository
  dpkg     a .deb installed by hand, found in no repository
  rpm, pacman, snap, flatpak
  manual   no package manager: an executable in /usr/local/bin, or a
           directory in /opt that no package owns — the curl | sh installs

Options — every input is one; nothing else is read from the environment
except HOME and XDG_CACHE_HOME, which say where the saved list lives:
  --wide               the wide table (same as --format wide)
  --format <f>         table (default), wide, tsv (every column, with a
                       header) or json
  --pm <list>          only these package managers; repeatable or commas
  --search <text>      only names or summaries containing this (any case)
  --explicit           only what was installed on purpose, not as a dependency
  --updates            only what has a newer version known locally
  --refresh            scan now, and replace the saved list
  --no-cache           scan now, and neither read nor write the saved list
  --cache <path>       where the saved list lives
                       (default ~/.cache/ops/inventory.tsv)
  --root <dir>         inventory the system mounted at <dir> — a disk, a
                       chroot, an unpacked container image — instead of this
                       one. dpkg/apt, rpm, pacman and manual are read from it;
                       snap and flatpak describe the running system and are
                       skipped. Not saved unless --cache is given.
  -h, --help           this text

Needs bash and the usual tools (awk, stat, find); nothing to install. It only
reads: it never asks a package manager to refresh or touch the network.
HELP_END
}

action_inventory() {

die()  { echo "inventory: $*" >&2; exit 1; }
note() { echo "inventory: $*" >&2; }
usage() { help_inventory; }

FORMAT="table" PMS=() SEARCH="" EXPLICIT=0 UPDATES=0 MODE="cached" ROOT="" CACHE=""
while [ $# -gt 0 ]; do
  case "$1" in --*=*) set -- "${1%%=*}" "${1#*=}" "${@:2}" ;; esac
  case "$1" in
    --format|--pm|--search|--cache|--root)
      [ $# -ge 2 ] && [ -n "$2" ] || die "$1 needs a value (try --help)" ;;
  esac
  case "$1" in
    --wide)     FORMAT="wide"; shift ;;
    --format)   FORMAT="$2"; shift 2 ;;
    --pm)       IFS=', ' read -r -a v <<<"$2"; PMS+=("${v[@]}"); shift 2 ;;
    --search)   SEARCH="$2"; shift 2 ;;
    --explicit) EXPLICIT=1; shift ;;
    --updates)  UPDATES=1; shift ;;
    --refresh)  MODE="refresh"; shift ;;
    --no-cache) MODE="none"; shift ;;
    --cache)    CACHE="$2"; shift 2 ;;
    --root)     ROOT="${2%/}"; shift 2 ;;
    -h|--help)  usage; exit 0 ;;
    *)          die "unknown argument '$1' (try --help)" ;;
  esac
done
case "$FORMAT" in table|wide|tsv|json) ;; *) die "--format '$FORMAT': table, wide, tsv or json" ;; esac
if [ -n "$ROOT" ]; then
  [ -d "$ROOT" ] || die "--root: $ROOT is not a directory"
  # Another machine's list must not replace this one's saved list.
  [ -n "$CACHE" ] || MODE="none"
fi
CACHE="${CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/ops/inventory.tsv}"
for p in "${PMS[@]}"; do
  case "$p" in apt|dpkg|rpm|pacman|snap|flatpak|manual) ;;
    *) die "--pm '$p': one of apt, dpkg, rpm, pacman, snap, flatpak, manual" ;; esac
done

# The saved list: a marker line, a header, then one row per package. The marker
# is how it knows a file is its own — it refuses to overwrite anything else,
# since --cache can point anywhere.
MARKER="# ops-inventory v1"
COLUMNS_="name	version	pm	arch	size_kb	installed	explicit	source	update	summary"

# Fields must not carry the separators. A summary with a tab or a newline would
# otherwise shift every column after it.
clean() { tr -d '\r' | awk -F'\t' -v OFS='\t' '{ for (i = 1; i <= NF; i++) gsub(/[[:cntrl:]]/, " ", $i); print }'; }

# --- collectors: each prints rows in COLUMNS_ order, "-" for unknown --------

collect_dpkg() {
  command -v dpkg-query >/dev/null 2>&1 || return 0
  [ -e "$ROOT/var/lib/dpkg/status" ] || return 0
  local apt_list="" have_lists=0 aptopts=()
  # Pointed at another root, apt reads that root's status, lists and marks.
  [ -z "$ROOT" ] || aptopts=(-o "Dir=$ROOT/" -o "Dir::State::status=$ROOT/var/lib/dpkg/status")
  if command -v apt >/dev/null 2>&1; then
    # Without package lists (apt update never ran, or they were cleaned, as in
    # most container images) apt calls EVERY package "local". Then repository
    # and hand-installed cannot be told apart, and saying "dpkg" for all of
    # them would be a false alarm on every line.
    if compgen -G "$ROOT/var/lib/apt/lists/*_Packages*" >/dev/null; then
      have_lists=1
    else
      note "apt has no package lists (apt update never ran here), so repository and hand-installed .debs cannot be told apart"
    fi
    apt_list="$(apt "${aptopts[@]}" list --installed 2>/dev/null | tail -n +2 || true)"
  fi
  # Why each was installed comes from apt-mark, not from apt list's flags:
  # apt list drops "automatic" from any package that has an update, which made
  # every upgradable dependency look installed on purpose.
  local auto=""
  command -v apt-mark >/dev/null 2>&1 && auto="$(apt-mark "${aptopts[@]}" showauto 2>/dev/null || true)"
  # When each package was installed: the mtime of its file list, one stat call.
  local dates
  dates="$(find "$ROOT/var/lib/dpkg/info" -maxdepth 1 -name '*.list' -printf '%TY-%Tm-%Td\t%f\n' 2>/dev/null || true)"

  dpkg-query --admindir="$ROOT/var/lib/dpkg" -W -f='${db:Status-Abbrev}\t${Package}\t${Architecture}\t${Version}\t${Installed-Size}\t${binary:Summary}\n' 2>/dev/null |
  awk -F'\t' -v OFS='\t' -v havelists="$have_lists" -v hasapt="$([ -n "$apt_list" ] && echo 1 || echo 0)" \
      -v hasmark="$([ -n "$auto" ] && echo 1 || echo 0)" '
    FILENAME == "/dev/fd/5" { if ($0 != "") isauto[$0] = 1; next }
    FILENAME == "/dev/fd/3" {           # dates: "YYYY-MM-DD<TAB>pkg[:arch].list"
      f = $2; sub(/\.list$/, "", f); date[f] = $1; next
    }
    FILENAME == "/dev/fd/4" {           # apt: "name/suite,now ver arch [flags]"
      split($0, w, " "); split(w[1], ns, "/")
      key = ns[1] ":" w[3]
      suites = ns[2]; gsub(/(^|,)now(,|$)/, ",", suites); gsub(/^,|,$/, "", suites)
      flags = $0; sub(/.*\[/, "", flags); sub(/\].*/, "", flags)
      local_[key] = (flags ~ /local/)
      upd[key] = ""
      if (flags ~ /upgradable to: /) { u = flags; sub(/.*upgradable to: /, "", u); sub(/[,\]].*/, "", u); upd[key] = u }
      src[key] = suites
      seen[key] = 1
      next
    }
    $1 !~ /^ii/ { next }
    {
      name = $2; arch = $3; key = name ":" arch
      d = (key in date) ? date[key] : ((name in date) ? date[name] : "-")
      pm = hasapt ? "apt" : "dpkg"; explicit = "-"; source = "-"; update = "-"
      if (hasmark) explicit = ((name in isauto) || (key in isauto)) ? "no" : "yes"
      if (key in seen) {
        if (havelists && local_[key]) { pm = "dpkg"; source = "local .deb" }
        else if (src[key] != "") source = src[key]
        if (upd[key] != "") update = upd[key]
      }
      print name, $4, pm, arch, ($5 == "" ? "-" : $5), d, explicit, source, update, ($6 == "" ? "-" : $6)
    }' /dev/fd/5 /dev/fd/3 /dev/fd/4 - 3<<<"$dates" 4<<<"$apt_list" 5<<<"$auto"
}

collect_rpm() {
  command -v rpm >/dev/null 2>&1 || return 0
  local rootopt=() dnfroot=()
  [ -z "$ROOT" ] || { rootopt=(--root "$ROOT"); dnfroot=(--installroot "$ROOT"); }
  # rpm does not record why a package was installed; dnf does. -C: from its
  # local state only, never the network. Without dnf, explicit is unknown.
  local user=""
  if command -v dnf >/dev/null 2>&1; then
    user="$(dnf "${dnfroot[@]}" -C -q repoquery --userinstalled --qf '%{name}\n' 2>/dev/null || true)"
  fi
  rpm "${rootopt[@]}" -qa --qf '%{NAME}\t%{EPOCHNUM}:%{VERSION}-%{RELEASE}\t%{ARCH}\t%{SIZE}\t%{INSTALLTIME}\t%{VENDOR}\t%{SUMMARY}\n' 2>/dev/null |
  awk -F'\t' -v OFS='\t' -v hasdnf="$([ -n "$user" ] && echo 1 || echo 0)" '
    FILENAME == "/dev/fd/3" { if ($0 != "") byuser[$0] = 1; next }
    $1 == "gpg-pubkey" { next }         # signing keys, not software
    {
      v = $2; sub(/^0:/, "", v)         # epoch 0 is the default; do not show it
      vendor = ($6 == "(none)" || $6 == "") ? "-" : $6
      explicit = hasdnf ? (($1 in byuser) ? "yes" : "no") : "-"
      print $1, v, "rpm", $3, int($4 / 1024), strftime("%Y-%m-%d", $5), explicit, vendor, "-", $7
    }' /dev/fd/3 - 3<<<"$user"
}

collect_pacman() {
  [ -d "$ROOT/var/lib/pacman/local" ] || return 0
  # The local database directly: one awk over every desc file, no pacman
  # process per package. %REASON% 1 means installed as a dependency; absent
  # means installed explicitly.
  find "$ROOT/var/lib/pacman/local" -mindepth 2 -maxdepth 2 -name desc -print0 2>/dev/null |
  xargs -0 -r awk -v OFS='\t' '
    function flush() {
      if (n != "") print n, v, "pacman", a, int(s / 1024), (d == "" ? "-" : strftime("%Y-%m-%d", d)),
                         (r == "1" ? "no" : "yes"), "-", "-", (desc == "" ? "-" : desc)
      n = v = a = s = d = r = desc = ""
    }
    FNR == 1 { flush() }
    /^%[A-Z]+%$/ { field = $0; next }
    /^$/ { field = ""; next }
    field == "%NAME%" { n = $0 } field == "%VERSION%" { v = $0 } field == "%ARCH%" { a = $0 }
    field == "%SIZE%" { s = $0 } field == "%INSTALLDATE%" { d = $0 } field == "%REASON%" { r = $0 }
    field == "%DESC%" { desc = $0 }
    END { flush() }'
}

collect_snap() {
  [ -z "$ROOT" ] || return 0            # snapd answers for the running system only
  command -v snap >/dev/null 2>&1 || return 0
  snap list --unicode=never --color=never 2>/dev/null | tail -n +2 |
  while read -r name version rev tracking publisher notes; do
    local file="/var/lib/snapd/snaps/${name}_${rev}.snap" size="-" date="-" explicit="yes"
    if [ -f "$file" ]; then
      size=$(( $(stat -c %s "$file") / 1024 ))
      date="$(date -d "@$(stat -c %Y "$file")" +%Y-%m-%d)"
    fi
    # Bases, snapd itself and the like are there because another snap needs them.
    case " ${notes:-} " in *" base "*|*" snapd "*|*" core "*) explicit="no" ;; esac
    case "$name" in core|core[0-9]*|snapd|bare) explicit="no" ;; esac
    # --unicode=never draws the verified-publisher check mark as "**".
    publisher="${publisher%\*\*}"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$name" "$version" snap - "$size" "$date" "$explicit" "${tracking} (${publisher})" - -
  done
}

collect_flatpak() {
  [ -z "$ROOT" ] || return 0            # flatpak answers for the running system only
  command -v flatpak >/dev/null 2>&1 || return 0
  # Both listings, and a failure of either is a failure: only the last one's
  # counted, and a list without the applications was saved as complete.
  local kind rc=0
  for kind in app runtime; do
    flatpak list --"$kind" --columns=application,version,branch,arch,origin,installation,size,name 2>/dev/null |
    awk -F'\t' -v OFS='\t' -v explicit="$([ "$kind" = app ] && echo yes || echo no)" '
      function kb(s,   n, u) {         # "12.3 MB" -> KB
        n = s + 0; u = s; sub(/^[0-9.]+[[:space:]]*/, "", u)
        if (u ~ /^G/) return int(n * 1024 * 1024); if (u ~ /^M/) return int(n * 1024)
        if (u ~ /^k|^K/) return int(n); return (n > 0 ? int(n / 1024) : "-")
      }
      NF >= 5 {
        v = ($2 == "" ? $3 : $2)
        # Runtimes are installed side by side in several branches; flatpak
        # itself tells them apart as name//branch, and so does this.
        id = (explicit == "no" && $3 != "") ? $1 "//" $3 : $1
        print id, (v == "" ? "-" : v), "flatpak", ($4 == "" ? "-" : $4), kb($7), "-", explicit,
              $5 " (" $6 ")", "-", ($8 == "" ? "-" : $8)
      }' || rc=1
  done
  return "$rc"
}

collect_manual() {
  # Owned by a package? Then it is that package's, not manual.
  # $1 is a path as the inspected system sees it (/opt/x), under $ROOT here.
  owned() {
    { [ -e "$ROOT/var/lib/dpkg/status" ] && dpkg --admindir="$ROOT/var/lib/dpkg" -S "$1" >/dev/null 2>&1; } ||
    { command -v rpm >/dev/null 2>&1 && rpm ${ROOT:+--root "$ROOT"} -qf "$1" >/dev/null 2>&1; } ||
    { command -v pacman >/dev/null 2>&1 && pacman ${ROOT:+--root "$ROOT"} -Qo "$1" >/dev/null 2>&1; }
  }
  local f path
  for f in "$ROOT"/usr/local/bin/* "$ROOT"/opt/*; do
    [ -e "$f" ] || continue
    [ -d "$f" ] || [ -x "$f" ] || continue
    path="${f#"$ROOT"}"
    owned "$path" && continue
    local size date
    size="$(du -sk "$f" 2>/dev/null | cut -f1)"
    date="$(date -d "@$(stat -c %Y "$f")" +%Y-%m-%d)"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$(basename "$f")" - manual - "${size:--}" "$date" yes "$path" - -
  done
}

# One package manager that cannot be read must not cost the whole list, nor
# pass for a complete one. Each collector runs on its own; a failure is named,
# the rest is still shown, the run exits non-zero, and the partial list is not
# saved — a later run would otherwise read it back as the truth.
INCOMPLETE=""
scan() {
  [ -z "$ROOT" ] || note "inventory of $ROOT; snap and flatpak are skipped (they describe the running system only)"
  local c raw; raw="$(mktemp)"
  for c in dpkg rpm pacman snap flatpak manual; do
    if ! "collect_$c" >> "$raw"; then
      note "could not read $c's package database; the list below is missing it"
      INCOMPLETE+=" $c"
    fi
  done
  clean < "$raw" | awk -F'\t' 'NF == 10' | LC_ALL=C sort -t$'\t' -f -k1,1 -k3,3
  rm -f "$raw"
}

# --- the saved list ------------------------------------------------------------

is_inventory() { case "$(head -1 "$1" 2>/dev/null)" in "$MARKER"|"$MARKER "*) return 0 ;; esac; return 1; }

save() { # rows-file
  local dir; dir="$(dirname "$CACHE")"
  if [ -e "$CACHE" ] && ! is_inventory "$CACHE"; then
    note "not saving: $CACHE exists and is not an inventory file (choose another --cache)"
    return 0
  fi
  mkdir -p "$dir"
  local tmp; tmp="$(mktemp "$dir/.inventory.XXXXXX")"
  { echo "$MARKER host=${ROOT:-$(hostname)} scanned=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "$COLUMNS_"
    cat "$1"; } > "$tmp"
  mv "$tmp" "$CACHE"
}

# A package database newer than the saved list means the list may be out of
# date. Said, not acted on: reading the saved list was asked for.
stale() {
  local db
  for db in /var/lib/dpkg/status /var/lib/rpm /var/lib/pacman/local /var/lib/snapd/state.json \
            /var/lib/flatpak /usr/local/bin /opt; do
    [ -e "$ROOT$db" ] && [ "$ROOT$db" -nt "$CACHE" ] && return 0
  done
  return 1
}

ROWS="$(mktemp)"
trap 'rm -f "$ROWS"' EXIT

if [ "$MODE" = "cached" ] && is_inventory "$CACHE"; then
  tail -n +3 "$CACHE" > "$ROWS"
  scanned="$(head -1 "$CACHE" | sed -n 's/.*scanned=\([^ ]*\).*/\1/p')"
  note "from the list saved $scanned in $CACHE (--refresh to scan again)"
  stale && note "a package database has changed since then; this list may be out of date"
else
  [ "$MODE" = "cached" ] && [ -e "$CACHE" ] && ! is_inventory "$CACHE" \
    && die "$CACHE is not an inventory file; choose another --cache"
  scan > "$ROWS"
  if [ -n "$INCOMPLETE" ]; then
    [ "$MODE" = "none" ] || note "not saving an incomplete list"
  elif [ "$MODE" != "none" ]; then
    save "$ROWS"
  fi
fi

# --- filter and render ----------------------------------------------------------

awk -F'\t' -v OFS='\t' -v fmt="$FORMAT" -v pms=" ${PMS[*]} " -v q="$SEARCH" \
    -v onlyexplicit="$EXPLICIT" -v onlyupdates="$UPDATES" -v cols="$COLUMNS_" '
  function human(kb) {
    if (kb !~ /^[0-9]+$/) return "-"
    if (kb >= 1048576) return sprintf("%.1fG", kb / 1048576)
    if (kb >= 1024) return sprintf("%.1fM", kb / 1024)
    return kb "K"
  }
  function cut(s, n) { return length(s) > n ? substr(s, 1, n - 1) "~" : s }
  function js(s) {
    gsub(/\\/, "\\\\", s); gsub(/"/, "\\\"", s); gsub(/\t/, "\\t", s)
    return "\"" s "\""
  }
  BEGIN { split(cols, name, "\t") }
  {
    if (pms != "  " && index(pms, " " $3 " ") == 0) next
    if (q != "" && index(tolower($1 " " $10), tolower(q)) == 0) next
    if (onlyexplicit && $7 != "yes") next
    if (onlyupdates && ($9 == "-" || $9 == "")) next
    n++; for (i = 1; i <= 10; i++) row[n, i] = $i
    count[$3]++
  }
  END {
    if (fmt == "tsv") {
      print cols
      for (r = 1; r <= n; r++) { line = row[r, 1]; for (i = 2; i <= 10; i++) line = line "\t" row[r, i]; print line }
    } else if (fmt == "json") {
      printf "["
      for (r = 1; r <= n; r++) {
        printf "%s\n  {", (r > 1 ? "," : "")
        for (i = 1; i <= 10; i++) printf "%s%s: %s", (i > 1 ? ", " : ""), js(name[i]), js(row[r, i])
        printf "}"
      }
      print (n ? "\n]" : "]")
    } else {
      if (fmt == "table") { nc = split("1 2 3", c, " "); split("NAME VERSION PM", h, " ") }
      else { nc = split("1 2 3 4 5 6 7 8 9 10", c, " ")
             split("NAME VERSION PM ARCH SIZE INSTALLED EXPLICIT SOURCE UPDATE SUMMARY", h, " ") }
      for (r = 1; r <= n; r++) {
        row[r, 5] = human(row[r, 5]); row[r, 1] = cut(row[r, 1], 60)
        row[r, 2] = cut(row[r, 2], 36); row[r, 8] = cut(row[r, 8], 40)
      }
      for (j = 1; j <= nc; j++) { w[j] = length(h[j]); for (r = 1; r <= n; r++) if (length(row[r, c[j]]) > w[j]) w[j] = length(row[r, c[j]]) }
      line = ""; for (j = 1; j <= nc; j++) line = line (j < nc ? sprintf("%-" w[j] "s  ", h[j]) : h[j]); print line
      for (r = 1; r <= n; r++) {
        line = ""; for (j = 1; j <= nc; j++) line = line (j < nc ? sprintf("%-" w[j] "s  ", row[r, c[j]]) : row[r, c[j]]); print line
      }
      fflush()                           # the table first, then the count after it
      summary = ""; for (p in count) summary = summary sprintf("%s %d, ", p, count[p]); sub(/, $/, "", summary)
      printf "%d packages%s\n", n, (n ? " — " summary : "") > "/dev/stderr"
    }
  }' "$ROWS"

[ -z "$INCOMPLETE" ] || exit 1
}

# ============================================================================

subject_usage() { sed -n '3,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; }
case "${1:-}" in
  harden) shift; action_harden "$@" ;;
  cleanup) shift; action_cleanup "$@" ;;
  inventory) shift; action_inventory "$@" ;;
  -h|--help|help) subject_usage ;;
  "") subject_usage >&2; exit 1 ;;
  *) echo "server.sh: unknown action '$1'. Actions: harden, cleanup, inventory" >&2; exit 1 ;;
esac
