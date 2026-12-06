#!/bin/sh
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 tomatoes
# prepare-mac99.sh - one-time guest step so that Rhapsody 5.6 / Mac OS X
# Server 1.2v3 can boot to multi-user on QEMU's New World machine
# (qemu-system-ppc -M mac99).  Run as root in the guest (for example while
# it runs on -M g3beige).  Harmless on g3beige: QEMU emulates no floppy
# controller on either machine.
#
# It comments out the "driverLoader D=Floppy" line of /etc/startup/0700_Devices.
# Why: the SWIM floppy driver decides "floppy present" from a byte that
# reads as 0 under QEMU, then registers the floppy interrupt by its fixed
# kernel id 0x88.  The kernel's New World (Sawtooth) interrupt table has no
# such id, and the kernel panics: "mpic_register_int: Interrupt 136 not
# found".  Undo: remove the leading "#" from that line again.
# From the host, without booting, "tools/rhap-add-drivers.py IMAGE
# --comment-out Floppy --write" makes the same change.
set -e
F=/etc/startup/0700_Devices
[ -f $F ] || { echo "no $F"; exit 1; }
if grep -q '^    driverLoader D=Floppy' $F; then
    sed 's/^    driverLoader D=Floppy/#   driverLoader D=Floppy/' $F > /tmp/0700.$$ && cat /tmp/0700.$$ > $F && rm -f /tmp/0700.$$
    echo "Floppy driver line commented out"
else
    echo "no active Floppy driver line (already done?)"
fi
grep -n 'D=Floppy' $F || true
