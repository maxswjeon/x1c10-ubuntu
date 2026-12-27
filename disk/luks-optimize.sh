#!/usr/bin/env bash
# Change LUKS sectors from 512 to 4096 bytes, then turn on TRIM and
# the SSD speed settings.
#
#   bash luks-optimize.sh test   rehearse on a temporary 1 GB disk image only
#   bash luks-optimize.sh run    rehearse, then change the real disk
#   bash luks-optimize.sh settings   only TRIM and speed settings, no rewrite
#
# "run" rewrites the whole SSD while Ubuntu keeps running. Back up anything
# you can't lose first, and keep the charger connected.
# If it is interrupted, start "run" again: it continues where it stopped.
# Reboot as soon as "run" finishes. Until then LVM still assumes 512-byte
# sectors, so programs that bypass the file cache can get read/write errors.
set -euo pipefail

# The LUKS partition under the root file system, found through its layers.
layers=$(lsblk -nspro NAME,TYPE "$(findmnt -no SOURCE /)")
MAP=$(awk '$2 == "crypt" { sub(".*/", "", $1); print $1 }' <<<"$layers")
PART=$(awk '$2 == "crypt" { below = 1 } below && $2 == "part" { print $1 }' <<<"$layers")
MODE=${1:-}

# Ubuntu 26.04's default dd (uutils) fails with iflag=direct, even on normal files.
DD=/usr/bin/gnudd

die() { echo "STOP: $*" >&2; exit 1; }

[ "$(id -u)" -ne 0 ] || die "Run this without sudo. It asks for your password itself."
case "$MODE" in test|run|settings) ;; *) die "Use: bash $0 test | run | settings" ;; esac
[[ -n "$MAP" && -b "$PART" && "$MAP" != *$'\n'* ]] || die "The root file system is not on exactly one LUKS partition."
[ -x "$DD" ] || die "GNU dd is missing. Install it with: sudo apt install gnu-coreutils"
# Say where it stopped, so no failure is silent.
trap 'echo "STOP: line $LINENO failed: $BASH_COMMAND" >&2' ERR
sudo -v

# ---------------------------------------------------------------- rehearsal
RDIR="" RLOOP="" RNAME="luks-rehearsal-$$" RVG="rehearsal$$" RWRITER=""

rehearsal_cleanup() {
    [ -z "$RWRITER" ] || kill "$RWRITER" 2>/dev/null || true
    [ -n "$RDIR" ] || return 0
    sudo umount "$RDIR/mnt" 2>/dev/null || true
    sudo vgchange -qan "$RVG" >/dev/null 2>&1 || true
    sudo cryptsetup close "$RNAME" 2>/dev/null || true
    [ -z "$RLOOP" ] || sudo losetup -d "$RLOOP" 2>/dev/null || true
    sudo rm -f -- "$RDIR/disk.img" "$RDIR/key" "$RDIR/stop"
    sudo rmdir -- "$RDIR/mnt" "$RDIR" 2>/dev/null || true
    RDIR=""
}
trap rehearsal_cleanup EXIT

rehearse() {
    echo "== Rehearsal: same layout (LUKS, LVM, ext4) in a temporary 1 GB image =="
    RDIR=$(sudo mktemp -d /var/tmp/luks-rehearsal.XXXXXX)
    sudo chmod 711 "$RDIR"
    sudo mkdir "$RDIR/mnt"
    sudo truncate -s 1G "$RDIR/disk.img"
    sudo dd if=/dev/urandom of="$RDIR/key" bs=64 count=1 status=none
    RLOOP=$(sudo losetup --find --show "$RDIR/disk.img")

    sudo cryptsetup luksFormat --batch-mode --type luks2 --sector-size 512 \
        --pbkdf pbkdf2 --pbkdf-force-iterations 1000 --key-file "$RDIR/key" "$RLOOP"
    sudo cryptsetup open --key-file "$RDIR/key" "$RLOOP" "$RNAME"
    sudo pvcreate -q "/dev/mapper/$RNAME" >/dev/null
    sudo vgcreate -q "$RVG" "/dev/mapper/$RNAME" >/dev/null
    sudo lvcreate -q -y -l 100%FREE -n root "$RVG" >/dev/null
    sudo mkfs.ext4 -q -b 4096 "/dev/$RVG/root"
    sudo mount "/dev/$RVG/root" "$RDIR/mnt"
    sudo chown "$(id -u):$(id -g)" "$RDIR/mnt"

    head -c 300M /dev/urandom > "$RDIR/mnt/before.bin"
    sync
    local want got
    want=$(sha256sum < "$RDIR/mnt/before.bin") || die "Rehearsal: can't read the test file."

    # Keep writing during the change, as the real system would.
    ( i=0; while [ "$i" -lt 400 ] && [ ! -e "$RDIR/stop" ]; do
          head -c 256K /dev/urandom > "$RDIR/mnt/live-$i"
          sha256sum < "$RDIR/mnt/live-$i" > "$RDIR/mnt/live-$i.sum"
          sync -f "$RDIR/mnt"; i=$((i + 1)); done ) &
    RWRITER=$!

    sudo cryptsetup reencrypt --batch-mode --sector-size 4096 --resilience journal \
        --key-file "$RDIR/key" "$RLOOP"
    sudo touch "$RDIR/stop"
    wait "$RWRITER" || die "Rehearsal: writing files during the change failed. The real disk was not touched."
    RWRITER=""

    # Same settings step as on the real disk, while the file system is in use.
    sudo cryptsetup refresh --persistent --allow-discards --perf-no_read_workqueue \
        --perf-no_write_workqueue --key-file "$RDIR/key" "$RNAME" \
        || die "Rehearsal: the settings step failed. The real disk was not touched."

    # Before the "reboot": the mounted file system must still read correctly.
    got=$("$DD" if="$RDIR/mnt/before.bin" bs=1M iflag=direct status=none | sha256sum) \
        || die "Rehearsal: can't read a file before the reboot. The real disk was not touched."
    [ "$want" = "$got" ] || die "Rehearsal: a file reads wrong before the reboot. The real disk was not touched."

    # Close and reopen every layer, as a reboot does. LVM keeps the old
    # 512-byte size until then, and ext4 cannot be mounted again before that.
    sudo umount "$RDIR/mnt"
    sudo vgchange -qan "$RVG" >/dev/null
    sudo cryptsetup close "$RNAME"
    sudo cryptsetup open --key-file "$RDIR/key" "$RLOOP" "$RNAME"
    sudo vgchange -qay "$RVG" >/dev/null
    sudo udevadm settle
    echo "Sector size seen by ext4 after reopening: $(sudo blockdev --getss "/dev/$RVG/root")"
    sudo e2fsck -fn "/dev/$RVG/root" >/dev/null 2>&1 || die "Rehearsal: file system errors after reopening. The real disk was not touched."
    sudo mount "/dev/$RVG/root" "$RDIR/mnt" || die "Rehearsal: can't mount after reopening. The real disk was not touched."
    sudo vgchange -q --addtag rehearsed "$RVG" >/dev/null || die "Rehearsal: LVM can't save changes. The real disk was not touched."
    got=$(sha256sum < "$RDIR/mnt/before.bin") || die "Rehearsal: can't read a file after reopening. The real disk was not touched."
    [ "$want" = "$got" ] || die "Rehearsal: a file changed. The real disk was not touched."
    local checked=0 f
    for f in "$RDIR"/mnt/live-*.sum; do
        [ -e "$f" ] || continue
        [ "$(cat "$f")" = "$(sha256sum < "${f%.sum}")" ] || die "Rehearsal: ${f##*/} differs. The real disk was not touched."
        checked=$((checked + 1))
    done
    [ "$checked" -gt 0 ] || die "Rehearsal: no files were written during the change, so it proved nothing. The real disk was not touched."
    [ "$(sector_of "$RLOOP")" = 4096 ] || die "Rehearsal: sector size did not change. The real disk was not touched."
    rehearsal_cleanup
    echo "Rehearsal passed: 1 large file and $checked files written during the change all match."
}

# Read the whole dump first: "| grep -q" can misreport a match under pipefail.
sector_of() { local d; d=$(sudo cryptsetup luksDump "$1"); awk '$1 == "sector:" {print $2; exit}' <<<"$d"; }
in_progress() { local d; d=$(sudo cryptsetup luksDump "$PART") || die "Can't read the LUKS header."; grep -qi 'reencrypt' <<<"$d"; }
read_speed() {
    sudo "$DD" if="/dev/mapper/$MAP" of=/dev/null bs=1M count=8192 iflag=direct 2>&1 | awk -F, 'END {print $NF}'
}

# ------------------------------------------------------------- safety checks
echo "== Checking this disk =="
sudo cryptsetup isLuks --type luks2 "$PART" || die "$PART is not a LUKS2 disk."
[ -e "/dev/mapper/$MAP" ] || die "$MAP is not open."
root=$(findmnt -no SOURCE /)
bs=$(sudo tune2fs -l "$root" | awk -F: '/^Block size/ {gsub(/ /, "", $2); print $2}')
[ "$bs" = 4096 ] || die "The file system block size is $bs, not 4096. Changing sectors would break it."
[ $(( $(sudo blockdev --getsize64 "$PART") % 4096 )) -eq 0 ] || die "The partition size is not a multiple of 4096."
echo "OK: $PART ($MAP), ext4 block size 4096, partition size fits."

if [ "$MODE" = test ]; then rehearse; echo "Test only. The real disk was not touched."; exit 0; fi

online=$(cat /sys/class/power_supply/AC*/online 2>/dev/null | head -1)
[ "$online" = 1 ] || die "Connect the charger first."
battery=$(cat /sys/class/power_supply/BAT*/capacity | head -1)
[ "$battery" -ge 50 ] || die "Battery is at $battery%. Charge to at least 50% first."

# ---------------------------------------------------------------- real change
run_real() {
    sudo systemd-inhibit --what=sleep:idle:shutdown:handle-lid-switch \
        --who="LUKS setup" --why="Re-encrypting the disk" \
        cryptsetup reencrypt "$@" "$PART"
}

if [ "$MODE" = settings ]; then
    if in_progress; then die "A sector change was interrupted. Finish it with: bash $0 run"; fi
    echo "Keeping $(sector_of "$PART")-byte sectors."
elif in_progress; then
    echo "== Continuing the interrupted change =="
    run_real --resume-only
elif [ "$(sector_of "$PART")" = 4096 ]; then
    echo "Sectors are already 4096 bytes. Skipping to the settings."
else
    rehearse
    before=$(read_speed) || die "Can't measure the read speed. The real disk was not touched."
    echo
    echo "Next: rewrite all of $PART ($(lsblk -dno SIZE "$PART" | tr -d ' ')) with 4096-byte sectors."
    echo "Keep the charger connected and don't power off. Light use is fine meanwhile."
    echo "Reboot as soon as it finishes."
    read -rp "Type YES to start: " answer
    [ "$answer" = YES ] || die "Cancelled. The real disk was not touched."
    echo "Enter your DISK passphrase when asked."
    run_real --sector-size 4096 --resilience journal
    echo "Sequential read before:$before   after:$(read_speed)"
fi
[ "$MODE" = settings ] || [ "$(sector_of "$PART")" = 4096 ] || die "Sector size is still $(sector_of "$PART")."

echo "== TRIM and SSD speed settings (saved in the LUKS header) =="
echo "Enter your DISK passphrase again."
sudo cryptsetup refresh --persistent --allow-discards \
    --perf-no_read_workqueue --perf-no_write_workqueue "$MAP"
sudo cryptsetup luksDump "$PART" | grep -E '^Flags|sector:'

echo "== Header backup =="
backup="$HOME/luks-header-$(date +%Y%m%d-%H%M%S).img"
sudo cryptsetup luksHeaderBackup "$PART" --header-backup-file "$backup"
sudo chown "$(id -u):$(id -g)" "$backup"
chmod 600 "$backup"
echo "Saved: $backup"
echo "Copy it somewhere other than this laptop. Older header backups no longer work."
echo
echo "Done. Close your programs and reboot NOW. Then run:  sudo fstrim -v /"
