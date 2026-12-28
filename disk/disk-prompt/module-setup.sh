#!/bin/bash
# dracut module: puts disk-prompt into the boot image. Made by disk-prompt.sh.

check() { return 0; }

depends() { echo systemd-cryptsetup; }

install() {
    inst_script "$moddir/disk-prompt" /usr/lib/disk-prompt
    inst_simple "$moddir/disk-prompt.conf" "/etc/systemd/system/systemd-cryptsetup@.service.d/disk-prompt.conf"
    inst_multiple systemd-ask-password
}
