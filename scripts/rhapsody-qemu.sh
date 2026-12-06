#!/bin/sh
# rhapsody-qemu.sh - run Rhapsody 5.6 / Mac OS X Server 1.2v3 under QEMU
# (qemu-system-ppc 8.2) with the configuration measured best in README.md.
#
#   rhapsody-qemu.sh DISK [options]
#
#   DISK              the Rhapsody disk image (raw, or qcow2 if named *.qcow2)
#   -s                single-user boot ("-v -s")
#   -g WxHxD          initial mode; default 1024x768x32 with qemu_vga.ndrv,
#                     800x600x8 without it
#   -m MB             guest RAM, default 256
#   -p PORTBASE       forward host 127.0.0.1:PORTBASE+23 -> guest telnet (23)
#                     and PORTBASE+21 -> guest ftp (21); default 10000, i.e.
#                     telnet on 10023, ftp on 10021 (enable them in the guest's
#                     /etc/inetd.conf first; see README)
#   -n                no network device
#   -d DISPLAY        QEMU -display value, default gtk (sdl, cocoa, vnc=:1, none)
#   -f NDRV           qemu_vga.ndrv to use: the file, or a directory holding it
#                     (also taken from the QEMU_VGA_NDRV environment variable)
#   -x ARGS           extra QEMU arguments (quoted; split at spaces)
#   -a AUDIO          sound: add QEMU's ES1370 (driven by QEMUES1370 in the
#                     guest) with the QEMU audio backend AUDIO, e.g. pa, alsa,
#                     sdl, coreaudio, dsound, oss or none; wav:FILE records
#                     to a WAV file.  Default: no sound device
#   --patched-kernel  for a kernel carrying the heathrow-levels and timebase-of
#                     patches (tools/rhap-qemu-kernel.py, KERNEL-PATCHES.md):
#                     no -icount, tulip NIC (stock DEC21x4 driver, needs the
#                     guest's DEC21143Q table) instead of virtio-net, and a
#                     USB keyboard; the virtio tablet stays
#   --mac99[=pmu|cuda] QEMU's New World machine (-M mac99) instead of
#                     g3beige.  Needs the kernel patches timebase-of,
#                     mpic-sources, mpic-mask-unknown and (pmu) pmu-gpio1-off,
#                     and the Floppy driver line commented out (README.md,
#                     "Three ways to run it").  pmu (default): PMU and QEMU's
#                     USB keyboard and mouse, like the real machines; "reboot"
#                     does not restart.  cuda: Cuda with ADB keyboard and
#                     mouse, plus an Open Firmware nvramrc that keeps
#                     /dev/nvram from faulting; "reboot" works with QEMUPower.
#                     No -icount; tulip NIC as with --patched-kernel
#   --print           print the QEMU command line instead of running it
#
#   Environment: QEMU (default qemu-system-ppc), QEMU_VGA_NDRV (as -f).
#
# What it sets up and why (details in README.md):
#   -M g3beige -cpu g3   the only machine where the stock 1.2v3 kernel boots
#                        to the desktop under QEMU 8.2
#   -icount shift=auto   guest clock runs at real time; without it the stock
#                        kernel overflows its CPU-speed test and hangs, and the
#                        "clock" kernel patch alone makes guest time ~2.6x fast
#   qemu_vga.ndrv        QEMU's VGA driver for Mac OS, handed to OpenBIOS:
#                        thousands / millions of colours and a resolution list
#                        in Monitors.  Not part of this repository; the script
#                        looks for it (see find_ndrv below) and, if it is not
#                        found, starts at 8 bits per pixel, which works without it
#   virtio-tablet-pci    absolute pointer: no mouse grab (needs QEMUTablet)
#   virtio-net-pci       network (needs QEMUVirtioNet); user-mode NAT
#   ES1370 (-a only)     sound output (needs QEMUES1370); polled, so it works
#                        on the stock kernel
#   romfile=             some QEMU packages (Ubuntu's 8.2) lack efi-virtio.rom
#                        (and the tulip ROM); the option ROM is not needed here
set -e
NDRV_NAME=qemu_vga.ndrv
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
QEMU=${QEMU:-qemu-system-ppc}
DISK=""; BOOTARGS="-v"; G=""; MEM=256; PB=10000; NET=1; DISP=gtk; EXTRA=""
NDRV=${QEMU_VGA_NDRV:-}; PRINT=0; PATCHED=0; AUDIO=; MAC99=
while [ $# -gt 0 ]; do
    case "$1" in
        -s) BOOTARGS="-v -s";;
        -g) G="$2"; shift;;
        -m) MEM="$2"; shift;;
        -p) PB="$2"; shift;;
        -n) NET=0;;
        -d) DISP="$2"; shift;;
        -f) NDRV="$2"; shift;;
        -x) EXTRA="$2"; shift;;
        -a) AUDIO="$2"; shift;;
        --patched-kernel) PATCHED=1;;
        --mac99|--mac99=pmu) MAC99=pmu; PATCHED=1;;
        --mac99=cuda) MAC99=cuda; PATCHED=1;;
        --print|--dry-run) PRINT=1;;
        -h|--help) sed -n '2,43p' "$0"; exit 0;;
        -*) echo "unknown option $1" >&2; exit 2;;
        *) DISK="$1";;
    esac
    shift
done
[ -n "$DISK" ] || { sed -n '2,43p' "$0" >&2; exit 2; }
case "$DISK" in *.qcow2) FMT=qcow2;; *) FMT=raw;; esac

# find_ndrv: print the directory that holds qemu_vga.ndrv, or nothing.
# Order: -f / QEMU_VGA_NDRV; firmware/ next to this script or one level up
# (a copy you put there yourself); QEMU's own data directories as reported
# by "qemu-system-ppc -L help"; common install locations.
find_ndrv() {
    if [ -n "$NDRV" ]; then
        if [ -d "$NDRV" ] && [ -f "$NDRV/$NDRV_NAME" ]; then
            (cd "$NDRV" && pwd); return 0
        elif [ -f "$NDRV" ] && [ "$(basename "$NDRV")" = "$NDRV_NAME" ]; then
            (cd "$(dirname "$NDRV")" && pwd); return 0
        fi
        return 1
    fi
    QDIRS=$("$QEMU" -L help 2>/dev/null || true)
    for d in "$SCRIPT_DIR/firmware" "$SCRIPT_DIR/../firmware" $QDIRS \
             /usr/share/qemu /usr/local/share/qemu \
             /opt/homebrew/share/qemu /opt/local/share/qemu; do
        if [ -f "$d/$NDRV_NAME" ]; then (cd "$d" && pwd); return 0; fi
    done
    return 0
}
if ! NDRV_DIR=$(find_ndrv); then
    echo "rhapsody-qemu.sh: $NDRV is not $NDRV_NAME or a directory holding it" >&2
    echo "  (QEMU looks the file up by that exact name, so keep the name)" >&2
    exit 2
fi

if [ -n "$NDRV_DIR" ]; then
    [ -n "$G" ] || G=1024x768x32
    echo "rhapsody-qemu.sh: using $NDRV_DIR/$NDRV_NAME" >&2
else
    [ -n "$G" ] || G=800x600x8
    cat >&2 <<EOF
rhapsody-qemu.sh: note: $NDRV_NAME was not found, so starting at $G.
  Without it the guest draws through the plain Open Firmware framebuffer:
  only 8-bit (256-colour) modes display correctly; thousands and millions
  of colours give a garbled desktop, and the resolution is fixed by -g.
  The file is part of QEMU (pc-bios/$NDRV_NAME in the QEMU source; many
  distributions install it with QEMU's firmware files, Ubuntu's 8.2 package
  does not).  Give its location with -f FILE or QEMU_VGA_NDRV=FILE, or put
  it in $SCRIPT_DIR/firmware/.  See README.md.
EOF
    case "$G" in *x8) ;; *) echo "rhapsody-qemu.sh: warning: -g $G without $NDRV_NAME will display garbled" >&2;; esac
fi

# Build the command line in "$@" so that arguments with spaces stay intact.
set -- "$QEMU"
[ -n "$NDRV_DIR" ] && set -- "$@" -L "$NDRV_DIR"
case "$MAC99" in
    # mac99: default CPU (PowerPC 7400); one CPU only (QEMU 8.2 refuses -smp 2)
    pmu) set -- "$@" -M mac99,via=pmu -m "$MEM" -g "$G";;
    cuda) set -- "$@" -M mac99,usb=off -m "$MEM" -g "$G";;
    *) set -- "$@" -M g3beige -cpu g3 -m "$MEM" -g "$G";;
esac
# Stock kernel: -icount shift=auto keeps guest time right.  Patched kernel
# (timebase-of): time is right without it, at full emulation speed.
[ "$PATCHED" = 1 ] || set -- "$@" -icount shift=auto
set -- "$@" -drive "file=$DISK,format=$FMT,if=ide,index=0"
# Patched kernel (heathrow-levels): PCI interrupts work, so the stock USB
# stack drives a USB keyboard.  port=2: a lone device on root-hub port 1 was
# never enumerated in testing, one on port 2 was.  The stock USB stack does
# not drive QEMU's usb-tablet, so the absolute pointer stays
# virtio-tablet-pci (QEMUTablet).
# (mac99,via=pmu creates its own USB keyboard and mouse; mac99,usb=off has ADB)
[ "$PATCHED" = 1 ] && [ -z "$MAC99" ] && set -- "$@" -usb -device usb-kbd,port=2
set -- "$@" -device virtio-tablet-pci -nic none
if [ "$NET" = 1 ]; then
    set -- "$@" -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:$((PB+23))-:23,hostfwd=tcp:127.0.0.1:$((PB+21))-:21"
    if [ "$PATCHED" = 1 ]; then
        set -- "$@" -device tulip,netdev=n0,romfile=
    else
        set -- "$@" -device virtio-net-pci,netdev=n0,disable-legacy=on,romfile=
    fi
fi
# Sound: QEMU's ES1370 (the QEMUES1370 driver polls it, so no PCI interrupt
# is needed).  QEMU's audio backends differ by host; wav:FILE records.
if [ -n "$AUDIO" ]; then
    case "$AUDIO" in
        wav:*) set -- "$@" -audiodev "wav,id=snd0,path=${AUDIO#wav:}";;
        *) set -- "$@" -audiodev "$AUDIO,id=snd0";;
    esac
    set -- "$@" -device ES1370,audiodev=snd0
fi
set -- "$@" -prom-env 'boot-device=hd:6,\\:tbxi' -prom-env "boot-args=$BOOTARGS"
# mac99 with Cuda: give /nvram a 12-byte "reg" before the OS starts, so the
# kernel leaves /dev/nvram unconfigured instead of faulting (KERNEL-PATCHES.md, "mac99")
if [ "$MAC99" = cuda ]; then
    set -- "$@" -prom-env 'use-nvramrc?=true' \
        -prom-env 'nvramrc=" /nvram@fff04000" find-device h# fff04000 encode-int h# 4000 encode-int encode+ 0 encode-int encode+ " reg" property device-end'
fi
case "$DISP" in vnc=*) set -- "$@" -vnc "${DISP#vnc=}";; *) set -- "$@" -display "$DISP";; esac
# shellcheck disable=SC2086
[ -n "$EXTRA" ] && set -- "$@" $EXTRA

if [ "$PRINT" = 1 ]; then
    out=""
    for a in "$@"; do
        case "$a" in
            *[!A-Za-z0-9_./:=,+-]*|"") a="'$(printf '%s' "$a" | sed "s/'/'\\\\''/g")'";;
        esac
        out="$out${out:+ }$a"
    done
    printf '%s\n' "$out"
    exit 0
fi
exec "$@"
