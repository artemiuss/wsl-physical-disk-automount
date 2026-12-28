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
