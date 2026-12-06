#!/bin/sh
# make-driver-disk.sh OUT.img [DIR] - build a small raw "driver disk" that
# carries the QEMU guest driver bundles and their installer, for a guest that
# has no network yet.  The disk is unlabeled: its first bytes are a plain tar.
#
# DIR holds the *-bundle.tar files from the release (default: the current
# directory).  install-qemu-drivers.sh is taken from DIR if it is there,
# otherwise from guest/ in this repository.
#
# Use:
#   scripts/make-driver-disk.sh qemu-drivers.img ~/Downloads/rhapsody-drivers-qemu
#   add to the QEMU command line (second disk on the first IDE bus):
#       -drive file=qemu-drivers.img,format=raw,if=ide,index=1
#   boot single-user (rhapsody-qemu.sh DISK -s -x "-drive ..."), then type
#   in the guest:
#       /sbin/fsck -y
#       /sbin/mount -uw /
#       mkdir /tmp/q; cd /tmp/q
#       dd if=/dev/rhd1h bs=512 count=1000 | tar xf -
#       sh install-qemu-drivers.sh
#       reboot
#   (Until QEMUPower is loaded, that restart stops in the firmware under
#   QEMU: once the disks are synced, quit QEMU and start it again.)
#   (If the disk is attached elsewhere, find it with "dmesg | grep hd".)
#   Workspace Manager will call the disk "unreadable" in a GUI session:
#   click Ignore, never Initialize.
set -e
OUT=${1:?usage: make-driver-disk.sh OUT.img [DIR-with-bundle-tars]}
DIR=${2:-.}
HERE=$(cd "$(dirname "$0")/.." && pwd)
set -- "$DIR"/*-bundle.tar
[ -f "$1" ] || { echo "make-driver-disk.sh: no *-bundle.tar in $DIR (get them from the release)" >&2; exit 1; }
INST="$DIR/install-qemu-drivers.sh"
[ -f "$INST" ] || INST="$HERE/guest/install-qemu-drivers.sh"
T=$(mktemp -d)
cp "$@" "$INST" "$T"/
( cd "$T" && tar --format=ustar -cf "$T.tar" . )
SECTORS=$(( ($(stat -c %s "$T.tar") + 511) / 512 ))
rm -f "$OUT"; truncate -s 16M "$OUT"
dd if="$T.tar" of="$OUT" conv=notrunc status=none
NAMES=$(cd "$T" && ls | tr '\n' ' ')
rm -rf "$T" "$T.tar"
echo "$OUT: tar of ${NAMES}($SECTORS sectors)"
if [ "$SECTORS" -gt 1000 ]; then
    echo "make-driver-disk.sh: more than 1000 sectors: use count=$SECTORS in the dd command" >&2
fi
