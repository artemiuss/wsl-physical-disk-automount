#!/bin/sh
# Run from the extracted project root. Only the installer owns these files.
set -eu
fail() { echo "$*" >&2; exit 1; }
helper=/usr/local/sbin/data-disk-propagate
unit=/etc/systemd/system/data-disk-propagate.service
marker=/etc/wsl-physical-disk-automount
table=/etc/fstab
[ "$#" = 2 ] || fail 'Expected an action and partition UUID'
case "$2" in *[!a-f0-9-]*) fail 'Invalid partition UUID' ;; esac
printf '%s\n' "$2" | grep -Eq '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$' || fail 'Invalid partition UUID'
entry="UUID=$2 /data ext4 defaults,noatime,nofail,x-systemd.device-timeout=15s 0 2"
[ "$(id -u)" = 0 ] || fail 'Run as root'
[ -d /run/systemd/system ] || fail 'Enable systemd in this distro first'
case "$1" in
install)
    for cmd in nsenter findmnt flock pgrep systemd-escape systemctl timeout; do
        command -v "$cmd" >/dev/null || fail "Missing $cmd"
    done
    for path in "$helper" "$unit" "$marker"; do
        if [ -e "$path" ] || [ -L "$path" ]; then fail "Already present: $path"; fi
    done
    [ -f "$table" ] && [ ! -L "$table" ] || fail 'Expected a regular /etc/fstab'
    own=no
    if awk '$1 !~ /^#/ && $2=="/data" { found=1 } END { exit !found }' "$table"; then
        sh linux/data-disk-propagate --validate "$2"
    else
        [ ! -L /data ] || fail 'Refusing a symlink at /data'
        if [ -d /data ] && [ -n "$(ls -A /data)" ]; then fail 'Review existing /data first'; fi
        own=yes
    fi
    mkdir -p /data
    mkdir -m 0700 "$marker"
    cp -p "$table" "$marker/original" || { rmdir "$marker"; exit 1; }
    rollback() {
        systemctl disable data-disk-propagate.service >/dev/null 2>&1 || true
        if [ "$own" = yes ]; then cat "$marker/original" > "$table"; fi
        rm -f "$helper" "$unit" "$marker/original" "$marker/owned-entry" "$marker/uuid"
        rmdir "$marker"
        systemctl daemon-reload
    }
    trap rollback EXIT
    if [ "$own" = yes ]; then
        printf '%s\n' "$entry" > "$marker/owned-entry"
        printf '\n%s\n' "$entry" >> "$table"
    fi
    sh linux/data-disk-propagate --validate "$2"
    printf '%s\n' "$2" > "$marker/uuid"
    install -m 0755 linux/data-disk-propagate "$helper"
    install -m 0644 linux/data-disk-propagate.service "$unit"
    systemctl daemon-reload
    systemctl enable data-disk-propagate.service
    trap - EXIT
    ;;
remove)
    [ "$(cat "$marker/uuid")" = "$2" ] || fail 'Unmanaged installation or UUID mismatch'
    if [ -f "$marker/owned-entry" ]; then
        [ "$(grep -Fxc "$entry" "$table")" = 1 ] || fail 'Review modified fstab entry first'
        awk '$1 ~ /^\/data\// { exit 1 }' "$table" || fail 'Remove dependent bind entries first'
        awk -v line="$entry" '$0!=line' "$table" > "$marker/remaining"
    fi
    systemctl disable data-disk-propagate.service
    if [ -f "$marker/owned-entry" ]; then
        cp -p "$table" "$marker/current"
        if ! cat "$marker/remaining" > "$table"; then
            cat "$marker/current" > "$table"
            systemctl enable data-disk-propagate.service
            fail 'Failed to remove fstab entry'
        fi
        rm -f "$marker/current"
    fi
    rm -f "$helper" "$unit" "$marker/remaining" "$marker/original" "$marker/owned-entry" "$marker/uuid"
    rmdir "$marker"
    systemctl daemon-reload
    ;;
*) fail 'Use install or remove and a filesystem UUID' ;;
esac
