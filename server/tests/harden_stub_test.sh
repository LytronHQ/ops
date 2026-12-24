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
#      off, a second factor required, or a file StrictModes refuses
#   3. PermitRootLogin no is not weakened; yes still becomes prohibit-password
#   4. a Match block that turns passwords on is found, through an Include too,
#      and "password login off" is not claimed
#   5. a failed sshd reload, an inactive firewall, a stopped apt timer and an
#      overridden APT::Periodic each fail the run and are named
#   6. a missing /run/sshd is created; an unreadable sshd config is explained
#   7. a rejected drop-in is undone, and the previous one put back
#   8. --allow with --skip firewall is an error, before anything changes
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/../server.sh"
fail() { echo "FAIL: $*" >&2; exit 1; }

if [ "${1:-}" != --inside ]; then
  for t in sshd ssh-keygen apt-config unshare; do
    PATH="$PATH:/usr/sbin" command -v "$t" >/dev/null || { echo "needs $t"; exit 77; }
  done
  ns=(unshare -m); [ "$(id -u)" = 0 ] || ns=(unshare -Urm)
  "${ns[@]}" true 2>/dev/null || { echo "cannot create a mount namespace here (run it as root)"; exit 77; }
  W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
  rc=0; "${ns[@]}" bash "$0" --inside "$W" || rc=$?
  exit "$rc"
fi

# --- inside: replace /etc and /run, and prove it before running anything -------
umask 022   # sshd refuses a group-writable /run/sshd
W="$2"
mkdir -p "$W/etc/ssh/sshd_config.d" "$W/etc/apt/apt.conf.d" "$W/etc/fail2ban/jail.d" "$W/run" "$W/bin" "$W/st" "$W/home/op/.ssh"
for f in ld.so.cache alternatives nsswitch.conf ssl; do [ ! -e "/etc/$f" ] || cp -a "/etc/$f" "$W/etc/" 2>/dev/null || true; done
printf 'ID=debian\nPRETTY_NAME="Test Debian"\n' > "$W/etc/os-release"
cat > "$W/etc/passwd" <<P
root:x:0:0:root:/root:/bin/bash
sshd:x:0:0::/run/sshd:/usr/sbin/nologin
op:x:0:0::$W/home/op:/bin/bash
P
printf 'root:x:0:\n' > "$W/etc/group"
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
  status*) if [ -e "$W/st/ufw-on" ]; then printf 'Status: active\nDefault: deny (incoming), allow (outgoing)\n'; else echo 'Status: inactive'; fi ;;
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

# A healthy host whose operator has a working key; each case then breaks one thing.
reset() {
  rm -rf "$W/st" /etc/ssh/sshd_config.d /etc/apt/apt.conf.d; mkdir -p "$W/st" /etc/ssh/sshd_config.d /etc/apt/apt.conf.d /run/sshd
  echo ssh.socket > "$W/st/down"; : > "$W/st/ufw.calls"; : > "$W/st/systemctl.calls"
  printf 'Include /etc/ssh/sshd_config.d/*.conf\nUsePAM yes\n' > /etc/ssh/sshd_config
  chmod 755 "$W/home/op"; chmod 700 "$W/home/op/.ssh"
  echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOpstestopstestopstestopstestopstestopstestopst op" > "$W/home/op/.ssh/authorized_keys"
  chmod 600 "$W/home/op/.ssh/authorized_keys"
}
rc=0 out=""
harden() { rc=0; out="$(bash "$SCRIPT" harden --login-user op "$@" 2>&1)" || rc=$?; }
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

echo "PASS"
