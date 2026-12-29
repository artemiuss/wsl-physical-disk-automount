#!/usr/bin/env bash
# Offline checks. No privileges, devices or mounts are used.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
tool="$root/linux/data-disk-propagate"
sh -n "$tool"
sh -n "$root/linux/setup.sh"
temp=$(mktemp -d "${TMPDIR:-/tmp}/wsl-mount-tests.XXXXXXXX")
trap 'rm -rf -- "$temp"' EXIT
uuid=00000000-0000-0000-0000-000000000000
uuid2=11111111-1111-1111-1111-111111111111
uuid3=33333333-3333-3333-3333-333333333333
table="$temp/fstab"
fails() { if "$@" 2>/dev/null; then echo "Unexpectedly accepted: $*" >&2; exit 1; fi; }

# Run the parser with every awk available. Ubuntu installs mawk by default.
awks=$(for a in mawk gawk busybox-awk; do command -v "$a" || :; done)
[ -n "$awks" ] || awks=$(command -v awk)
for impl in $awks; do
    mkdir -p "$temp/awk"
    ln -sf "$impl" "$temp/awk/awk"
    export PATH="$temp/awk:$PATH"
    "$tool" --validate "$uuid" "$root/examples/fstab.example"
    "$tool" --validate "$uuid,$uuid2" "$root/examples/fstab.multi.example"
    "$tool" --validate "$uuid2,$uuid" "$root/examples/fstab.multi.example"
    "$tool" --validate "$uuid2:/mnt/fast,$uuid:/data" "$root/examples/fstab.multi.example"
    fails "$tool" --validate "$uuid:/mnt/fast,$uuid2:/data" "$root/examples/fstab.multi.example"
    fails "$tool" --validate "$uuid,$uuid,$uuid2" "$root/examples/fstab.multi.example"
    fails "$tool" --validate "$uuid" "$root/examples/fstab.multi.example"
    fails "$tool" --validate "$uuid2,$uuid,22222222-2222-2222-2222-222222222222" "$root/examples/fstab.multi.example"
    cp "$root/examples/fstab.example" "$table"
    fails "$tool" --validate 11111111-1111-1111-1111-111111111111 "$table"
    for line in '/dev/sdb1 /data ext4 defaults 0 2' \
                '/data/docker /var/lib/docker none bind 0 0' \
                '/data/nested/path /srv/test none bind 0 0' \
                '/data/tmp /var/../etc none bind 0 0' \
                '/data/tmp /data/tmp none bind 0 0' \
                '/data/tmp /srv/projects/ none bind 0 0' \
                '/data/tmp / none bind 0 0' \
                "UUID=$uuid2 /data/inner ext4 defaults,x-wsl-physical-disk 0 2" \
                "UUID=$uuid /mnt/copy ext4 defaults,x-wsl-physical-disk 0 2" \
                "UUID=$uuid2 /mnt/fat vfat defaults,x-wsl-physical-disk 0 2" \
                "UUID=AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE /mnt/upper ext4 defaults,x-wsl-physical-disk 0 2" \
                "/dev/sdc1 /mnt/raw ext4 defaults,x-wsl-physical-disk 0 2"; do
        cp "$root/examples/fstab.example" "$table"
        echo "$line" >> "$table"
        fails "$tool" --validate "$uuid,$uuid2" "$table"
        fails "$tool" --validate "$uuid" "$table"
    done
    # v0.2 accepted a bind target inside another one from the same disk. The
    # parent is listed first whatever the order in fstab.
    { echo '/data/tmp /srv/projects/nested none bind 0 0'; cat "$root/examples/fstab.example"; } > "$table"
    "$tool" --validate "$uuid" "$table"
    # Nesting across disks is refused: one disk's service could not restore it.
    cp "$root/examples/fstab.multi.example" "$table"
    echo '/mnt/fast/tmp /srv/projects/fast none bind 0 0' >> "$table"
    reason=$("$tool" --validate "$uuid,$uuid2" "$table" 2>&1) && exit 1
    [[ $reason == *'/srv/projects/fast are nested but come from different disks'* ]]
    echo '# no configuration' > "$table"
    fails "$tool" --validate "$uuid" "$table"
    # A marked disk elsewhere leaves an unrelated /data row alone.
    printf '%s\n' 'server:/export /data nfs defaults 0 0' \
        "UUID=$uuid2 /mnt/fast ext4 defaults,x-wsl-physical-disk 0 2" \
        '/mnt/fast/cache /srv/cache none bind 0 0' > "$table"
    "$tool" --validate "$uuid2" "$table"
    # Without a marked disk, /data must be the managed UUID row.
    printf '%s\n' 'server:/export /data nfs defaults 0 0' > "$table"
    fails "$tool" --validate "$uuid" "$table"
done
fails "$tool" --unknown
echo 'Mount configuration checks passed'


# Exercise the real check/repair loops against two ordinary files and a
# miniature mount table. No mount, nsenter or device access is needed.
(
    fake="$temp/simulation"
    mkdir -p "$fake"/{devices,bin,data/docker,data/projects,fast/cache,srv/docker,srv/projects,srv/cache}
    touch "$fake/devices/$uuid" "$fake/devices/$uuid2"
    export fake
    sed -e "s|^table=/etc/fstab|table=$fake/fstab|" \
        -e "s|/dev/disk/by-uuid/|$fake/devices/|g" \
        -e 's/ -b / -f /g' "$tool" > "$fake/helper"
    chmod +x "$fake/helper"
    sed -e "s|/data|$fake/data|g" -e "s|/mnt/fast|$fake/fast|g" \
        -e "s|/var/lib/docker|$fake/srv/docker|g" -e "s|/srv/projects|$fake/srv/projects|g" \
        -e "s|/srv/cache|$fake/srv/cache|g" "$root/examples/fstab.multi.example" > "$fake/fstab"
    cat > "$fake/expected" <<MOUNTS
$fake/data $fake/devices/$uuid ext4 /
$fake/srv/docker $fake/devices/${uuid}[/docker] ext4 /docker
$fake/srv/projects $fake/devices/${uuid}[/projects] ext4 /projects
$fake/fast $fake/devices/$uuid2 ext4 /
$fake/srv/cache $fake/devices/${uuid2}[/cache] ext4 /cache
MOUNTS
    cat > "$fake/bin/findmnt" <<'FIND'
#!/bin/sh
# Without $fake/ids, mount IDs are not simulated: every mount sits on its
# parent. $fake/ids lists "target ID PARENT", foreign mounts included.
if [ "$2" = -o ] && [ "$3" = ID,PARENT ]; then awk '{ print $2, $3 }' "$fake/ids"; exit; fi
case "${5-}" in
ID|PARENT)
    if [ -e "$fake/ids" ]; then
        awk -v t="$3" -v c="$5" '$1 == t { print (c == "ID" ? $2 : $3); found=1 } END { exit !found }' "$fake/ids"
    else
        awk -v t="$3" '$1 == t { found=1 } END { if (found) print 1; exit !found }' "$fake/mounted"
    fi
    exit ;;
esac
awk -v t="$3" '$1 == t { print $2, $3, $4; found=1 } END { exit !found }' "$fake/mounted"
FIND
    cat > "$fake/bin/mount" <<'MOUNT'
#!/bin/sh
echo "$1" >> "$fake/calls"
awk -v t="$1" '$1 == t { print }' "$fake/expected" >> "$fake/mounted"
MOUNT
    chmod +x "$fake"/bin/*
    export PATH="$fake/bin:$PATH"
    : > "$fake/mounted"
    fails "$fake/helper" --check
    test ! -e "$fake/calls"
    "$fake/helper" --fix
    cmp "$fake/expected" "$fake/mounted"
    "$fake/helper" --check
    "$fake/helper" --fix
    test "$(wc -l < "$fake/calls")" = 5
    # A missing bind must fail even when both filesystem roots are correct.
    sed -i '/srv\/cache /d' "$fake/mounted"
    "$fake/helper" --check "$uuid"
    fails "$fake/helper" --check "$uuid2"
    fails "$fake/helper" --check
    "$fake/helper" --fix "$uuid2"
    cmp "$fake/expected" "$fake/mounted"
    # Never mount over a conflicting bind, or bind from the wrong disk.
    sed -i "s|$uuid2\[/cache\]|${uuid}[/cache]|" "$fake/mounted"
    fails "$fake/helper" --check
    fails "$fake/helper" --fix
    printf '%s\n' "$fake/data $fake/devices/$uuid2 ext4 /" > "$fake/mounted"
    fails "$fake/helper" --fix "$uuid"
    test "$(wc -l < "$fake/calls")" = 6
    # A nested bind listed before its parent is mounted after it.
    mkdir -p "$fake/data/projects/inner" "$fake/data/inner" "$fake/srv/projects/inner"
    { echo "$fake/data/inner $fake/srv/projects/inner none bind 0 0"; cat "$fake/fstab"; } > "$fake/fstab.new"
    mv "$fake/fstab.new" "$fake/fstab"
    echo "$fake/srv/projects/inner $fake/devices/${uuid}[/inner] ext4 /inner" >> "$fake/expected"
    : > "$fake/mounted"; : > "$fake/calls"
    "$fake/helper" --fix "$uuid"
    test "$(grep -n -x "$fake/srv/projects" "$fake/calls" | cut -d: -f1)" -lt "$(grep -n -x "$fake/srv/projects/inner" "$fake/calls" | cut -d: -f1)"
    "$fake/helper" --check "$uuid"
    # A foreign mount between the parent bind and the child, such as
    # /srv/a/x below a child at /srv/a/x/b, still has the child on its parent.
    printf '%s\n' "/ 1 0" "$fake/data 10 1" "$fake/srv/projects 20 1" \
        "$fake/srv/projects/foreign 30 20" "$fake/srv/projects/inner 40 30" > "$fake/ids"
    "$fake/helper" --check "$uuid"
    # A child mounted first and then hidden by its parent hangs off another mount.
    sed -i "s|^$fake/srv/projects/inner 40 30\$|$fake/srv/projects/inner 40 1|" "$fake/ids"
    "$fake/helper" --check "$uuid" 2>"$fake/err" && exit 1
    grep -qx "$fake/srv/projects/inner: missing or incorrect mount" "$fake/err"
    # A loop in the table ends the walk.
    printf '%s\n' "$fake/srv/projects 20 1" "$fake/srv/projects/inner 40 50" "x 50 51" "y 51 50" > "$fake/ids"
    "$fake/helper" --check "$uuid" 2>/dev/null && exit 1
    rm "$fake/ids"
    # A child whose parent cannot be mounted is skipped, not mounted below it.
    sed -i "\\|^$fake/srv/projects |d; \\|^$fake/srv/projects/inner |d" "$fake/mounted"
    rmdir "$fake/data/projects/inner"; mv "$fake/data/projects" "$fake/data/projects.moved"
    : > "$fake/calls"
    "$fake/helper" --fix "$uuid" 2>"$fake/err" && exit 1
    grep -q 'skipped because .*/srv/projects is not mounted' "$fake/err"
    if grep -q inner "$fake/calls"; then exit 1; fi
    for args in --service "--service $fake/data extra" "--service ''" --unknown; do
        eval "set -- $args"
        rc=0; "$fake/helper" "$@" 2>"$fake/err" || rc=$?
        # An empty mount point must not fall back to a full repair.
        if [ "$rc" != 2 ] || ! grep -q '^usage: ' "$fake/err"; then echo "Expected usage and exit 2 for: $args" >&2; exit 1; fi
    done
)
echo 'Two disks, three bind mounts, repeated repair and conflict checks passed'

# A boot service judges only its own disk, so it passes its mount point.
grep -qx 'ExecStart=/usr/local/sbin/data-disk-propagate --service /data' "$root/linux/data-disk-propagate.service"
grep -qx 'ExecStart=/usr/local/sbin/data-disk-propagate --service %f' "$root/linux/data-disk-propagate@.service"

# systemd turns the example rows into the expected units, marker included.
generator=/usr/lib/systemd/system-generators/systemd-fstab-generator
if [ -x "$generator" ]; then
    mkdir -p "$temp/gen"
    SYSTEMD_FSTAB="$root/examples/fstab.multi.example" "$generator" "$temp/gen" "$temp/gen" "$temp/gen" 2>/dev/null
    # systemd ignores block-device entries when a container has a read-only sysfs.
    if [[ ! -f "$temp/gen/mnt-fast.mount" && ,$(findmnt -rn -T /sys -o VFS-OPTIONS), == *,ro,* ]]; then
        echo 'Read-only sysfs. Checking generated bind units only.'
    else
        grep -qx 'Where=/mnt/fast' "$temp/gen/mnt-fast.mount"
        grep -q '^Options=.*nofail.*x-wsl-physical-disk' "$temp/gen/mnt-fast.mount"
    fi
    grep -qx 'RequiresMountsFor=/mnt/fast' "$temp/gen/srv-cache.mount"
    grep -qx 'What=/mnt/fast/cache' "$temp/gen/srv-cache.mount"
    echo 'systemd fstab generator checks passed'
else
    echo 'systemd-fstab-generator not found, skipped'
fi

# Install and remove against a staged root. systemctl runs offline there.
cd "$root"
stage="$temp/root"
new_stage() {
    rm -rf "$stage"
    mkdir -p "$stage"/{etc/systemd/system,usr/local/sbin,run/systemd/system}
}
setup() { DESTDIR="$stage" sh linux/setup.sh "$@"; }
snapshot() { (cd "$stage" && find . -printf '%p %M %s %l\n' | sort); }

new_stage
echo '# preserved' > "$stage/etc/fstab"
cp "$stage/etc/fstab" "$temp/original"
snapshot > "$temp/before"
setup --dry-run install "$uuid2" > "$temp/plan"
grep -q 'append to /etc/fstab: UUID=11111111-1111-1111-1111-111111111111 /data ext4' "$temp/plan"
grep -q 'systemctl enable data-disk-propagate.service' "$temp/plan"
snapshot | cmp - "$temp/before"
setup install "$uuid2"
test -x "$stage/usr/local/sbin/data-disk-propagate"
test -L "$stage/etc/systemd/system/data.mount.wants/data-disk-propagate.service"
grep -qx "UUID=$uuid2 /data ext4 defaults,noatime,nofail,x-systemd.device-timeout=15s,x-wsl-physical-disk 0 2" "$stage/etc/fstab"
"$tool" --validate "$uuid2" "$stage/etc/fstab"
fails setup install "$uuid2"
fails setup remove 22222222-2222-2222-2222-222222222222
setup --dry-run remove "$uuid2" > "$temp/plan"
grep -q 'remove from /etc/fstab' "$temp/plan"
test -x "$stage/usr/local/sbin/data-disk-propagate"
setup remove "$uuid2"
cmp "$temp/original" "$stage/etc/fstab"
test ! -e "$stage/usr/local/sbin/data-disk-propagate"
test ! -e "$stage/etc/systemd/system/data.mount.wants/data-disk-propagate.service"
test ! -e "$stage/etc/wsl-physical-disk-automount"

# An existing matching /data row is kept, and two disks get two services.
new_stage
sed "s/$uuid/$uuid3/" examples/fstab.example > "$temp/existing"
cp "$temp/existing" "$stage/etc/fstab"
setup install "$uuid3" "$uuid2:/mnt/fast"
test -L "$stage/etc/systemd/system/data.mount.wants/data-disk-propagate.service"
test -L "$stage/etc/systemd/system/mnt-fast.mount.wants/data-disk-propagate@mnt-fast.service"
test "$(grep -c "^UUID=$uuid3 " "$stage/etc/fstab")" = 1
"$tool" --validate "$uuid3,$uuid2" "$stage/etc/fstab"
echo '/mnt/fast/cache /srv/cache none bind 0 0' >> "$stage/etc/fstab"
fails setup remove
sed -i '$d' "$stage/etc/fstab"
sed -i 's|x-wsl-physical-disk 0 2$|x-wsl-physical-disk,ro 0 2|' "$stage/etc/fstab"
fails setup remove
sed -i 's|x-wsl-physical-disk,ro 0 2$|x-wsl-physical-disk 0 2|' "$stage/etc/fstab"
# Install.ps1 passes the recorded UUIDs as one comma-separated argument.
cp "$stage/etc/fstab" "$temp/staged"
setup --dry-run remove "$uuid3,$uuid2" > "$temp/plan"
grep -q 'systemctl disable data-disk-propagate.service data-disk-propagate@mnt-fast.service' "$temp/plan"
cmp "$temp/staged" "$stage/etc/fstab"
setup remove "$uuid3,$uuid2"
cmp "$temp/existing" "$stage/etc/fstab"
test -z "$(find "$stage/etc/systemd/system" -name '*.wants' -prune -type d -exec find {} -type l \;)"

# Requests that must be refused before anything is written.
new_stage
echo '# preserved' > "$stage/etc/fstab"
mkdir -p "$stage/srv/busy" && touch "$stage/srv/busy/file"
ln -s "$stage/srv" "$stage/alias"
snapshot > "$temp/before"
for request in 'invalid' "$uuid" "$uuid2:/usr" "$uuid2:/mnt/c" "$uuid2:relative" "$uuid2:/srv/busy" "$uuid2:/alias/empty" \
               "$uuid2 $uuid2:/mnt/fast" "$uuid2 22222222-2222-2222-2222-222222222222" \
               "$uuid2 22222222-2222-2222-2222-222222222222:/data" "$uuid2:/srv/../etc"; do
    # shellcheck disable=SC2086 # Each request is a list of specs.
    fails setup install $request
    snapshot | cmp - "$temp/before"
done
printf '%s\n' "UUID=$uuid2 /mnt/fast ext4 defaults 0 2" > "$stage/etc/fstab"
fails setup install "$uuid3:/data" "$uuid2:/mnt/fast"
printf '%s\n' "UUID=22222222-2222-2222-2222-222222222222 /data ext4 defaults 0 2" > "$stage/etc/fstab"
fails setup install "$uuid2"

# Remove an installation made by v0.2.0, which used a different state layout.
new_stage
echo '# preserved' > "$stage/etc/fstab"
cp "$stage/etc/fstab" "$temp/original"
legacy="UUID=$uuid2 /data ext4 defaults,noatime,nofail,x-systemd.device-timeout=15s 0 2"
printf '\n%s\n' "$legacy" >> "$stage/etc/fstab"
mkdir -m 0700 "$stage/etc/wsl-physical-disk-automount"
cp "$temp/original" "$stage/etc/wsl-physical-disk-automount/original"
echo "$legacy" > "$stage/etc/wsl-physical-disk-automount/owned-entry"
echo "$uuid2" > "$stage/etc/wsl-physical-disk-automount/uuid"
install -m 0755 linux/data-disk-propagate "$stage/usr/local/sbin/"
install -m 0644 linux/data-disk-propagate.service "$stage/etc/systemd/system/"
setup remove "$uuid2"
cmp "$temp/original" "$stage/etc/fstab"
test ! -e "$stage/etc/wsl-physical-disk-automount"
echo 'Installer lifecycle checks passed'

# The benchmark accepts a directory with spaces. Tiny sizes keep it quick.
if command -v cc >/dev/null && command -v make >/dev/null; then
    mkdir "$temp/bench dir"
    (cd "$temp" && bash "$root/tools/benchmark.sh" "$temp/bench dir" --files 3 --build 1 --mb 1 --runs 1) > "$temp/bench.out"
    grep -Eq '^\| create small files +\| +[0-9]+ \|$' "$temp/bench.out"
    grep -Eq '^\| parallel C build .*\| +[0-9]+ \|$' "$temp/bench.out"
    echo 'Benchmark checks passed'
else
    echo 'No C compiler or make, benchmark check skipped'
fi
