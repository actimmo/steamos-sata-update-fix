#!/bin/bash
# fix-steamos-update.sh
#
# Fix SteamOS updates failing on custom SATA hardware with "Failed to mount the
# /etc overlay" / "Stale file handle" / "Post-install handler error".
#
# Root cause: /usr/lib/udev/rules.d/99-steamos-automount.rules auto-mounts every
# /dev/sd* partition with a filesystem. On custom hardware with SATA storage,
# that includes the inactive A/B slot's /var, which then conflicts with
# rauc-override.sh -> steamos-chroot when RAUC tries to install the bootloader
# after a successful image copy, so the update is rolled back.
#
# This script is idempotent and safe to re-run. It will:
#   1. Detect whether the bug applies to this machine.
#   2. Stop any systemd .mount units that auto-mounted internal A/B partitions.
#   3. Clean up stale overlayfs upper/work dirs on the inactive slot's /var,
#      which otherwise break retries even after unmounting.
#   4. Install a persistent udev rule at
#      /etc/udev/rules.d/10-steamos-no-automount-internal.rules.
#   5. Reload udev so the rule is active immediately.
#
# After running this script, re-run `sudo steamos-update`.
#
# Usage:
#   sudo ./fix-steamos-update.sh            # apply the fix
#   sudo ./fix-steamos-update.sh --dry-run  # show what would change, do nothing
#   sudo ./fix-steamos-update.sh --diagnose # print diagnostics only
#   ./fix-steamos-update.sh --help
#
# References:
#   https://github.com/actimmo/steamos-sata-update-fix
#   https://github.com/valvesoftware/steamos/issues/2055

set -euo pipefail

RULE_PATH="/etc/udev/rules.d/10-steamos-no-automount-internal.rules"
RULE_CONTENT='# Prevent Valve'\''s 99-steamos-automount.rules from grabbing internal SteamOS A/B
# system partitions on custom SATA hardware.
# See https://github.com/valvesoftware/steamos/issues/2055
# See https://github.com/actimmo/steamos-sata-update-fix
ENV{ID_PART_ENTRY_NAME}=="rootfs-A|rootfs-B|var-A|var-B|efi-A|efi-B", ENV{SYSTEMD_READY}="0", ENV{UDISKS_IGNORE}="1"
'

DRY_RUN=0
DIAGNOSE_ONLY=0

usage() {
    sed -n '2,27p' "$0" | sed 's/^# \{0,1\}//'
    exit "${1:-0}"
}

log()  { printf '[fix] %s\n' "$*"; }
warn() { printf '[fix] WARN: %s\n' "$*" >&2; }
err()  { printf '[fix] ERROR: %s\n' "$*" >&2; }
run()  {
    if [[ $DRY_RUN -eq 1 ]]; then
        printf '[dry-run] would run: %s\n' "$*"
    else
        "$@"
    fi
}

require_root() {
    if [[ $EUID -ne 0 ]]; then
        err "This script must be run as root (use sudo)."
        exit 1
    fi
}

require_steamos() {
    if [[ ! -r /etc/os-release ]]; then
        err "/etc/os-release not found; this doesn't look like SteamOS."
        exit 1
    fi
    if ! grep -q '^ID=steamos' /etc/os-release; then
        err "This is not SteamOS (ID= in /etc/os-release is not 'steamos')."
        exit 1
    fi
}

# ---- diagnostics ---------------------------------------------------------

# Returns 0 if the machine is affected by the bug (internal partition on sd*),
# 1 otherwise.
is_affected() {
    # The bug triggers when a SteamOS A/B partition lives on /dev/sd* (SATA).
    # stock Deck = nvme0n1 or mmcblk* -> not affected.
    local dev
    for label in rootfs-A rootfs-B var-A var-B; do
        dev="$(readlink -f "/dev/disk/by-partlabel/${label}" 2>/dev/null || true)"
        if [[ -n "$dev" && "$dev" =~ ^/dev/sd[a-z]+ ]]; then
            return 0
        fi
    done
    return 1
}

# Print a list of systemd .mount units (or raw mount targets) that currently
# hold any of the A/B partitions mounted under /run/media/.
list_rogue_mounts() {
    local dev mountpoint
    for label in rootfs-A rootfs-B var-A var-B efi-A efi-B esp; do
        dev="$(readlink -f "/dev/disk/by-partlabel/${label}" 2>/dev/null || true)"
        [[ -z "$dev" ]] && continue
        # Find any mountpoint under /run/media/ for this device.
        while IFS= read -r mountpoint; do
            [[ -z "$mountpoint" ]] && continue
            printf '%s\t%s\n' "$dev" "$mountpoint"
        done < <(findmnt -rno TARGET -S "$dev" 2>/dev/null | grep '^/run/media/' || true)
    done
}

# Print slot-B /var paths that currently contain stale overlay leftovers.
# These are safe to delete: they belong to the inactive slot's /var, which
# steamos-chroot needs to be empty/clean before it can set up its overlay.
list_stale_overlays() {
    local dev mountpoint
    for label in var-A var-B; do
        dev="$(readlink -f "/dev/disk/by-partlabel/${label}" 2>/dev/null || true)"
        [[ -z "$dev" ]] && continue
        mountpoint="$(findmnt -rno TARGET -S "$dev" 2>/dev/null | head -1)"
        # If the slot isn't currently booted (no mount at /var), check via a
        # temporary mount whether stale overlay dirs exist.
        if [[ -z "$mountpoint" || "$mountpoint" != "/var" ]]; then
            local tmp; tmp="$(mktemp -d)"
            if mount -o ro "$dev" "$tmp" 2>/dev/null; then
                if [[ -d "$tmp/lib/overlays/etc/upper" || -d "$tmp/lib/overlays/etc/work" ]]; then
                    printf '%s\tupper=%s work=%s\n' "$dev" \
                        "$([[ -d "$tmp/lib/overlays/etc/upper" ]] && echo yes || echo no)" \
                        "$([[ -d "$tmp/lib/overlays/etc/work"  ]] && echo yes || echo no)"
                fi
                umount "$tmp" || true
            fi
            rmdir "$tmp" 2>/dev/null || true
        fi
    done
}

diagnose() {
    log "SteamOS version: $(grep '^VERSION_ID' /etc/os-release | cut -d= -f2)"
    log "Build ID:        $(grep '^BUILD_ID'   /etc/os-release | cut -d= -f2)"
    log "Booted rootfs:   $(findmnt -no SOURCE / 2>/dev/null || echo '?')"
    echo

    if is_affected; then
        log "AFFECTED: at least one A/B partition is on /dev/sd* (custom SATA hardware)."
    else
        log "NOT AFFECTED: no A/B partition is on /dev/sd*. This bug is specific to SATA installs."
        log "(Stock Steam Decks and NVMe/MMC-only machines are fine.)"
    fi
    echo

    log "Rogue mounts (internal A/B partition mounted under /run/media):"
    local rogue; rogue="$(list_rogue_mounts || true)"
    if [[ -z "$rogue" ]]; then
        log "  (none)"
    else
        printf '%s\n' "$rogue" | sed 's/^/  /'
    fi
    echo

    log "Stale overlay leftovers on inactive-slot /var:"
    local stale; stale="$(list_stale_overlays || true)"
    if [[ -z "$stale" ]]; then
        log "  (none)"
    else
        printf '%s\n' "$stale" | sed 's/^/  /'
    fi
    echo

    if [[ -f "$RULE_PATH" ]]; then
        log "Persistent udev rule is installed: $RULE_PATH"
    else
        log "Persistent udev rule is NOT installed."
    fi
}

# ---- fix actions ---------------------------------------------------------

unmount_rogue() {
    local rogue; rogue="$(list_rogue_mounts || true)"
    if [[ -z "$rogue" ]]; then
        log "No rogue mounts to clean up."
        return 0
    fi

    while IFS=$'\t' read -r dev mountpoint; do
        [[ -z "$mountpoint" ]] && continue
        log "Unmounting $dev from $mountpoint"

        # Prefer stopping the systemd mount unit if it exists — otherwise a
        # plain umount gets re-triggered by the unit.
        local unit
        unit="$(systemctl list-units --type=mount --all --no-legend 2>/dev/null \
                | awk -v mp="$mountpoint" 'index($0, mp) { print $1; exit }')"
        if [[ -n "$unit" ]]; then
            run systemctl stop "$unit" || warn "Failed to stop $unit"
        else
            run umount "$mountpoint" || warn "Failed to umount $mountpoint"
        fi
    done <<<"$rogue"
}

clean_stale_overlays() {
    local stale; stale="$(list_stale_overlays || true)"
    if [[ -z "$stale" ]]; then
        log "No stale overlay leftovers to clean."
        return 0
    fi

    local tmp; tmp="$(mktemp -d)"
    while IFS=$'\t' read -r dev info; do
        [[ -z "$dev" ]] && continue
        log "Cleaning stale overlay dirs on $dev ($info)"
        if [[ $DRY_RUN -eq 1 ]]; then
            printf '[dry-run] would: mount %s %s && rm -rf lib/overlays/etc/{upper,work} && umount\n' "$dev" "$tmp"
            continue
        fi
        if mount "$dev" "$tmp"; then
            rm -rf "$tmp/lib/overlays/etc/upper" "$tmp/lib/overlays/etc/work" || \
                warn "Failed to remove overlay dirs on $dev"
            umount "$tmp"
        else
            warn "Failed to mount $dev for cleanup"
        fi
    done <<<"$stale"
    rmdir "$tmp" 2>/dev/null || true
}

install_udev_rule() {
    if [[ -f "$RULE_PATH" ]] && diff -q <(printf '%s' "$RULE_CONTENT") "$RULE_PATH" >/dev/null 2>&1; then
        log "udev rule already installed and up to date: $RULE_PATH"
        return 0
    fi
    log "Installing udev rule at $RULE_PATH"
    if [[ $DRY_RUN -eq 1 ]]; then
        printf '[dry-run] would write:\n%s\n' "$RULE_CONTENT"
    else
        mkdir -p "$(dirname "$RULE_PATH")"
        printf '%s' "$RULE_CONTENT" > "$RULE_PATH"
        chmod 0644 "$RULE_PATH"
    fi
    log "Reloading udev"
    run udevadm control --reload
    run udevadm trigger --subsystem-match=block
}

# ---- main ----------------------------------------------------------------

while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help)      usage 0 ;;
        --dry-run)      DRY_RUN=1 ;;
        --diagnose)     DIAGNOSE_ONLY=1 ;;
        *)              err "Unknown option: $1"; usage 1 ;;
    esac
    shift
done

require_steamos

if [[ $DIAGNOSE_ONLY -eq 1 ]]; then
    diagnose
    exit 0
fi

require_root

diagnose
echo
if ! is_affected; then
    log "Nothing to do: this machine is not affected by the SATA automount bug."
    exit 0
fi

log "Applying fix..."
unmount_rogue
clean_stale_overlays
install_udev_rule

echo
log "Done. Next steps:"
log "  1. Run:   sudo steamos-update"
log "  2. When it finishes, reboot to boot into the new slot."
log ""
log "If you want to verify the fix worked, re-run:  $0 --diagnose"
