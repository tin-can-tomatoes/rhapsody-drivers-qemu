#!/bin/sh
# install-qemu-drivers.sh - install the QEMU guest drivers on Rhapsody 5.6 /
# Mac OS X Server 1.2v3 and make them load at every boot.
# Run as root (single-user mode is fine after "fsck -y; mount -uw /") in the
# directory that holds the *-bundle.tar files.  Re-running it is harmless.
#   sh install-qemu-drivers.sh            install every bundle found here
#   sh install-qemu-drivers.sh QEMUTablet only the ones named
D=/private/Drivers/ppc
F=/etc/startup/0700_Devices
LIST="$*"
[ -z "$LIST" ] && LIST="QEMUTablet QEMUIdle QEMUVirtioNet QEMUES1370 QEMUPower"
for d in $LIST; do
    if [ ! -f $d-bundle.tar ]; then echo "$d-bundle.tar not here; skipped"; continue; fi
    rm -rf $D/$d.config
    (cd $D && tar xpf -) < $d-bundle.tar
    chown -R root.wheel $D/$d.config
    chmod 555 $D/$d.config $D/$d.config/English.lproj
    chmod 444 $D/$d.config/Default.table $D/$d.config/${d}_reloc $D/$d.config/English.lproj/*
    if grep -q "D=$d\$" $F; then :; else
        # load after the stock drivers (after the SCSIServer line)
        sed "s/^\(    driverLoader D=SCSIServer\)\$/\1\\
    driverLoader D=$d/" $F > /tmp/0700.$$ && cat /tmp/0700.$$ > $F && rm -f /tmp/0700.$$
    fi
    echo "installed $d"
done
grep -n "driverLoader D=QEMU" $F
echo "Restart to load them (or run: driverLoader D=<name> now)."
