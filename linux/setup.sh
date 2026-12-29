#!/bin/sh
# Install or remove the Linux side of the guided setup.
#
#   sh linux/setup.sh [--dry-run] install UUID[:MOUNT_POINT]...
#   sh linux/setup.sh [--dry-run] remove [UUID...]
#
# Run from the extracted project root. Only the installer owns these files.
# The first disk defaults to /data. --dry-run validates the request and prints
# the planned changes without writing anything. DESTDIR stages every path
# under another root for tests, and then systemctl works offline.
set -eu
fail() { echo "$*" >&2; exit 1; }
dry=no
if [ "${1-}" = --dry-run ]; then dry=yes; shift; fi
[ "$#" -ge 1 ] || fail 'Use install or remove'
action=$1
shift
root=${DESTDIR-}
helper=$root/usr/local/sbin/data-disk-propagate
units=$root/etc/systemd/system
unit=$units/data-disk-propagate.service
template=$units/data-disk-propagate@.service
marker=$root/etc/wsl-physical-disk-automount
table=$root/etc/fstab
mark=x-wsl-physical-disk
options="defaults,noatime,nofail,x-systemd.device-timeout=15s,$mark"

[ -n "$root" ] || [ "$(id -u)" = 0 ] || fail 'Run as root'
[ -d "$root/run/systemd/system" ] || fail 'Enable systemd in this distro first'
for cmd in awk nsenter findmnt flock pgrep realpath systemd-escape systemctl timeout; do
    command -v "$cmd" >/dev/null || fail "Missing $cmd"
done

say() { echo "$*"; }
ctl() {
    if [ "$dry" = yes ]; then say "  systemctl $*"; return 0; fi
    if [ -z "$root" ]; then systemctl "$@"; return; fi
    [ "$1" = daemon-reload ] || systemctl --root="$root" "$@"
}
service_for() {
    if [ "$1" = /data ]; then echo data-disk-propagate.service
    else echo "data-disk-propagate@$(systemd-escape --path "$1").service"; fi
}
valid_uuid() {
    printf '%s\n' "$1" | grep -Eq '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$' &&
        [ "$1" != 00000000-0000-0000-0000-000000000000 ]
}
# Rows are parsed, never evaluated. Print every non-comment row for a path.
rows_for() { awk -v p="$1" '$1 !~ /^#/ && $2 == p' "$table"; }

install_disks() {
    [ "$#" -ge 1 ] || fail 'Expected at least one partition UUID'
    for path in "$helper" "$unit" "$template" "$marker"; do
        if [ -e "$path" ] || [ -L "$path" ]; then fail "Already present: $path. Setup does not take over a manual installation"; fi
    done
    if [ ! -f "$table" ] || [ -L "$table" ]; then fail 'Expected a regular /etc/fstab'; fi
    disks='' uuids='' first=yes
    for spec in "$@"; do
        case "$spec" in
            *:*) uuid=${spec%%:*} point=${spec#*:} ;;
            *) [ "$first" = yes ] || fail "Give a mount point for $spec"
               uuid=$spec point=/data ;;
        esac
        first=no
        valid_uuid "$uuid" || fail "Invalid partition UUID: $uuid"
        if ! printf '%s\n' "$point" | grep -Eq '^(/[A-Za-z0-9_.-]+)+$' ||
            printf '%s\n' "$point" | grep -Eq '/\.\.?(/|$)'; then
            fail "Use a simple absolute mount point: $point"
        fi
        case "$point" in
            /bin|/boot|/dev|/etc|/home|/lib|/lib32|/lib64|/media|/mnt|/opt|/proc|/root|/run|/sbin|/srv|/sys|/tmp|/usr|/var|/init|\
            /mnt/wsl|/mnt/wsl/*|/mnt/wslg|/mnt/wslg/*|/mnt/?|/mnt/?/*)
                fail "Refusing a system mount point: $point" ;;
        esac
        [ "$(realpath -m -- "$root$point")" = "$root$point" ] ||
            fail "Refusing symlinks in $point"
        case " $uuids " in *" $uuid "*) fail "Partition UUID listed twice: $uuid" ;; esac
        printf '%s\n' "$disks" | awk -v p="$point" '$2 == p { f = 1 } END { exit !f }' &&
            fail "Mount point listed twice: $point"
        existing=$(rows_for "$point")
        if [ -n "$existing" ]; then
            own=no
            [ "$(printf '%s\n' "$existing" | awk '{ print $1 }')" = "UUID=$uuid" ] ||
                fail "Review the existing $point row in /etc/fstab first"
            if [ "$point" != /data ]; then
                printf '%s\n' "$existing" | awk -v m="$mark" '{ n = split($4, a, ","); for (i = 1; i <= n; i++) if (a[i] == m) f = 1 } END { exit !f }' ||
                    fail "Add $mark to the options of the existing $point row first"
            fi
        else
            [ ! -L "$root$point" ] || fail "Refusing a symlink at $point"
            if [ -d "$root$point" ] && [ -n "$(ls -A "$root$point")" ]; then fail "Review existing $point first"; fi
            if [ -e "$root$point" ] && [ ! -d "$root$point" ]; then fail "Refusing a non-directory at $point"; fi
            own=yes
        fi
        disks="$disks$uuid $point $own
"
        uuids="$uuids $uuid"
    done
    # shellcheck disable=SC2086 # Squeeze the space-separated UUID list.
    csv=$(echo $uuids | tr ' ' ',')

    # Validate the resulting table before touching anything.
    candidate=$(mktemp "${TMPDIR:-/tmp}/wsl-automount-fstab.XXXXXXXX")
    trap 'rm -f "$candidate"' EXIT
    cat "$table" > "$candidate"
    entries=$(printf '%s' "$disks" | awk -v o="$options" '$3 == "yes" { print "UUID=" $1, $2, "ext4", o, 0, 2 }')
    [ -z "$entries" ] || printf '\n%s\n' "$entries" >> "$candidate"
    sh linux/data-disk-propagate --validate "$csv" "$candidate"
    rm -f "$candidate"
    trap - EXIT

    services=''
    while read -r uuid point own; do
        [ -n "$uuid" ] || continue
        services="$services $(service_for "$point")"
    done <<DISKS
$disks
DISKS

    if [ "$dry" = yes ]; then
        say "Dry run. Nothing was changed. Planned changes:"
        printf '%s' "$disks" | while read -r uuid point own; do
            if [ "$own" = yes ]; then
                [ -d "$root$point" ] || say "  create directory $point"
                say "  append to /etc/fstab: UUID=$uuid $point ext4 $options 0 2"
            else
                say "  keep the existing /etc/fstab row for $point"
            fi
        done
        say "  install /usr/local/sbin/data-disk-propagate (0755)"
        say "  install /etc/systemd/system/data-disk-propagate.service and data-disk-propagate@.service (0644)"
        say "  record installer state in /etc/wsl-physical-disk-automount"
        ctl daemon-reload
        # shellcheck disable=SC2086 # Unit names contain no spaces.
        ctl enable $services
        return 0
    fi

    mkdir -m 0700 "$marker"
    cp -p "$table" "$marker/original" || { rmdir "$marker"; exit 1; }
    rollback() {
        # shellcheck disable=SC2086
        ctl disable $services >/dev/null 2>&1 || true
        if [ -s "$marker/owned-entries" ]; then cat "$marker/original" > "$table"; fi
        rm -f "$helper" "$unit" "$template" "$marker/original" "$marker/owned-entries" "$marker/disks"
        rmdir "$marker"
        ctl daemon-reload
    }
    trap rollback EXIT
    printf '%s' "$disks" > "$marker/disks"
    if [ -n "$entries" ]; then
        printf '%s\n' "$entries" > "$marker/owned-entries"
        printf '%s' "$disks" | awk '$3 == "yes" { print $2 }' | while read -r point; do
            mkdir -p "$root$point"
        done
        printf '\n%s\n' "$entries" >> "$table"
    fi
    sh linux/data-disk-propagate --validate "$csv" "$table"
    install -m 0755 linux/data-disk-propagate "$helper"
    install -m 0644 linux/data-disk-propagate.service "$unit"
    install -m 0644 linux/data-disk-propagate@.service "$template"
    ctl daemon-reload
    # shellcheck disable=SC2086
    ctl enable $services
    trap - EXIT
}

remove_disks() {
    [ -d "$marker" ] || fail 'No installer-managed setup found'
    if [ ! -f "$table" ] || [ -L "$table" ]; then fail 'Expected a regular /etc/fstab'; fi
    if [ -f "$marker/disks" ]; then
        disks=$(cat "$marker/disks")
        owned=$(cat "$marker/owned-entries" 2>/dev/null || :)
    elif [ -f "$marker/uuid" ]; then
        # Layout written by v0.2.0: one disk at /data.
        own=no owned=''
        if [ -f "$marker/owned-entry" ]; then own=yes owned=$(cat "$marker/owned-entry"); fi
        disks="$(cat "$marker/uuid") /data $own"
    else
        fail 'Unmanaged installation'
    fi
    recorded=$(printf '%s\n' "$disks" | awk 'NF { print $1 }' | sort -u)
    if [ "$#" -gt 0 ]; then
        given=$(printf '%s\n' "$@" | tr ',' '\n' | sed '/^$/d' | sort -u)
        [ "$given" = "$recorded" ] || fail 'Unmanaged installation or UUID mismatch'
    fi
    services=''
    while read -r uuid point own; do
        [ -n "$uuid" ] || continue
        services="$services $(service_for "$point")"
        [ "$own" = yes ] || continue
        awk -v p="$point" '$1 !~ /^#/ && index($1, p "/") == 1 { exit 1 }' "$table" ||
            fail "Remove dependent bind entries for $point first"
    done <<DISKS
$disks
DISKS
    if [ -n "$owned" ]; then
        printf '%s\n' "$owned" | while IFS= read -r entry; do
            [ "$(grep -Fxc "$entry" "$table" || :)" = 1 ] || fail 'Review modified fstab entry first'
        done
    fi

    if [ "$dry" = yes ]; then
        say "Dry run. Nothing was changed. Planned changes:"
        # shellcheck disable=SC2086
        ctl disable $services
        if [ -n "$owned" ]; then
            printf '%s\n' "$owned" | while IFS= read -r entry; do say "  remove from /etc/fstab: $entry"; done
        fi
        say "  remove the helper, both unit files and /etc/wsl-physical-disk-automount"
        ctl daemon-reload
        say "  keep mount points, data and active mounts"
        return 0
    fi

    # Drop the owned rows and the blank line the installer put before them.
    remaining=$marker/remaining
    printf '%s\n' "$owned" | awk '
        NR == FNR { if ($0 != "") drop[$0] = 1; next }
        $0 in drop { held = 0; next }
        held { print ""; held = 0 }
        $0 == "" { held = 1; next }
        { print }
        END { if (held) print "" }' - "$table" > "$remaining"
    # shellcheck disable=SC2086
    ctl disable $services
    if [ -n "$owned" ]; then
        cp -p "$table" "$marker/current"
        if ! cat "$remaining" > "$table"; then
            cat "$marker/current" > "$table"
            # shellcheck disable=SC2086
            ctl enable $services
            fail 'Failed to remove fstab entries'
        fi
        rm -f "$marker/current"
    fi
    rm -f "$helper" "$unit" "$template" "$remaining" "$marker/original" "$marker/owned-entries" \
        "$marker/owned-entry" "$marker/disks" "$marker/uuid"
    rmdir "$marker"
    ctl daemon-reload
}

case "$action" in
    install) install_disks "$@" ;;
    remove) remove_disks "$@" ;;
    *) fail 'Use install or remove' ;;
esac
