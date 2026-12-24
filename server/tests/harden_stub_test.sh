#!/usr/bin/env bash
# harden_stub_test.sh — run the real `server.sh harden` on hosts it could be
# locked out of, without touching this one: in a private mount namespace, with
# its own /etc and /run, the REAL sshd reading that /etc/ssh, and stubs for
# everything that would act on a system (ufw, systemctl, apt-get, fail2ban).
#
#   server/tests/harden_stub_test.sh
#
# harden_test.sh proves the normal case on a real machine; this one covers the
# configurations a CI runner does not have. Without root it uses a user
# namespace, and exits 77 (skipped) where the system does not allow one — the
# CI's harden job runs it as root instead.
#
# What it asserts (LytronHQ/ops#122):
#   1. a port given only in ListenAddress is opened; the unused 22 is not
#   2. password login stays on when a key would not get the operator in: keys
#      off, a second factor required, a file StrictModes refuses or the operator
#      cannot read, an account sshd turns away, a line that is no login key, or
#      an answer that depends on the address the login comes from
#   3. PermitRootLogin no is not weakened; yes still becomes prohibit-password
#   4. a Match block that turns passwords on is found, through an Include too,
#      and "password login off" is not claimed
#   5. a failed sshd reload, an inactive firewall, a stopped apt timer and an
#      overridden APT::Periodic each fail the run and are named
#   6. a missing /run/sshd is created; an unreadable sshd config is explained
#   7. a rejected drop-in is undone, and the previous one put back
#   8. --allow with --skip firewall is an error, before anything changes
#   9. a port given on sshd's command line is opened; ufw is understood in a
#      system set to another language
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/../server.sh"
fail() { echo "FAIL: $*" >&2; exit 1; }

if [ "${1:-}" != --inside ]; then
  for t in sshd ssh-keygen apt-config unshare ss ip; do
    PATH="$PATH:/usr/sbin" command -v "$t" >/dev/null || { echo "needs $t"; exit 77; }
  done
  # -n: the listening sockets of this machine's own sshd are not the test's.
  ns=(unshare -mn); [ "$(id -u)" = 0 ] || ns=(unshare -Urmn)
  "${ns[@]}" true 2>/dev/null || { echo "cannot create a mount namespace here (run it as root)"; exit 77; }
  W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
  rc=0; "${ns[@]}" bash "$0" --inside "$W" || rc=$?
  exit "$rc"
fi

# --- inside: replace /etc and /run, and prove it before running anything -------
umask 022   # sshd refuses a group-writable /run/sshd
W="$2"
chmod 755 "$W"   # op has to get through it to its home
mkdir -p "$W/etc/ssh/sshd_config.d" "$W/etc/apt/apt.conf.d" "$W/etc/fail2ban/jail.d" "$W/run" "$W/bin" "$W/st" "$W/home/op/.ssh" "$W/home/rt/.ssh"
for f in ld.so.cache alternatives nsswitch.conf ssl; do [ ! -e "/etc/$f" ] || cp -a "/etc/$f" "$W/etc/" 2>/dev/null || true; done
printf 'ID=debian\nPRETTY_NAME="Test Debian"\n' > "$W/etc/os-release"
cat > "$W/etc/passwd" <<P
root:x:0:0:root:$W/home/rt:/bin/bash
sshd:x:0:0::/run/sshd:/usr/sbin/nologin
op:x:1000:1000::$W/home/op:/bin/bash
P
printf 'root:x:0:\nop:x:1000:\nstaff:x:50:op\n' > "$W/etc/group"
ssh-keygen -q -t ed25519 -N '' -C op -f "$W/key"; KEY="$(cat "$W/key.pub")"
ssh-keygen -q -t ed25519 -N '' -f "$W/etc/ssh/ssh_host_ed25519_key"
touch "$W/etc/ops-test-marker" "$W/run/ops-test-marker"
mount --bind "$W/etc" /etc
mount --bind "$W/run" /run
[ -e /etc/ops-test-marker ] && [ -e /run/ops-test-marker ] || fail "the private /etc and /run are not in place"

cat > "$W/bin/ufw" <<STUB
#!/bin/sh
echo "\$*" >> "$W/st/ufw.calls"
case "\$*" in
  *enable*) [ -e "$W/st/ufw-broken" ] || : > "$W/st/ufw-on" ;;
  status*) if [ -e "$W/st/ufw-on" ] && [ -e "$W/st/german" ] && [ "\${LC_ALL:-}" != C ]; then printf 'Status: Aktiv\nVoreinstellung: verweigern (eingehend)\n'
           elif [ -e "$W/st/ufw-on" ]; then printf 'Status: active\nDefault: deny (incoming), allow (outgoing)\n'; else echo 'Status: inactive'; fi ;;
esac
STUB
# Units in $W/st/down are inactive and stay so, whatever is asked of them.
cat > "$W/bin/systemctl" <<STUB
#!/bin/sh
echo "\$*" >> "$W/st/systemctl.calls"
for u; do :; done
case "\$1" in
  is-active|is-enabled) if grep -qx "\$u" "$W/st/down"; then exit 3; fi ;;
  reload) [ ! -e "$W/st/reload-fails" ] || { echo 'Job for ssh.service failed.' >&2; exit 1; } ;;
esac
exit 0
STUB
printf '#!/bin/sh\nexit 0\n' | tee "$W/bin/apt-get" > "$W/bin/fail2ban-client"
chmod +x "$W/bin/"*
export PATH="$W/bin:$PATH:/usr/sbin"
D=/etc/ssh/sshd_config.d/10-hardening.conf
AK="$W/home/op/.ssh/authorized_keys"

# A healthy host whose operator has a working key; each case then breaks one thing.
reset() {
  rm -rf "$W/st" /etc/ssh/sshd_config.d /etc/apt/apt.conf.d; mkdir -p "$W/st" /etc/ssh/sshd_config.d /etc/apt/apt.conf.d /run/sshd
  echo ssh.socket > "$W/st/down"; : > "$W/st/ufw.calls"; : > "$W/st/systemctl.calls"
  printf 'Include /etc/ssh/sshd_config.d/*.conf\nUsePAM yes\n' > /etc/ssh/sshd_config
  # Everything here belongs to root — a user namespace has no other owner — so
  # op reads its key as "others", as with a key an admin put there by hand.
  chmod 755 "$W/home/op" "$W/home/op/.ssh"; chmod 700 "$W/home/rt/.ssh"
  echo "$KEY" | tee "$AK" > "$W/home/rt/.ssh/authorized_keys"
  chmod 644 "$AK"; chmod 600 "$W/home/rt/.ssh/authorized_keys"
}
rc=0 out=""
harden() { rc=0; out="$(bash "$SCRIPT" harden --login-user op "$@" 2>&1)" || rc=$?; }
harden_as_root() { rc=0; out="$(env -u SUDO_USER bash "$SCRIPT" harden "$@" 2>&1)" || rc=$?; }
conf() { printf '%s\n' "$@" >> /etc/ssh/sshd_config; }
hardened() { [ "$rc" = 0 ] || fail "$CASE: exit $rc: $out"; says "password login off"; }
says() { grep -qF -- "$1" <<<"$out" || fail "$CASE: did not say '$1': $out"; }
fails() { [ "$rc" = 1 ] || fail "$CASE: exit $rc instead of 1: $out"; }
case_() { CASE="$1"; echo "== $1 =="; reset; }
kept_passwords() { fails; says "NOT disabling password login"; [ ! -e "$D" ] || fail "$CASE: password login was disabled"; }

case_ "a healthy host is hardened, twice the same"
harden; [ "$rc" = 0 ] || fail "$CASE: $out"
says "password login off"; grep -qx 'PasswordAuthentication no' "$D" || fail "$CASE: no drop-in"
cp "$D" "$W/st/first"; harden; [ "$rc" = 0 ] || fail "second run: $out"
cmp -s "$D" "$W/st/first" || fail "a second run changed the drop-in"

case_ "a port only in ListenAddress is the one opened"
printf 'ListenAddress 0.0.0.0:2222\nListenAddress [::]:2223\n' >> /etc/ssh/sshd_config
harden --skip updates,fail2ban,ssh
grep -qx 'allow 2222/tcp' "$W/st/ufw.calls" || fail "$CASE: 2222 not allowed: $(cat "$W/st/ufw.calls")"
grep -qx 'allow 2223/tcp' "$W/st/ufw.calls" || fail "$CASE: 2223 (IPv6) not allowed"
grep -qx 'allow 22/tcp' "$W/st/ufw.calls" && fail "$CASE: opened 22, where nothing listens"

case_ "PubkeyAuthentication no keeps password login"
echo 'PubkeyAuthentication no' >> /etc/ssh/sshd_config
harden; kept_passwords; says "PubkeyAuthentication"

case_ "a required second factor keeps password login"
echo 'AuthenticationMethods publickey,keyboard-interactive' >> /etc/ssh/sshd_config
harden; kept_passwords; says "AuthenticationMethods"

case_ "a home StrictModes refuses keeps password login"
chmod 777 "$W/home/op"
harden; kept_passwords; says "$W/home/op is writable by group or others"

case_ "a key file StrictModes refuses keeps password login"
chmod 666 "$W/home/op/.ssh/authorized_keys"
harden; kept_passwords; says "authorized_keys is writable by group or others"

case_ "PermitRootLogin no is not weakened"
echo 'PermitRootLogin no' >> /etc/ssh/sshd_config
harden; [ "$(sshd -T | awk '$1 == "permitrootlogin" { print $2 }')" = no ] || fail "$CASE: $(cat "$D")"

case_ "PermitRootLogin no is restored after an earlier version weakened it"
echo 'PermitRootLogin no' >> /etc/ssh/sshd_config
printf 'PasswordAuthentication no\nPermitRootLogin prohibit-password\n' > "$D"
harden; [ "$(sshd -T | awk '$1 == "permitrootlogin" { print $2 }')" = no ] || fail "$CASE: $(cat "$D")"

case_ "PermitRootLogin yes becomes prohibit-password, on every run"
echo 'PermitRootLogin yes' >> /etc/ssh/sshd_config
for _ in 1 2; do harden; grep -qx 'PermitRootLogin prohibit-password' "$D" || fail "$CASE: $(cat "$D")"; done

case_ "a Match block that enables passwords is named"
printf 'Match User backup\n  PasswordAuthentication yes\n' >> /etc/ssh/sshd_config
harden; fails; says "/etc/ssh/sshd_config:4"
grep -q "password login off" <<<"$out" && fail "$CASE: still claims password login is off"

case_ "a Match block in an included file is named"
printf 'Match Address 10.0.0.0/8\n  passwordauthentication=yes\n' > /etc/ssh/sshd_config.d/50-lan.conf
harden; fails; says "50-lan.conf:2"

case_ "a failed sshd reload is reported"
: > "$W/st/reload-fails"
harden; fails; says "did not reload"
grep -qE '^ssh +password login off$' <<<"$out" && fail "$CASE: still claims password login is off"

case_ "a firewall that did not come up is reported"
: > "$W/st/ufw-broken"
harden; fails; says "firewall is NOT active"

case_ "a stopped apt timer is reported"
echo apt-daily-upgrade.timer >> "$W/st/down"
harden; fails; says "apt-daily-upgrade.timer is not running"

case_ "an overridden APT::Periodic is reported"
echo 'APT::Periodic::Unattended-Upgrade "0";' > /etc/apt/apt.conf.d/99-off
harden; fails; says "APT::Periodic::Unattended-Upgrade is '0'"

case_ "a missing /run/sshd is created"
rmdir /run/sshd
harden; [ "$rc" = 0 ] || fail "$CASE: exit $rc: $out"

case_ "a config sshd cannot read is explained, and nothing changes"
echo 'NoSuchOption yes' >> /etc/ssh/sshd_config
harden; fails; says "NoSuchOption"; [ ! -s "$W/st/ufw.calls" ] || fail "$CASE: the firewall was touched"

case_ "a rejected drop-in gives way to the previous one"
printf 'PasswordAuthentication no\n# from an earlier run\n' > "$D"; cp "$D" "$W/st/first"
# sshd that accepts everything but the test of a new drop-in.
printf '#!/bin/sh\n[ "$1" != -t ] || { echo "bad configuration" >&2; exit 255; }\nexec %s "$@"\n' "$(command -v sshd)" > "$W/bin/sshd"
chmod +x "$W/bin/sshd"; harden; rm -f "$W/bin/sshd"
fails; says "sshd rejected the config"
cmp -s "$D" "$W/st/first" || fail "$CASE: the previous drop-in is gone"
[ -z "$(find /etc/ssh/sshd_config.d -name '.ops-previous*')" ] || fail "$CASE: the backup was left behind"

case_ "--allow with --skip firewall is an error"
harden --skip firewall --allow 10.0.0.0/8:5432
fails; says "--allow is a firewall rule"; [ ! -e "$D" ] || fail "$CASE: it went on anyway"

# --- a key that is there and still would not get the operator in --------------
case_ "a key file the operator cannot read keeps password login"
chmod 600 "$AK"
harden; kept_passwords; says "op' cannot read $AK"

case_ "a .ssh the operator cannot enter keeps password login"
chmod 700 "$W/home/op/.ssh"
harden; kept_passwords; says "op' cannot enter $W/home/op/.ssh"

case_ "root, whom PermitRootLogin no turns away, keeps password login"
conf 'PermitRootLogin no'
harden_as_root; kept_passwords; says "PermitRootLogin"

case_ "root with forced commands only keeps password login"
conf 'PermitRootLogin forced-commands-only'
harden_as_root; kept_passwords; says "PermitRootLogin"

case_ "root with a key is hardened"
harden_as_root; hardened

case_ "root let in only by an earlier drop-in is not cut off by the new one"
conf 'PermitRootLogin no'; printf 'PasswordAuthentication no\nPermitRootLogin prohibit-password\n' > "$D"; cp "$D" "$W/st/first"
harden_as_root; fails; says "PermitRootLogin"
cmp -s "$D" "$W/st/first" || fail "$CASE: the drop-in root depends on was changed"

refused() { # name setting…
  case_ "$1 keeps password login"; shift
  conf "$@"; harden; kept_passwords; says "${1%% *}"
}
refused "DenyUsers" 'DenyUsers bob o?'
refused "DenyUsers from some address" 'DenyUsers op@10.0.0.0/8'
refused "DenyGroups" 'DenyGroups sta*'
refused "AllowUsers without the operator" 'AllowUsers bob op@10.0.0.0/8'
refused "AllowGroups without the operator's" 'AllowGroups wheel'
refused "ForceCommand" 'ForceCommand internal-sftp'
case_ "Allow lists that name the operator do not stop it"
conf 'AllowUsers bob o*' 'AllowGroups wheel staff' 'DenyUsers bob' 'DenyGroups wheel'
harden; hardened

case_ "an account without a login shell keeps password login"
cp /etc/passwd "$W/passwd"; sed '/^op:/s#/bin/bash#/usr/sbin/nologin#' "$W/passwd" > /etc/passwd
harden; cp "$W/passwd" /etc/passwd; kept_passwords; says "shell"

not_a_key() { # name line…
  case_ "$1 is not a key to log in with"; shift
  printf '%s\n' "$@" > "$AK"; harden; kept_passwords
}
not_a_key "a forced command" "no-pty,command=\"echo 'Please login as the user \\\"ubuntu\\\"';sleep 10\" $KEY"; says "command"
not_a_key "a note that mentions one" "TODO paste ssh-ed25519 key here"
not_a_key "a truncated key" "${KEY:0:40}"
not_a_key "a commented key" "# $KEY"; says "has no authorised SSH key"
not_a_key "an expired key" "expiry-time=\"20200101\" $KEY"; says "expiry-time"
not_a_key "a key for some addresses" "from=\"10.0.0.0/8\" $KEY"; says "from"
not_a_key "a certificate authority" "cert-authority $KEY"; says "cert-authority"
case_ "a type sshd does not accept is not a key to log in with"
conf 'PubkeyAcceptedAlgorithms rsa-sha2-512'
harden; kept_passwords; says "ssh-ed25519"

case_ "one usable key among others is enough"
ssh-keygen -q -t ed25519 -N '' -f "$W/key2"
printf '%s\n' "# keys" "" "command=\"true\" $(cat "$W/key2.pub")" "  no-agent-forwarding,environment=\"A=b c\",expiry-time=\"29991231\" $KEY" > "$AK"
harden; hardened

# sshd goes by the first line that has the key, so a plain copy further down
# does not undo a forced command.
case_ "the same key after a forced command is not a login"
printf '%s\n' "command=\"true\" $KEY" "$KEY" > "$AK"
harden; kept_passwords; says "command"

case_ "the same key in a second file after a forced command is not a login"
printf '%s\n' "command=\"true\" $KEY" > "$AK"; echo "$KEY" > "$W/home/op/.ssh/authorized_keys2"; chmod 644 "$W/home/op/.ssh/authorized_keys2"
harden; rm "$W/home/op/.ssh/authorized_keys2"; kept_passwords

case_ "a forced command after the plain key changes nothing"
printf '%s\n' "$KEY" "command=\"true\" $KEY" > "$AK"
harden; hardened

case_ "AuthorizedKeysCommand alone is not proof of a key"
conf 'AuthorizedKeysCommand /bin/true' 'AuthorizedKeysCommandUser nobody'; : > "$AK"
harden; kept_passwords; says "AuthorizedKeysCommand"

# --- answers that depend on where the login comes from ------------------------
case_ "keys accepted from one address only keep password login"
conf 'PubkeyAuthentication no' 'Match Address 127.0.0.1' '  PubkeyAuthentication yes'
harden; kept_passwords; says "/etc/ssh/sshd_config:5"

case_ "a Match LocalPort that changes nothing about logins is no obstacle"
conf 'Match LocalPort 2222' '  X11Forwarding no'
harden; hardened

# --- the rest -------------------------------------------------------------------
case_ "a port on sshd's command line is opened"
"$(command -v sshd)" -D -p 2222 2>/dev/null & sshd_pid=$!
for _ in $(seq 50); do ss -Hltn | grep -q ':2222 ' && break; sleep 0.1; done
harden --skip updates,ssh; kill "$sshd_pid"
grep -qx 'allow 2222/tcp' "$W/st/ufw.calls" || fail "$CASE: $(cat "$W/st/ufw.calls")"
grep -q '^port .*2222' /etc/fail2ban/jail.d/hardening.local || fail "$CASE: fail2ban does not watch it"

case_ "a port on loopback only is not opened"
ip link set lo up
"$(command -v sshd)" -D -p 2299 -o ListenAddress=127.0.0.1 2>/dev/null & sshd_pid=$!
for _ in $(seq 50); do ss -Hltn | grep -q ':2299 ' && break; sleep 0.1; done
ss -Hltn | grep -q '127.0.0.1:2299 ' || fail "$CASE: the second sshd is not listening"
harden --skip updates,ssh; kill "$sshd_pid"
grep -q '2299' "$W/st/ufw.calls" && fail "$CASE: $(cat "$W/st/ufw.calls")"

case_ "passwords turned on by sshd's command line are reported"
"$(command -v sshd)" -D -p 2222 -o PasswordAuthentication=yes 2>/dev/null & sshd_pid=$!
for _ in $(seq 50); do ss -Hltn | grep -q ':2222 ' && break; sleep 0.1; done
harden; kill "$sshd_pid"; fails; says "password login is STILL ON"; says "ssh        password login ON"

case_ "ufw is understood in another language"
: > "$W/st/german"
harden; hardened

echo "PASS"
