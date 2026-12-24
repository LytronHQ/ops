#!/usr/bin/env bash
# vmlab_lifecycle_test.sh — create, stop and destroy against a fake libvirt
# (LytronHQ/ops#120). Nothing here reaches a real hypervisor.
#
#   vmlab/tests/vmlab_lifecycle_test.sh
#
# What it asserts:
#   1. destroy of one prefix keeps the base image another VM still boots from
#   2. a failed undefine keeps the disks and fails
#   3. a stopped VM (domifaddr errors) can be destroyed
#   4. a VM vmlab did not make is never touched, by --all or by --name
#   5. an unreachable libvirt deletes nothing
#   6. a different --image gets its own base; an interrupted copy is not reused
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/../vmlab.sh"
W="$(mktemp -d)"
trap 'rm -rf "$W"' EXIT
FAILED=0
check() { local what="$1"; shift; if ! "$@"; then echo "FAIL: $what" >&2; FAILED=1; fi; }

mkdir -p "$W/bin" "$W/.ssh"
echo "ssh-ed25519 AAAA test" > "$W/.ssh/id_ed25519.pub"
# Domains are files under $W/dom: line 1 the disk path, line 2 the state.
cat > "$W/bin/virsh" <<'V'
#!/usr/bin/env bash
D="$HOME/dom"
[ -e "$HOME/unreachable" ] && exit 1
[ "$1" = -c ] && shift 2
[ "$1" = -q ] && shift
case "$1" in
  list) ls "$D" ;;
  net-info) echo "Active:         yes" ;;
  dominfo) [ -f "$D/$2" ] && echo "Max memory:     1048576 KiB" ;;
  domstate) sed -n 2p "$D/$2" ;;
  domblklist) [ -f "$D/$2" ] && printf ' Target   Source\n----\n vda      %s\n' "$(sed -n 1p "$D/$2")" ;;
  domifaddr) [ "$(sed -n 2p "$D/$2")" = running ] || { echo "domain is not running" >&2; exit 1; }
             echo " vnet0 52:54:00:00:00:01 ipv4 192.168.122.9/24" ;;
  define) xml="$(cat)"; n="$(sed -n 's|.*<name>\(.*\)</name>.*|\1|p' <<<"$xml")"
          printf '%s\nshut off\n' "$(sed -n "s|.*<source file='\(.*qcow2\)'/>.*|\1|p" <<<"$xml")" > "$D/$n" ;;
  start) sed -i '2s/.*/running/' "$D/$2" ;;
  destroy|shutdown) sed -i '2s/.*/shut off/' "$D/$2" ;;
  undefine) [ -e "$HOME/drop-on-undefine" ] && { touch "$HOME/unreachable"; exit 1; }; [ -e "$HOME/no-undefine" ] && exit 1; rm "$D/$2" ;;
esac
V
# qemu-img writes the backing file into the overlay, so tests can read it.
cat > "$W/bin/qemu-img" <<'V'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do case "$1" in -b) base="$2"; shift ;; *.qcow2) disk="$1" ;; esac; shift; done
echo "$base" > "$disk"
V
printf '#!/bin/sh\nwhile [ $# -gt 0 ]; do [ "$1" = -output ] && echo seed > "$2"; shift; done\n' > "$W/bin/genisoimage"
cat > "$W/bin/curl" <<'V'
#!/usr/bin/env bash
url="" out=""; while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift ;; http*) url="$1" ;; esac; shift; done
echo "image of $url" > "$out"
V
printf '#!/bin/sh\nexit 0\n' > "$W/bin/ssh-keygen"
printf '#!/bin/sh\nexit 0\n' > "$W/bin/sleep"
chmod +x "$W/bin"/*
LAB="$W/lab"
run() { PATH="$W/bin:$PATH" HOME="$W" XDG_CACHE_HOME="$W/cache" bash "$SCRIPT" "$@" --dir "$LAB" >"$W/out" 2>&1 </dev/null; }
reset() { rm -rf "$LAB" "$W/dom" "$W/cache" "$W/unreachable" "$W/no-undefine" "$W/drop-on-undefine"; mkdir "$W/dom"; }
make() { run create "$@" || { echo "FAIL: create $*: $(cat "$W/out")" >&2; exit 1; }; }
backing() { cat "$(cat "$LAB/$1.qcow2")"; }

echo "== one prefix destroyed, another's base image stays =="
reset; make --name one; make --name two --prefix other-
run destroy --all --prefix other-
check "base image of vmlab-one was deleted" eval 'backing vmlab-one >/dev/null 2>&1'
run destroy --all
check "base images left after the last VM: $(ls "$LAB" 2>/dev/null)" [ ! -e "$LAB" ]

echo "== a failed undefine keeps the disks =="
reset; make --name one; touch "$W/no-undefine"
run destroy --all; rc=$?
check "a failed undefine reported success" [ "$rc" != 0 ]
check "the disk of a still-defined VM was deleted" [ -f "$LAB/vmlab-one.qcow2" ]

echo "== a stopped VM can be destroyed =="
reset; make --name one; run stop
run destroy --all; rc=$?
check "destroy of a stopped VM: exit $rc $(cat "$W/out")" [ "$rc" = 0 ]
check "stopped VM still defined" [ ! -e "$W/dom/vmlab-one" ]

echo "== a VM vmlab did not make =="
reset; make --name one --prefix web
printf '/var/lib/libvirt/images/prod.qcow2\nrunning\n' > "$W/dom/webserver-prod"
run destroy --all --prefix web
check "--all removed a foreign VM" [ -e "$W/dom/webserver-prod" ]
check "--all left our own VM" [ ! -e "$W/dom/webone" ]
run destroy --name server-prod --prefix web; rc=$?
check "--name of a foreign VM accepted" [ "$rc" != 0 ]
check "--name removed a foreign VM" [ -e "$W/dom/webserver-prod" ]
run stop --name server-prod --prefix web
check "stop shut down a foreign VM" grep -qx running "$W/dom/webserver-prod"

echo "== unreachable libvirt deletes nothing =="
reset; make --name one; touch "$W/unreachable"
run destroy --all; rc=$?
check "an unreachable libvirt reported success" [ "$rc" != 0 ]
check "disks or base deleted without libvirt" eval '[ -f "$LAB/vmlab-one.qcow2" ] && backing vmlab-one >/dev/null'

echo "== each image its own base; a partial copy is not reused =="
reset; make --name one; make --name two --image http://x/debian-12.qcow2
check "--image ignored: $(backing vmlab-two)" grep -q debian-12 "$(cat "$LAB/vmlab-two.qcow2")"
check "the first VM's base changed" grep -q ubuntu "$(cat "$LAB/vmlab-one.qcow2")"
reset
printf '#!/bin/sh\nfor last; do :; done; echo partial > "$last"; exit 1\n' > "$W/bin/cp"; chmod +x "$W/bin/cp"
run create --name one
rm "$W/bin/cp"; make --name one
check "a partial base image was reused: $(backing vmlab-one)" grep -q ubuntu "$(cat "$LAB/vmlab-one.qcow2")"

echo "== libvirt lost in the middle of destroy =="
reset; make --name one; touch "$W/drop-on-undefine"
run destroy --all; rc=$?
check "a lost connection reported success" [ "$rc" != 0 ]
check "disk deleted without knowing the VM is gone" [ -f "$LAB/vmlab-one.qcow2" ]

echo "== a --dir with glob characters =="
reset; LAB="$W/lab[1]"; make --name one; make --name two
run destroy --name two
check "base deleted while vmlab-one uses it" eval 'compgen -G "$W/lab\[1\]/base-*.img" >/dev/null'

echo "== a lab made with a trailing slash by the previous version =="
reset; LAB="$W/lab"; make --name one; sed -i "1s|$LAB/|$LAB//|" "$W/dom/vmlab-one"
run destroy --all
check "its VM is no longer managed" [ ! -e "$W/dom/vmlab-one" ]

[ "$FAILED" = 0 ] || exit 1
echo PASS
