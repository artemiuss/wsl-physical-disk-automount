#!/bin/bash
# Recovery tests on real ext4 filesystems in loop devices. Needs root:
#
#   sudo bash tests/integration.sh
#
# Everything runs in a private mount and PID namespace. A scratch fstab, /run,
# /usr/local/sbin and /dev/disk are mounted over the real ones there, so the
# host's mounts, fstab, systemd units and helper stay untouched. A stand-in
# systemctl plays systemd, which runs as PID 1 of the namespace, and copies of
# sleep named like WSL's session processes hold separate session namespaces.
# The loop devices are the only shared state and are detached at the end.
set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

if [ "${1-}" != --inner ]; then
    [ "$(id -u)" = 0 ] || { echo 'Run as root: sudo bash tests/integration.sh' >&2; exit 1; }
    for cmd in losetup mkfs.ext4 tune2fs dumpe2fs blkid unshare nsenter findmnt flock pgrep systemd-escape timeout; do
        command -v "$cmd" >/dev/null || { echo "Missing $cmd" >&2; exit 1; }
    done
    [ -e /dev/loop-control ] || { echo 'Loop devices are not available' >&2; exit 1; }
    [ -d /dev/disk ] || { echo 'Expected /dev/disk' >&2; exit 1; }
    work=$(mktemp -d "${TMPDIR:-/tmp}/wsl-automount-it.XXXXXXXX")
    chmod 755 "$work"
    # shellcheck disable=SC2317,SC2329 # Called by the EXIT trap.
    cleanup() {
        for image in "$work"/*.img; do
            [ -e "$image" ] || continue
            for device in $(losetup -nO NAME -j "$image"); do losetup -d "$device" || :; done
        done
        if findmnt -rn -o TARGET | grep -qF "$work"; then
            echo "Mounts under $work leaked into the host namespace" >&2
            exit 1
        fi
        rm -rf "$work"
    }
    trap cleanup EXIT
    a=$(cat /proc/sys/kernel/random/uuid) b=$(cat /proc/sys/kernel/random/uuid) c=$(cat /proc/sys/kernel/random/uuid)
    for uuid in "$a" "$b" "$c"; do
        if grep -qF "$uuid" /etc/fstab || [ -e "/dev/disk/by-uuid/$uuid" ]; then
            echo "Test UUID $uuid is already in use" >&2; exit 1
        fi
    done
    mkdir -p "$work"/src-a/{docker,projects} "$work"/src-b/cache "$work"/src-c/data
    echo A > "$work/src-a/projects/marker"
    echo B > "$work/src-b/cache/marker"
    mkfs.ext4 -q -F -U "$a" -d "$work/src-a" "$work/a.img" 16M
    mkfs.ext4 -q -F -U "$b" -d "$work/src-b" "$work/b.img" 16M
    mkfs.ext4 -q -F -U "$c" -d "$work/src-c" "$work/c.img" 16M
    unshare --mount --propagation private --pid --fork --mount-proc \
        /bin/bash "${BASH_SOURCE[0]}" --inner "$work" "$a" "$b" "$c" "$(readlink /proc/self/ns/mnt)"
    echo 'Recovery checks passed'
    exit 0
fi

# ----- inside the private namespaces; this shell is PID 1 -------------------
work=$2 a=$3 b=$4 c=$5
# Refuse to touch anything unless this really is a new namespace pair.
if [ "$$" != 1 ] || [ "$(readlink /proc/1/ns/mnt)" != "$(readlink /proc/self/ns/mnt)" ] ||
    [ "$(readlink /proc/self/ns/mnt)" = "$6" ]; then
    echo 'Not in a private namespace' >&2; exit 1
fi
state=$work/state
mkdir -p "$state" "$work/stub"
pass() { echo "ok - $*"; }
die() { echo "FAIL: $*" >&2; printf '%s\n' "${out-}" >&2; exit 1; }
# Run a command and keep its combined output and exit code.
run() { if out=$("$@" 2>&1); then rc=0; else rc=$?; fi; }
expect() { [ "$rc" = "$1" ] || die "$2: expected exit code $1, got $rc"; }
contains() { printf '%s\n' "$out" | grep -qF -- "$1" || die "expected output: $1"; }

mount -t tmpfs -o mode=755 it-run /run
mkdir -p /run/systemd/system
mount -t tmpfs -o mode=755 it-disk /dev/disk
mkdir /dev/disk/by-uuid
mount -t tmpfs -o mode=755 it-sbin /usr/local/sbin
install -m 0755 "$root/linux/data-disk-propagate" /usr/local/sbin/data-disk-propagate
helper=/usr/local/sbin/data-disk-propagate

A=$work/mnt/a B=$work/mnt/b docker=$work/var/lib/docker projects=$work/srv/projects cache=$work/srv/cache
mkdir -p "$A" "$B" "$docker" "$projects" "$cache"
cat > "$work/fstab" <<FSTAB
# Scratch table for the recovery tests.
UUID=$a $A ext4 defaults,noatime,nofail,x-wsl-physical-disk 0 2
UUID=$b $B ext4 defaults,noatime,nofail,x-wsl-physical-disk 0 2
$A/docker $docker none bind 0 0
$A/projects $projects none bind 0 0
$B/cache $cache none bind,x-systemd.requires-mounts-for=$B 0 0
FSTAB
mount --bind "$work/fstab" /etc/fstab
all_targets="$A $docker $projects $B $cache"

cat > "$work/stub/systemctl" <<'STUB'
#!/bin/sh
# systemctl stand-in. PID 1 of the test namespace plays systemd.
unit_path() { systemd-escape --unescape --path "${1%.mount}"; }
case "$1" in
start)
    shift
    for unit in "$@"; do
        [ ! -e "$IT_STATE/start-fails-$unit" ] || exit 1
        path=$(unit_path "$unit")
        nsenter -t 1 -m -- findmnt -rn -M "$path" >/dev/null && continue
        nsenter -t 1 -m -- mount "$path" || exit 1
        echo "$unit" >> "$IT_STATE/started"
    done ;;
show)
    unit=$5
    if [ -e "$IT_STATE/failed-$unit" ]; then echo failed
    elif nsenter -t 1 -m -- findmnt -rn -M "$(unit_path "$unit")" >/dev/null; then echo active
    else echo inactive; fi ;;
is-enabled) [ -e "$IT_STATE/enabled-$2" ] ;;
is-failed) [ -e "$IT_STATE/failed-$2" ] ;;
cat) exit 1 ;;
*) echo "unexpected: systemctl $*" >&2; exit 1 ;;
esac
STUB
chmod 755 "$work/stub/systemctl"
export PATH="$work/stub:$PATH" IT_STATE=$state
for point in "$A" "$B"; do
    touch "$state/enabled-data-disk-propagate@$(systemd-escape --path "$point").service"
done

# A session process with its own mount namespace, copied from PID 1's now.
# A script, because sleep may be a multi-call binary that needs its own name.
cat > "$work/holder" <<'HOLDER'
#!/bin/sh
sleep 100000 &
trap 'kill $! 2>/dev/null; exit 0' TERM
wait
HOLDER
# Further arguments run first in the new namespace and exec the holder. The
# copies live on the test's /run, which a user namespace can reach even when
# a parent of $work is private to its owner.
mkdir -m 0755 /run/it-holders
holder() {
    local name=$1 tries=0; shift
    install -m 0755 "$work/holder" "/run/it-holders/$name"
    unshare --mount --propagation private "$@" "/run/it-holders/$name" >/dev/null 2>&1 </dev/null &
    held=$!
    until [ "$(cat "/proc/$held/comm" 2>/dev/null)" = "$name" ] && [ -n "$(pgrep -P "$held")" ]; do
        tries=$((tries + 1)); [ "$tries" -lt 100 ] || die "holder $name did not start"; sleep 0.05
    done
}
in_ns() { local pid=$1; shift; nsenter --mount="/proc/$pid/ns/mnt" -- "$@"; }
attach() {
    local name=$1 uuid=$2 device
    device=$(losetup --find --show "$work/$name.img")
    ln -s "$device" "/dev/disk/by-uuid/$uuid"
}
detach() {
    local name=$1 uuid=$2 device
    rm -f "/dev/disk/by-uuid/$uuid"
    for device in $(losetup -nO NAME -j "$work/$name.img"); do losetup -d "$device"; done
}
# Expect every configured mount with the right disk behind it.
complete() {
    local pid
    for pid in "$@"; do
        for target in $all_targets; do
            in_ns "$pid" findmnt -rn -M "$target" >/dev/null || die "$target missing in namespace of PID $pid"
        done
        [ "$(in_ns "$pid" cat "$projects/marker")" = A ] || die "wrong disk behind $projects in PID $pid"
        [ "$(in_ns "$pid" cat "$cache/marker")" = B ] || die "wrong disk behind $cache in PID $pid"
    done
}
absent() {
    local pid=$1; shift
    for target in "$@"; do
        if in_ns "$pid" findmnt -rn -M "$target" >/dev/null; then die "$target unexpectedly mounted in PID $pid"; fi
    done
}
unmount_all() {
    local pid=$1 target
    for target in ${nested-} $cache $B $projects $docker $A; do
        if in_ns "$pid" findmnt -rn -M "$target" >/dev/null; then in_ns "$pid" umount "$target"; fi
    done
}

# 1. WSL started before Windows attached anything.
holder SessionLeader; s1=$held
holder 'Relay(7)'; r1=$held
run "$helper"
expect 1 'repair without disks'; contains 'Missing data partition'
run "$helper" --status
expect 1 'status without disks'; contains "Partition UUID=$a is not attached to the WSL VM"
pass 'nothing attached: repair and status fail with a clear reason'

# 2. Only the first disk arrives. Its boot service judges only that disk and
# succeeds. A full repair, as the Windows task runs it, reports the other.
attach a "$a"
run "$helper" --service "$A"
expect 0 'boot service with the other disk missing'; contains 'done: 2 namespace(s) fixed'
for pid in 1 "$s1" "$r1"; do
    for target in $A $docker $projects; do in_ns "$pid" findmnt -rn -M "$target" >/dev/null || die "$target missing in $pid"; done
    absent "$pid" "$B" "$cache"
done
[ "$(in_ns "$s1" cat "$projects/marker")" = A ] || die 'wrong disk behind projects'
run "$helper"
expect 1 'partial repair'; contains "partition UUID=$b is not attached"; contains 'done: 0 namespace(s) fixed'
run "$helper" --service "$B"
expect 1 'boot service of a missing disk'; contains "partition UUID=$b is not attached"
run "$helper" --service "$work/mnt"
expect 1 'boot service for an unmanaged path'; contains 'is not a managed mount point'
pass 'one of two disks attached: its boot service succeeds, a full repair reports the other'

# 3. The second disk arrives later. A session started in between is fixed too.
holder login; l1=$held
attach b "$b"
run "$helper"
expect 0 'late second disk'; contains 'done: 3 namespace(s) fixed'
complete 1 "$s1" "$r1" "$l1"
pass 'late second disk: every namespace has both disks and three bind mounts'

# 4. Nothing left to do, and the diagnosis agrees.
run "$helper"
expect 0 'idempotent repair'; contains 'done: 0 namespace(s) fixed'
run "$helper" --status
expect 0 'healthy status'
[ "$(printf '%s\n' "$out" | grep -c '^OK	namespace')" = 4 ] || die 'expected four healthy namespaces'
if printf '%s\n' "$out" | grep -q '^\(WARN\|FAIL\)'; then die 'unexpected warning'; fi
pass 'repeated repair changes nothing and --status is clean'

# 5. One session loses one bind mount. Only that namespace is repaired.
in_ns "$r1" umount "$cache"
run "$helper" --status
expect 1 'status with a missing bind'; contains "$cache: missing or incorrect mount"
run "$helper"
expect 0 'repair one bind'; contains 'done: 1 namespace(s) fixed'
complete 1 "$s1" "$r1" "$l1"
pass 'a lost bind mount in one session is detected and restored'

# 6. Something else is mounted on a target. It stays, and repair fails.
in_ns "$s1" umount "$projects"
in_ns "$s1" mount -t tmpfs it-conflict "$projects"
run "$helper"
expect 1 'conflicting mount'; contains 'could not repair'
[ "$(in_ns "$s1" findmnt -rn -M "$projects" -o FSTYPE)" = tmpfs ] || die 'conflicting mount was replaced'
in_ns "$s1" umount "$projects"
run "$helper"
expect 0 'repair after conflict'; contains 'done: 1 namespace(s) fixed'
complete 1 "$s1" "$r1" "$l1"
pass 'a foreign mount is left in place and reported'

# 7. Restart: sessions end, the disks go away, and come back as other devices.
kill "$s1" "$r1" "$l1"; wait "$s1" "$r1" "$l1" 2>/dev/null || :
unmount_all 1
detach a "$a"; detach b "$b"
holder SessionLeader; s2=$held
holder 'Relay(9)'; r2=$held
run "$helper"
expect 1 'after restart, before attach'; contains 'Missing data partition'
attach c "$c"
attach b "$b"; attach a "$a"
run "$helper"
expect 0 'after restart'; contains 'done: 2 namespace(s) fixed'
complete 1 "$s2" "$r2"
pass 'restart with new device names: both disks and binds restored everywhere'

# 8. The configured UUID is missing but another ext4 filesystem is attached.
for pid in 1 "$s2" "$r2"; do
    in_ns "$pid" umount "$cache"; in_ns "$pid" umount "$B"
done
detach b "$b"
run "$helper" --status
expect 1 'wrong UUID'; contains "Partition UUID=$b is not attached. Attached ext4 filesystems: $c on /dev/loop"
run "$helper"
expect 1 'repair with one disk missing'; contains 'done: 0 namespace(s) fixed'
pass 'a missing UUID names the other attached ext4 filesystem'

# 9. Read-only filesystem and a failed systemd unit are reported.
mount -o remount,ro "$A"
run "$helper" --status
expect 1 'read-only'; contains 'Mounted read-only'
mount -o remount,rw "$A"
unit=$(systemd-escape --path --suffix=mount "$A")
touch "$state/failed-$unit"
run "$helper" --status
expect 1 'failed unit'; contains "$A failed to mount in systemd"
rm "$state/failed-$unit"
pass 'read-only mounts and failed mount units are reported'

# 10. ext4 errors are reported. A disk that systemd cannot mount is left out
# of the sessions, and the other disk is still restored there.
tune2fs -E force_fsck "$work/b.img" >/dev/null
attach b "$b"
touch "$state/start-fails-$(systemd-escape --path --suffix=mount "$B")"
in_ns "$s2" umount "$projects"
run "$helper"
expect 1 'systemd start failure'; contains "$B: Could not start mount units"; contains 'done: 1 namespace(s) fixed'
in_ns "$s2" findmnt -rn -M "$projects" >/dev/null || die 'the healthy disk was not restored next to a failing one'
absent "$s2" "$B" "$cache"
rm "$state"/start-fails-*
run "$helper"
expect 0 'repair after start failure'
complete 1 "$s2" "$r2"
run "$helper" --status
expect 1 'filesystem errors'; contains 'reports errors'
pass 'ext4 errors are reported and a disk systemd cannot mount does not block the other'

# 11. The boot service and the Windows task may run at the same time.
in_ns "$s2" umount "$cache"
"$helper" > "$work/one.log" 2>&1 & first=$!
"$helper" > "$work/two.log" 2>&1 || die "$(cat "$work/two.log")"
wait "$first" || die "$(cat "$work/one.log")"
complete 1 "$s2" "$r2"
pass 'concurrent repairs are serialized'

# 12. A bind target inside another one from the same disk, as v0.2 accepted.
# The child row comes first in fstab and the parent is still mounted first.
nested=$projects/inner
mkdir "$nested" "$A/inner"
echo N > "$A/inner/marker"
{ echo "$A/inner $nested none bind 0 0"; cat "$work/fstab"; } > "$work/fstab.new"
cat "$work/fstab.new" > "$work/fstab"
all_targets="$all_targets $nested"
run "$helper"
expect 0 'nested bind target'; contains 'done: 2 namespace(s) fixed'
complete 1 "$s2" "$r2"
for pid in 1 "$s2" "$r2"; do [ "$(in_ns "$pid" cat "$nested/marker")" = N ] || die "nested bind hidden in PID $pid"; done
# Mounting the parent over a mounted child would hide the child.
in_ns "$r2" umount "$nested"; in_ns "$r2" umount "$projects"
in_ns "$r2" mkdir "$nested"
in_ns "$r2" mount "$nested"
run "$helper"
expect 1 'parent over a mounted child'; contains "would hide $nested"
absent "$r2" "$projects"
# findmnt still lists a child hidden beneath its parent.
in_ns "$r2" mount "$projects"
run "$helper" --status
expect 1 'hidden nested bind'; contains "$nested: missing or incorrect mount"
in_ns "$r2" umount "$projects"; in_ns "$r2" umount "$nested"
run "$helper"
expect 0 'repair after a hidden child'; contains 'done: 1 namespace(s) fixed'
complete 1 "$s2" "$r2"
[ "$(in_ns "$r2" cat "$nested/marker")" = N ] || die 'nested bind hidden after repair'
pass 'nested bind targets are mounted parents first, and a hidden child is detected'

# 12b. A foreign mount between a parent bind and its child, as with a bind at
# /srv/a, another mount at /srv/a/x and a child bind at /srv/a/x/b. The child
# still sits on its parent: nothing is reported and nothing is repaired.
deep=$projects/x/deep
mkdir -p "$A/projects/x/deep" "$A/deep"
echo D > "$A/deep/marker"
{ echo "$A/deep $deep none bind 0 0"; cat "$work/fstab"; } > "$work/fstab.new"
cat "$work/fstab.new" > "$work/fstab"
nested="$nested $deep"
all_targets="$all_targets $deep"
run "$helper"
expect 0 'deeper nested bind target'; contains 'done: 2 namespace(s) fixed'
complete 1 "$s2" "$r2"
in_ns "$r2" umount "$deep"
in_ns "$r2" mount -t tmpfs it-between "$projects/x"
in_ns "$r2" mkdir "$deep"
in_ns "$r2" mount --bind "$A/deep" "$deep"
run "$helper" --status
if printf '%s\n' "$out" | grep -qF "$deep: missing or incorrect mount"; then die 'a foreign mount between the binds was reported'; fi
run "$helper"
expect 0 'foreign mount between the binds'; contains 'done: 0 namespace(s) fixed'
[ "$(in_ns "$r2" cat "$deep/marker")" = D ] || die 'deeper nested bind hidden'
in_ns "$r2" umount "$deep"; in_ns "$r2" umount "$projects/x"
run "$helper"
expect 0 'repair after the foreign mount'; contains 'done: 1 namespace(s) fixed'
complete 1 "$s2" "$r2"
pass 'a foreign mount between a parent bind and its child is accepted'

# 13. A session's child in its own user namespace, such as a sandbox, is not
# a session. It lacks a mount but is neither repaired nor reported.
# shellcheck disable=SC2016 # Expanded by the inner shell.
holder login sh -c 'umount "$1" && exec unshare --user --map-root-user --mount "$2"' sh "$cache"; u1=$held
[ "$(readlink "/proc/$u1/ns/user")" != "$(readlink /proc/1/ns/user)" ] || die 'sandbox holder shares the user namespace'
run "$helper"
expect 0 'sandboxed session'; contains 'done: 0 namespace(s) fixed'
absent "$u1" "$cache"
# Disk B still carries the ext4 error flag from scenario 10.
run "$helper" --status
if printf '%s\n' "$out" | grep -q '^FAIL	namespace' || printf '%s\n' "$out" | grep -qF "session process $u1 "; then
    die 'sandboxed process was inspected'
fi
kill "$u1"; wait "$u1" 2>/dev/null || :
pass 'a session process in another user namespace is left alone'

kill "$s2" "$r2"; wait "$s2" "$r2" 2>/dev/null || :
unmount_all 1
detach a "$a"; detach b "$b"; detach c "$c"
