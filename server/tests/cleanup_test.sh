#!/usr/bin/env bash
# cleanup_test.sh — run server.sh cleanup against a fake system under --root and
# check that it removes exactly the junk, and nothing else.
#
#   cleanup/tests/cleanup_test.sh
#
# apt-get is the REAL one, cleaning a cache under the fake root. pacman's and
# dnf's caches are checked for what would be reported: the tools themselves are
# not on a Debian machine, and were run in Fedora and Arch containers instead.
#
# What it asserts:
#   1. a report deletes nothing
#   2. --apply removes the junk in each category, and what it reports as freed
#      is what went
#   3. it never touches user files, protected temp directories, the current
#      log, or anything younger than the age limit
#   4. pacman's cache is sized by pacman -Sc's rule: installed versions stay
#   5. a category whose tool fails is named and fails the run
#   6. --only, --skip, formats, and bad input
#   7. a directory swapped for a symlink after the listing does not redirect
#      the delete out of the cleaned tree (LytronHQ/ops#103)
#   8. rotated-logs takes only names logrotate gives, never a database's
#      binary logs; neither a symlink on the way to a category nor a newline
#      in a name leads a delete elsewhere; a file that would not go is named
#      and fails the run, a directory too; "." in PATH, with which find
#      refuses to delete, changes nothing (LytronHQ/ops#123)
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/../server.sh"
W="$(mktemp -d)"
trap 'rm -rf "$W"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
command -v apt-get >/dev/null || { echo "needs apt-get (Debian/Ubuntu)" >&2; exit 1; }

R="$W/root"
mk() { mkdir -p "$(dirname "$1")"; head -c "${2:-1000}" /dev/zero > "$1"; }

# junk
mk "$R/var/cache/apt/archives/a_1.0_amd64.deb" 5000
mk "$R/var/cache/apt/archives/b_2.0_amd64.deb" 3000
mk "$R/var/cache/apt/archives/partial/c_1.0_amd64.deb" 700
mk "$R/var/cache/apt/pkgcache.bin" 400
mkdir -p "$R/var/lib/apt/lists/partial" "$R/var/lib/dpkg" "$R/etc/apt/apt.conf.d" "$R/etc/apt/preferences.d" "$R/etc/apt/sources.list.d"
touch "$R/var/lib/dpkg/status" "$R/etc/apt/sources.list"
mk "$R/tmp/old.bin" 2000
mk "$R/tmp/nested/deeper/old.txt" 10
mk "$R/var/tmp/old.bin" 3000
mk "$R/var/log/syslog.1" 600
mk "$R/var/log/nginx/access.log.2.gz" 300
mk "$R/var/crash/app.crash" 900
mk "$R/var/lib/systemd/coredump/core.app.1" 800
mk "$R/home/alice/.cache/thumbnails/normal/a.png" 250
mk "$R/root/.cache/thumbnails/large/b.png" 150
# what must survive
mk "$R/home/alice/Downloads/keep.iso" 10
mk "$R/home/alice/.local/share/Trash/files/keep.txt" 10
mk "$R/home/alice/.cache/other/keep.cache" 10
mk "$R/tmp/systemd-private-abc-nginx.service-xyz/tmp/keep" 10
mk "$R/tmp/.X11-unix/X0" 10
mk "$R/var/log/syslog" 10
mk "$R/var/log/journal/keep.journal" 10
mk "$R/var/cache/apt/archives/lock" 0

snapshot() { (cd "$R" && find . -type f | sort); }
run() { bash "$SCRIPT" cleanup --root "$R" "$@" 2>"$W/stderr"; }
row() { run --format tsv "$@" | awk -F'\t' -v c="$CAT" '$1 == c'; }

echo "== a report deletes nothing =="
before="$(snapshot)"
out="$(run --older-than 0)"
[ "$(snapshot)" = "$before" ] || fail "a report changed files"
grep -q "nothing was deleted" "$W/stderr" || fail "the report did not say it deleted nothing"

echo "== the default age keeps everything just made =="
for CAT in temp rotated-logs crash-dumps; do
  [ "$(row --only "$CAT" | cut -f3)" = 0 ] || fail "$CAT selected a file younger than its age limit"
done

echo "== sizes =="
CAT=package-cache; [ "$(row | cut -f2,3)" = $'9100\t4' ] || fail "package-cache size: $(row)"
CAT=temp;          [ "$(row --older-than 0 | cut -f2,3)" = $'5010\t3' ] || fail "temp size: $(row --older-than 0)"
CAT=rotated-logs;  [ "$(row --older-than 0 | cut -f2,3)" = $'900\t2' ] || fail "rotated-logs: $(row --older-than 0)"
CAT=crash-dumps;   [ "$(row --older-than 0 | cut -f2,3)" = $'1700\t2' ] || fail "crash-dumps: $(row --older-than 0)"
CAT=thumbnails;    [ "$(row | cut -f2,3)" = $'400\t2' ] || fail "thumbnails: $(row)"

echo "== --apply removes the junk, and reports what went =="
out="$(run --apply --older-than 0 --format tsv)"
for c in package-cache:9100 temp:5010 rotated-logs:900 crash-dumps:1700 thumbnails:400; do
  [ "$(awk -F'\t' -v c="${c%%:*}" '$1 == c { print $2 }' <<<"$out")" = "${c#*:}" ] || fail "freed for ${c%%:*}: $out"
done
left="$(snapshot)"
for gone in var/cache/apt/archives/a_1.0_amd64.deb var/cache/apt/archives/partial/c_1.0_amd64.deb tmp/old.bin \
            var/tmp/old.bin var/log/syslog.1 var/log/nginx/access.log.2.gz var/crash/app.crash \
            var/lib/systemd/coredump/core.app.1 home/alice/.cache/thumbnails/normal/a.png root/.cache/thumbnails/large/b.png; do
  grep -qx "./$gone" <<<"$left" && fail "$gone is still there"
done
[ ! -d "$R/tmp/nested" ] || fail "emptied old directories were left in /tmp"
for kept in home/alice/Downloads/keep.iso home/alice/.local/share/Trash/files/keep.txt home/alice/.cache/other/keep.cache \
            tmp/systemd-private-abc-nginx.service-xyz/tmp/keep tmp/.X11-unix/X0 var/log/syslog var/log/journal/keep.journal; do
  grep -qx "./$kept" <<<"$left" || fail "$kept was deleted"
done

echo "== pacman: what pacman -Sc removes, nothing installed =="
P="$W/pac"
mk "$P/var/cache/pacman/pkg/nano-9.2-1-x86_64.pkg.tar.zst" 4000
mk "$P/var/cache/pacman/pkg/nano-9.2-1-x86_64.pkg.tar.zst.sig" 100
mk "$P/var/cache/pacman/pkg/tree-2.3.2-1-x86_64.pkg.tar.zst" 5000
mk "$P/var/cache/pacman/pkg/lib32-gcc-libs-15.1.1+r7-1-x86_64.pkg.tar.zst" 6000
# Last in the cache, not installed and without a signature: that combination
# once made the whole category fail to size.
mk "$P/var/cache/pacman/pkg/zstd-1.5.7-1-x86_64.pkg.tar.zst" 900
mkdir -p "$P/var/lib/pacman/local/tree-2.3.2-1" "$P/var/lib/pacman/local/lib32-gcc-libs-15.1.1+r7-1"
out="$(bash "$SCRIPT" cleanup --root "$P" --only package-cache --format tsv 2>"$W/stderr" | tail -1)" \
  || fail "sizing the pacman cache failed: $(cat "$W/stderr")"
[ "$(cut -f2,3 <<<"$out")" = $'5000\t3' ] || fail "pacman cache should be nano, its signature and zstd: $out"

echo "== dnf: cached packages =="
D="$W/dnf"
mk "$D/var/cache/libdnf5/fedora-1234/packages/tree-2.2.1-1.fc44.x86_64.rpm" 7000
mk "$D/var/cache/libdnf5/fedora-1234/repodata/primary.xml.zst" 300
out="$(bash "$SCRIPT" cleanup --root "$D" --only package-cache --format tsv 2>/dev/null | tail -1)"
[ "$(cut -f2,3 <<<"$out")" = $'7000\t1' ] || fail "dnf cache: $out"

echo "== a tool that fails is named and fails the run =="
mk "$R/var/cache/apt/archives/again_1.0_amd64.deb" 100
mkdir -p "$W/bin"; printf '#!/bin/sh\necho "E: Could not lock" >&2; exit 100\n' > "$W/bin/apt-get"; chmod +x "$W/bin/apt-get"
PATH="$W/bin:$PATH" bash "$SCRIPT" cleanup --root "$R" --apply --only package-cache >/dev/null 2>"$W/stderr" && fail "a failed apt-get did not fail the run"
grep -q "could not clean package-cache" "$W/stderr" || fail "not named: $(cat "$W/stderr")"

echo "== docker: opt-in, and only dangling images and build cache =="
mkdir -p "$W/dbin"
cat > "$W/dbin/docker" <<EOF
#!/bin/sh
# A Docker with two dangling images, one tagged image, a volume and a build
# cache. Every call is recorded; prunes empty the dangling set.
echo "\$*" >> "$W/docker.calls"
state="$W/docker.pruned"
case "\$1 \$2" in
  "info "*) exit 0 ;;
  "system df")
    case "\$*" in
      *" -v "*) [ -f "\$state" ] || printf '<none>|<none>|100MB\\n<none>|<none>|50MB\\n'
                printf 'nginx|latest|190MB\\n' ;;
      *) [ -f "\$state" ] && printf 'Build Cache|0B|0\\n' || printf 'Build Cache|30MB (100%%)|4\\n'
         printf 'Local Volumes|3.4GB (100%%)|1\\n' ;;
    esac ;;
  "image prune"|"builder prune") touch "\$state" ;;
esac
exit 0
EOF
chmod +x "$W/dbin/docker"
PATH="$W/dbin:$PATH" bash "$SCRIPT" cleanup --format tsv 2>/dev/null | cut -f1 | grep -qx docker && fail "docker ran without being named"
out="$(PATH="$W/dbin:$PATH" bash "$SCRIPT" cleanup --only docker --format tsv 2>/dev/null | tail -1)"
[ "$(cut -f2,3 <<<"$out")" = $'180000000\t6' ] || fail "docker size should be 150MB unique + 30MB cache, 2 images + 4 cache records: $out"
: > "$W/docker.calls"
out="$(PATH="$W/dbin:$PATH" bash "$SCRIPT" cleanup --apply --include docker --only docker --format tsv 2>"$W/stderr" | tail -1)"
[ "$(cut -f2 <<<"$out")" = 180000000 ] || fail "docker freed: $out $(cat "$W/stderr")"
# Everything but the two read-only calls counts as a change.
destructive="$(grep -vE '^(info|system df)( |$)' "$W/docker.calls" | sort | tr '\n' ';')"
[ "$destructive" = "builder prune --force;image prune --force;" ] || fail "docker was asked to: $destructive"
grep -qE -- '-a( |$)|--all|volume|system prune' "$W/docker.calls" && fail "a prune went beyond dangling images and the build cache"

echo "== without root, --apply does what needs none and says what is left =="
if [ "$(id -u)" != 0 ]; then
  rm -f "$W/docker.pruned"
  out="$(PATH="$W/dbin:$PATH" bash "$SCRIPT" cleanup --apply --only docker,journal,temp --format tsv 2>"$W/stderr")" \
    || fail "a non-root apply failed: $(cat "$W/stderr")"
  grep -q "left for root: temp journal" "$W/stderr" || fail "did not say what was left: $(cat "$W/stderr")"
  [ "$(tail -n +2 <<<"$out" | cut -f1)" = docker ] || fail "a non-root apply ran root categories: $out"
fi

echo "== autoremove: apt's own rule, and never applied under --root =="
A="$W/aroot"
mkdir -p "$A/var/lib/dpkg/info" "$A/var/lib/dpkg/updates" "$A/var/lib/apt/lists/partial" "$A/etc/apt/apt.conf.d" \
         "$A/etc/apt/preferences.d" "$A/etc/apt/sources.list.d" "$A/var/cache/apt/archives/partial"
touch "$A/var/lib/dpkg/available" "$A/etc/apt/sources.list"
arch="$(dpkg --print-architecture)"
for p in "keepme|usedlib|" "usedlib||" "orphanlib||2048"; do
  IFS='|' read -r name dep size <<<"$p"
  { echo "Package: $name"; echo "Status: install ok installed"; echo "Architecture: $arch"; echo "Version: 1.0"
    [ -z "$dep" ] || echo "Depends: $dep"; [ -z "$size" ] || echo "Installed-Size: $size"
    echo "Maintainer: t <t@example.com>"; echo "Description: $name"; echo; } >> "$A/var/lib/dpkg/status"
done
printf 'Package: usedlib\nArchitecture: %s\nAuto-Installed: 1\n\nPackage: orphanlib\nArchitecture: %s\nAuto-Installed: 1\n\n' "$arch" "$arch" \
  > "$A/var/lib/apt/extended_states"
bash "$SCRIPT" cleanup --root "$A" --format tsv 2>/dev/null | cut -f1 | grep -qx autoremove && fail "autoremove ran without being named"
out="$(bash "$SCRIPT" cleanup --root "$A" --only autoremove --format tsv 2>/dev/null | tail -1)"
[ "$(cut -f2,3 <<<"$out")" = $'2097152\t1' ] || fail "autoremove should be orphanlib alone (usedlib is still needed): $out"
grep -q "reported only under --root" <<<"$out" || fail "did not say it is report-only under --root: $out"
cp "$A/var/lib/dpkg/status" "$W/status.before"
out="$(bash "$SCRIPT" cleanup --root "$A" --apply --only autoremove --format tsv 2>/dev/null | tail -1)"
cmp -s "$A/var/lib/dpkg/status" "$W/status.before" || fail "autoremove changed packages under --root"
[ "$(cut -f2 <<<"$out")" = 0 ] || fail "autoremove claimed to free something under --root: $out"

echo "== snap-revisions: only what snap lists as disabled =="
mkdir -p "$W/sbin"
cat > "$W/sbin/snap" <<'EOF'
#!/bin/sh
case "$1 $2" in
  "list --all") cat <<'T'
Name    Version  Rev   Tracking       Publisher    Notes
core22  2024     1000  latest/stable  canonical**  base
core22  2023     900   latest/stable  canonical**  base,disabled
firefox 150      70    latest/stable  mozilla**    -
firefox 149      69    latest/stable  mozilla**    disabled
code    1.2      20    latest/stable  vscode**     disabled,classic
T
  ;;
esac
EOF
chmod +x "$W/sbin/snap"
out="$(PATH="$W/sbin:$PATH" bash "$SCRIPT" cleanup --only snap-revisions --format tsv 2>/dev/null | tail -1)"
[ "$(cut -f3 <<<"$out")" = 3 ] || fail "should count the 3 disabled revisions, not the enabled ones: $out"
PATH="$W/sbin:$PATH" bash "$SCRIPT" cleanup --format tsv 2>/dev/null | cut -f1 | grep -qx snap-revisions && fail "snap-revisions ran without being named"

echo "== a directory swapped for a symlink does not redirect the delete =="
# The swap is made deterministic: the first rm called swaps the user's own
# directory for a symlink to elsewhere, as a racing user would, then runs the
# real rm. A delete by the earlier-listed path would follow it out of the tree.
S="$W/swap"; SR="$S/root"
mk "$SR/home/mallory/.cache/thumbnails/normal/victim.conf" 10
mk "$S/outside/victim.conf" 10
mkdir -p "$S/bin"
cat > "$S/bin/rm" <<SHIM
#!/bin/sh
if [ ! -e "$S/swapped" ]; then
  : > "$S/swapped"
  mv "$SR/home/mallory/.cache/thumbnails/normal" "$SR/home/mallory/.cache/thumbnails/normal.real"
  ln -s "$S/outside" "$SR/home/mallory/.cache/thumbnails/normal"
fi
exec $(command -v rm) "\$@"
SHIM
chmod +x "$S/bin/rm"
PATH="$S/bin:$PATH" bash "$SCRIPT" cleanup --root "$SR" --only thumbnails --apply >/dev/null 2>&1 || true
[ -e "$S/swapped" ] || fail "the swap shim never ran"
[ -e "$S/outside/victim.conf" ] || fail "a swapped-in symlink redirected the delete out of the cleaned tree"

echo "== rotated-logs: logrotate's names only, never a binary log =="
L="$W/logs"
for f in syslog.1 a.log.12.gz messages-20260131.gz app-20260131.log.xz Xorg.0.log.old; do mk "$L/var/log/$f" 10; done
for f in mysql/mysql-bin.000001 mysql/mysql-bin.000002.gz mysql/binlog.000123 mysql/relay-bin.1000000 mysql/mysql-bin.index \
         installer/initial-status.gz app/export.zst syslog; do mk "$L/var/log/$f" 10; done
bash "$SCRIPT" cleanup --root "$L" --only rotated-logs --older-than 0 --apply >/dev/null 2>"$W/stderr" || fail "rotated-logs: $(cat "$W/stderr")"
[ "$(cd "$L/var/log" && find . -type f | LC_ALL=C sort | tr '\n' ' ')" = "./app/export.zst ./installer/initial-status.gz ./mysql/binlog.000123 ./mysql/mysql-bin.000001 ./mysql/mysql-bin.000002.gz ./mysql/mysql-bin.index ./mysql/relay-bin.1000000 ./syslog " ] \
  || fail "rotated-logs left the wrong files: $(cd "$L/var/log" && find . -type f | tr '\n' ' ')"

echo "== a symlinked .cache or thumbnails is not followed =="
T="$W/thumbs"
mk "$W/elsewhere/thumbnails/victim.png" 10
mkdir -p "$T/home/mallory" "$T/home/eve/.cache"
ln -s "$W/elsewhere" "$T/home/mallory/.cache"
ln -s "$W/elsewhere/thumbnails" "$T/home/eve/.cache/thumbnails"
mk "$T/home/bob/.cache/thumbnails/normal/a.png" 10
bash "$SCRIPT" cleanup --root "$T" --only thumbnails --apply >/dev/null 2>&1 || fail "thumbnails with a symlinked .cache failed"
[ -e "$W/elsewhere/thumbnails/victim.png" ] || fail "deleted through a symlinked .cache"
[ ! -e "$T/home/bob/.cache/thumbnails/normal/a.png" ] || fail "a real .cache was not cleaned"

echo "== a place reached through a symlink is refused, and named =="
K="$W/linked"; mk "$W/real-log/syslog.1" 10; mkdir -p "$K/var"; ln -s "$W/real-log" "$K/var/log"
bash "$SCRIPT" cleanup --root "$K" --only rotated-logs --older-than 0 --apply >/dev/null 2>"$W/stderr" && fail "a symlinked var/log did not fail the run"
[ -e "$W/real-log/syslog.1" ] || fail "deleted through a symlinked var/log"
grep -q "rotated-logs: .*reached through a symlink" "$W/stderr" || fail "the symlinked var/log was not named: $(cat "$W/stderr")"

echo "== a newline in a directory name does not make a second path =="
# "x<newline>" holding a copy of the whole path to $W/bystander: listed one per
# line, its second line is that path.
N="$W/newline"; mkdir -p "$W/bystander" "$N/tmp/x"$'\n'"$W/bystander"
mk "$N/tmp/old.bin" 10
# A directory made while files are being deleted was not old when listed: it stays.
mkdir -p "$W/nbin"; printf '#!/bin/sh\ncase "$*" in *./*) mkdir -p "%s" ;; esac\nexec %s "$@"\n' "$N/tmp/new" "$(command -v rm)" > "$W/nbin/rm"; chmod +x "$W/nbin/rm"
PATH="$W/nbin:$PATH" bash "$SCRIPT" cleanup --root "$N" --only temp --older-than 0 --apply >/dev/null 2>&1 || fail "temp with a newline in a name failed"
[ -d "$W/bystander" ] || fail "removed a directory outside tmp"
[ "$(ls -A "$N/tmp")" = new ] || fail "tmp should hold only the new directory: $(ls -A "$N/tmp")"

echo "== a file that cannot be deleted is named and fails the run =="
if [ "$(id -u)" != 0 ]; then
  F="$W/stuck"
  mk "$F/tmp/d/stuck-temp" 10; mk "$F/var/log/d/stuck-log.1" 10; mk "$F/var/crash/d/stuck-crash" 10
  mk "$F/home/bob/.cache/thumbnails/d/stuck-thumb" 10
  chmod 555 "$F/tmp/d" "$F/var/log/d" "$F/var/crash/d" "$F/home/bob/.cache/thumbnails/d"
  for c in temp:stuck-temp rotated-logs:stuck-log.1 crash-dumps:stuck-crash thumbnails:stuck-thumb; do
    bash "$SCRIPT" cleanup --root "$F" --only "${c%%:*}" --older-than 0 --apply >/dev/null 2>"$W/stderr" && fail "${c%%:*}: a failed delete exited 0"
    grep -q "could not clean ${c%%:*}" "$W/stderr" || fail "${c%%:*}: not named: $(cat "$W/stderr")"
    grep -q "${c#*:}" "$W/stderr" || fail "${c%%:*}: the file was not named: $(cat "$W/stderr")"
  done
  chmod 755 "$F/tmp/d" "$F/var/log/d" "$F/var/crash/d" "$F/home/bob/.cache/thumbnails/d"
fi

echo "== --only, --skip, formats, bad input =="
[ "$(run --only temp,journal --format tsv | tail -n +2 | cut -f1 | tr '\n' ' ')" = "temp journal " ] || fail "--only"
run --skip package-cache --format tsv | cut -f1 | grep -qx package-cache && fail "--skip"
run --format json | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["applied"] is False and len(d["categories"]) == 6' \
  || fail "json"
bad() { local want="$1" out; shift; out="$(bash "$SCRIPT" cleanup "$@" 2>&1)" && fail "accepted: $*"; grep -q -- "$want" <<<"$out" || fail "$*: $out"; }
bad "unknown category 'tmp'"   --root "$R" --only tmp
bad "is not a number of days"  --root "$R" --older-than week
bad "a size like 500M"         --root "$R" --journal-max lots
bad "unknown argument"         --root "$R" --bogus
bad "unknown category 'podman'" --root "$R" --include podman

if [ "$(id -u)" != 0 ]; then
  echo "== an old directory that cannot be removed fails the run =="
  E="$W/ro"; mkdir -p "$E/tmp/d/empty"; mk "$E/tmp/old" 10; chmod 555 "$E/tmp/d"; rc=0
  bash "$SCRIPT" cleanup --root "$E" --only temp --older-than 0 --apply >"$W/out" 2>&1 || rc=$?
  chmod 755 "$E/tmp/d"
  [ "$rc" = 1 ] || fail "a directory left behind exited $rc"
  grep -q "failed to remove.*empty" "$W/out" || fail "the directory was not named: $(cat "$W/out")"
fi

echo "== a PATH with the current directory in it does not stop the deleting =="
for bad in ".:$PATH" "$PATH:" ":$PATH" "bin:$PATH"; do
  mk "$W/path/tmp/old" 10
  bash "$SCRIPT" cleanup --root "$W/path" --only temp --older-than 0 --apply >/dev/null 2>&1 || true
  [ ! -e "$W/path/tmp/old" ] || fail "sanity: temp was not cleaned"
  mk "$W/path/tmp/old" 10
  PATH="$bad" bash "$SCRIPT" cleanup --root "$W/path" --only temp --older-than 0 --apply >/dev/null 2>&1 || fail "exit $? with PATH=$bad"
  [ ! -e "$W/path/tmp/old" ] || fail "nothing was deleted with PATH=$bad"
done

echo "PASS"
