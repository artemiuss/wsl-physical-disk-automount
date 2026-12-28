#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
tool="$root/linux/data-disk-propagate"
sh -n "$tool"
temp=$(mktemp -d /tmp/wsl-mount-tests.XXXXXXXX)
trap 'rm -rf -- "$temp"' EXIT
uuid=00000000-0000-0000-0000-000000000000
table="$temp/fstab"
cp "$root/examples/fstab.example" "$table"
"$tool" --validate "$uuid" "$table"
reject() {
    if "$tool" --validate "$1" "$table"; then
        echo 'Invalid configuration accepted' >&2
        exit 1
    fi
}
reject 11111111-1111-1111-1111-111111111111
for line in '/dev/sdb1 /data ext4 defaults 0 2' \
            '/data/docker /var/lib/docker none bind 0 0' \
            '/data/nested/path /srv/test none bind 0 0' \
            '/data/tmp /var/../etc none bind 0 0' \
            '/data/tmp /data/tmp none bind 0 0'; do
    cp "$root/examples/fstab.example" "$table"
    echo "$line" >> "$table"
    reject "$uuid"
done
echo '# no configuration' > "$table"
reject "$uuid"
echo 'Mount configuration checks passed'

# Replay setup and removal against a temporary tree. No privileges or real mounts.
cd "$root"
mkdir -p "$temp"/{etc/systemd/system,usr/local/sbin,run/systemd/system,bin}
printf '#!/bin/sh\nexit 0\n' > "$temp/bin/systemctl"
chmod +x "$temp/bin/systemctl"
export PATH="$temp/bin:$PATH"
# shellcheck disable=SC2016
sed -e "s|/etc/|$temp/etc/|g;s|/usr/local/|$temp/usr/local/|g;s|/run/systemd/|$temp/run/systemd/|g" \
    -e 's/$(id -u)/0/g' -e "s|/data ]|$temp/data ]|g;s|ls -A /data|ls -A $temp/data|g;s|mkdir -p /data|mkdir -p $temp/data|g" \
    -e 's|--validate "$2"$|--validate "$2" "$table"|' linux/setup.sh > "$temp/setup"
echo '# preserved' > "$temp/etc/fstab"
sh "$temp/setup" install "$uuid"
test -x "$temp/usr/local/sbin/data-disk-propagate"
if sh "$temp/setup" install "$uuid"; then exit 1; fi
sh "$temp/setup" remove "$uuid"
grep -qx '# preserved' "$temp/etc/fstab"
test ! -e "$temp/usr/local/sbin/data-disk-propagate"
cp examples/fstab.example "$temp/etc/fstab"
sh "$temp/setup" install "$uuid"
sh "$temp/setup" remove "$uuid"
cmp examples/fstab.example "$temp/etc/fstab"
echo 'Installer lifecycle checks passed'

# Simulate a restarted VM with an attached disk and a fresh mount namespace.
# Use a throwaway mount table and fake mount binaries instead of touching devices.
mkdir -p "$temp/mounts"
cat > "$temp/bin/findmnt" <<'MOCK'
#!/bin/sh
key=$(printf '%s' "$3" | tr / _)
cat "$STATE/$key" 2>/dev/null
MOCK
cat > "$temp/bin/mount" <<'MOCK'
#!/bin/sh
echo "$1" >> "$STATE/operations"
case "$1" in
    /data) echo '/dev/mock ext4 /' > "$STATE/_data" ;;
    /var/lib/docker) echo '/dev/mock[/docker] ext4 /docker' > "$STATE/_var_lib_docker" ;;
    /srv/projects) echo '/dev/mock[/projects] ext4 /projects' > "$STATE/_srv_projects" ;;
    *) exit 1 ;;
esac
MOCK
chmod +x "$temp/bin/findmnt" "$temp/bin/mount"
export STATE="$temp/mounts"
cp examples/fstab.example "$table"
# shellcheck disable=SC2016
sed -e "s|^table=/etc/fstab|table=$table|" \
    -e 's/^    \[ -b "\$DEV" \].*/    :/;s|^    device=.*|    device=/dev/mock|' \
    -e '/^    *\[ -d "\$target"/d;/^    *\[ -d "\$src"/c\        : ' \
    "$tool" > "$temp/helper"
if sh "$temp/helper" --check; then exit 1; fi
sh "$temp/helper" --fix
sh "$temp/helper" --check
sh "$temp/helper" --fix
test "$(wc -l < "$STATE/operations")" -eq 3
rm "$STATE/_var_lib_docker"
sh "$temp/helper" --fix
test "$(wc -l < "$STATE/operations")" -eq 4
echo '/dev/unrelated ext4 /' > "$STATE/_data"
if sh "$temp/helper" --fix; then exit 1; fi
test "$(wc -l < "$STATE/operations")" -eq 4
echo 'Session recovery, repeated repair and conflicting device checks passed'
