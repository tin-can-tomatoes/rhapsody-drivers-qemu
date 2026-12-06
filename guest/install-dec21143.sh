#!/bin/sh
# SPDX-License-Identifier: MIT
# install-dec21143.sh - let the stock built-in DEC21x4 Ethernet driver bind to
# QEMU's "tulip" NIC (DEC 21143, PCI 1011:0019) on Rhapsody 5.6 / Mac OS X
# Server 1.2v3.  Run as root in the guest.  Useful only on a kernel with the
# heathrow-levels patch: without it the first "ifconfig en0 up" hangs the
# guest in an interrupt storm.
#
# It makes /private/Drivers/ppc/DEC21143Q.config, a table-only bundle built
# from the system's own DEC21x4Ethernet table with "pci1011,19" added to its
# Matching list and no "Server Name" (the DEC21x4 class is built into the
# kernel, so nothing is loaded), and registers it in
# /etc/startup/0700_Devices.  Remove: delete that line and the bundle.
set -e
D=/private/Drivers/ppc
SRC=$D/DEC21x4Ethernet.config/Default.table
F=/etc/startup/0700_Devices
[ -f $SRC ] || { echo "no $SRC"; exit 1; }
rm -rf $D/DEC21143Q.config
mkdir $D/DEC21143Q.config
sed 's/"Server Name" = "DEC21x4Ethernet";//; s/"Matching" = "/"Matching" = "pci1011,19 /' $SRC > $D/DEC21143Q.config/Default.table
grep -q 'pci1011,19' $D/DEC21143Q.config/Default.table || { echo "Matching line not found in $SRC"; exit 1; }
chown -R root.wheel $D/DEC21143Q.config
chmod 444 $D/DEC21143Q.config/Default.table
chmod 555 $D/DEC21143Q.config
if grep -q 'D=DEC21143Q$' $F; then :; else
    sed 's/^\(    driverLoader D=SCSIServer\)$/\1\
    driverLoader D=DEC21143Q/' $F > /tmp/0700.$$ && cat /tmp/0700.$$ > $F && rm -f /tmp/0700.$$
fi
grep -n 'D=DEC21143Q' $F
echo "installed; restart, or run: driverLoader D=DEC21143Q"
