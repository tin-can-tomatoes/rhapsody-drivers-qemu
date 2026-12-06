# rhapsody-drivers-qemu

Five loadable drivers that make Rhapsody 5.6 (Mac OS X Server 1.2v3,
PowerPC) work better under QEMU, and measurements of how well the system
runs there with QEMU's emulated devices as they are.

This covers QEMU 8.2 (`qemu-system-ppc` from Ubuntu's package, 8.2.2) with
the machine type `-M g3beige -cpu g3`, running the stock 1.2v3 kernel
(kernel-190.1), and, with kernel patches, QEMU's New World machine
`-M mac99` (see "Three ways to run it"). It has two parts:

- **Phase 1:** what works with the emulated devices as they are, measured.
- **Phase 2:** five new loadable DriverKit drivers, built in the guest
  with Apple's tools and tested against the stock kernel:
  - **QEMUTablet**: absolute pointer through `virtio-tablet-pci`. The host
    and guest pointers stay in sync with no mouse grab.
  - **QEMUVirtioNet**: Ethernet through `virtio-net-pci`. DHCP/BOOTP,
    telnet and ftp work, at about 7–9 MB/s.
  - **QEMUIdle**: an idle guest no longer keeps a host core at 100 %
    (measured 100 % → 5–13 %).
  - **QEMUES1370**: sound output through `-device ES1370`: the system
    beep, SoundKit sound and volume, 44.1 kHz 16-bit
    stereo, polled, on the stock kernel too.
  - **QEMUPower**: `reboot` restarts the guest (before, the restarted
    virtual CPU died in the firmware and QEMU had to be killed).

Also here: `VIRTIO-NOTES.md`, an implementer's guide to virtio drivers on
this OS (virtio-blk next), and `KERNEL-PATCHES.md` with
`tools/rhap-qemu-kernel.py`: six optional kernel patches for QEMU images.
Three are for problems found on g3beige: they make PCI interrupts work
there, give correct guest time without `-icount`, and keep QEMU's (correct)
clock at boot instead of the disk's last-write time. Three more let the
kernel boot to the desktop on `-M mac99` (see "Three ways to run it"
below).

## Status

| Driver | Device | Status |
|---|---|---|
| QEMUTablet 1.0 | `virtio-tablet-pci` | Works under QEMU 8.2 with pointer input injected through QMP (`input-send-event`), checked with screenshots: tracking, clicks, double-clicks, log out and resolution changes. **Not yet used in an interactive QEMU window** (GTK, SDL, Cocoa or VNC). |
| QEMUVirtioNet 1.0 | `virtio-net-pci` (modern, `disable-legacy=on`) | Works under QEMU 8.2 with user-mode networking: BOOTP, ping, telnet, ftp at 7–9 MB/s. Tap/bridged networking and the transitional device ID untested. |
| QEMUIdle 1.0 | none (CPU nap in the idle loop) | Works under QEMU 8.2: idle host CPU 100 % → 2–18 % depending on the situation. One inconclusive keyboard auto-repeat observation, see below. |
| QEMUES1370 1.0 | `ES1370` (PCI, I/O BAR) | Works under QEMU 8.2 with the `wav` audio backend (recorded and analysed on the host): tones at the right frequency and level, correct channels, bit-exact data, 90 s with no gap on both kernels, system beep, `SNDSetVolume` in 2 dB steps. **Not yet heard through a real audio backend.** On the stock kernel it keeps QEMUIdle from napping while sound plays (a full host core); sounds over about 100 s can lose their end there. |
| QEMUPower 1.1 | none (the Cuda's or the PMU's restart command) | Works under QEMU 8.2: guest `reboot` came back on g3beige (1.0: 15 of 15; 1.1: 6 of 6 on the stock and the patched kernel), on mac99 with Cuda (4 of 4) and on mac99 with the PMU (6 of 6, and the login window's Restart button 5 of 5 on a clean image); 0 of 5 without it, and 0 of 1 on the PMU with the BAT clearing switched off. `halt` ends QEMU with or without it. |
| Kernel patches (`tools/rhap-qemu-kernel.py`) | g3beige: `heathrow-levels`, `timebase-of`, `rtc-trust`; mac99: `mpic-sources`, `mpic-mask-unknown`, `pmu-gpio1-off` | Optional, for QEMU images only. Verified under QEMU 8.2 on copies of two images: stock DEC driver on `tulip`, stock USB keyboard and mouse, correct time without `-icount`, a 20-minute network soak, and with `rtc-trust` the host's date at boot from a disk a year old; byte-identical after undo. With the three mac99 patches (and `timebase-of`) both mac99 variants reach the login window and the desktop. See `KERNEL-PATCHES.md`. |

For every emulated device, the driver behind it and the remaining gaps, see
`DRIVER-LANDSCAPE.md`.

Everything here was tested only under QEMU 8.2 on a Linux host, with input
injected through QMP. These are drivers for emulated devices; none of them
does anything on a real Mac (QEMUIdle stays inactive unless the device tree
shows QEMU's OpenBIOS; QEMUPower likewise). The four device drivers
**poll** their devices instead of using interrupts, because PCI interrupts
do not work for the stock kernel on QEMU's PowerPC Mac machines: on
g3beige they cause an interrupt storm that hangs the guest, and on mac99
the kernel has no interrupt id for half of the PCI interrupt lines
(`VIRTIO-NOTES.md` §5). The optional `heathrow-levels` kernel patch fixes
this on g3beige, `mpic-sources` on mac99 (`KERNEL-PATCHES.md`); the drivers
poll either way.

Every number below was measured in this work unless marked otherwise.
Timings are host wall-clock seconds. They are single runs on a shared
4-core host where other QEMU instances were running, so expect ±10 %.

## Getting the drivers

The drivers are built inside Rhapsody with Apple's Mac OS X Server 1.0
developer tools, which most users will not have, so the built drivers are
attached to this repository's releases rather than kept in the source tree.
The release holds one tar per driver (`QEMUTablet-bundle.tar`,
`QEMUVirtioNet-bundle.tar`, `QEMUIdle-bundle.tar`, `QEMUES1370-bundle.tar`,
`QEMUPower-bundle.tar`) and the guest installer
`install-qemu-drivers.sh`; it also carries copies of the host tools
`rhap-add-drivers.py` and `rhap-qemu-kernel.py` and of the guest scripts
`install-dec21143.sh` and `prepare-mac99.sh`, which are in this source tree
as well. See "Installing the drivers" below.

## Three ways to run it

1. **Stock kernel** (nothing changed in the guest's kernel): `-icount
   shift=auto` for correct time, and the polled drivers QEMUVirtioNet and
   QEMUTablet for network and pointer. This is the default of the launcher
   and is described in the rest of this file:

       scripts/rhapsody-qemu.sh DISK

2. **Patched kernel**: apply the QEMU kernel patches to the image from
   the host, install the DEC 21143 table in the guest once, and run without
   `-icount`, with QEMU's `tulip` NIC driven by the stock DEC21x4 driver and a
   USB keyboard. QEMUTablet (pointer) and QEMUIdle are still used; the stock
   USB stack does not drive QEMU's `usb-tablet`. Measured: correct time at
   full emulation speed, FTP at about 14 MB/s down and 11 MB/s up, ping under
   1 ms (KERNEL-PATCHES.md has the details and limits):

       tools/rhap-qemu-kernel.py rhapsody.img status
       tools/rhap-qemu-kernel.py rhapsody.img apply all            # dry run
       tools/rhap-qemu-kernel.py rhapsody.img apply all --write
       tools/rhap-add-drivers.py rhapsody.img --dec21143 --write   # DEC 21143 table
       scripts/rhapsody-qemu.sh rhapsody.img --patched-kernel

   The DEC 21143 table can instead be made in a running guest, once, as
   root: `sh install-dec21143.sh` (the same file and line).

   `tools/rhap-qemu-kernel.py rhapsody.img undo all --write` puts the
   kernel back; the image was byte-identical afterwards in the tests.
   `all` applies all six patches: the two this layout needs
   (`heathrow-levels`, `timebase-of`), `rtc-trust` (the host's date at
   boot; see "Date/time" below) and the three for mac99 (item 3), which
   the g3beige code paths never reach; an image with all six boots on
   g3beige as before. `rtc-trust` needs no QEMU option and is independent
   of the others, so it can also be applied alone to an image run on the
   stock-kernel layout:
   `tools/rhap-qemu-kernel.py rhapsody.img apply rtc-trust --write`.

3. **mac99** (QEMU's New World machine: UniNorth, KeyLargo, OpenPIC; the
   kernel's "Sawtooth" code, as on the Power Mac G4 MDD after its
   `PowerMac3,1` spoof): the same patched image, plus one change to the
   start-up script (the Floppy driver panics the kernel there):

       tools/rhap-qemu-kernel.py rhapsody.img apply all --write
       tools/rhap-add-drivers.py rhapsody.img --dec21143 --comment-out Floppy          # dry run
       tools/rhap-add-drivers.py rhapsody.img --dec21143 --comment-out Floppy --write
       scripts/rhapsody-qemu.sh rhapsody.img --mac99          # PMU, USB keyboard
       scripts/rhapsody-qemu.sh rhapsody.img --mac99=cuda     # Cuda, ADB keyboard

   `--comment-out Floppy` and `--dec21143` (the DEC 21143 table for the
   `tulip` NIC, as in item 2) can go into the same `rhap-add-drivers.py`
   run as the driver bundles. In a running guest, `sh prepare-mac99.sh`
   (from `guest/`) as root comments the Floppy line out instead (harmless
   on g3beige). Details, causes and limits: "Machines and CPUs" below and
   KERNEL-PATCHES.md, "mac99". Checked on fresh copies of the clean
   post-install image with exactly these host steps and the five driver
   bundles: both variants reached the Setup Assistant with BOOTP over
   `tulip` (1 run each).

## Recommended command line (stock kernel)

`scripts/rhapsody-qemu.sh DISK [-s] [-g WxHxD] [-m MB] [-p PORTBASE] [-n] [-d gtk|sdl|vnc=:1|none] [-f NDRV] [-x ARGS] [-a AUDIO] [--patched-kernel] [--mac99[=cuda]] [--print]`
runs (with `qemu_vga.ndrv` found in `DIR`):

    qemu-system-ppc -L DIR \
      -M g3beige -cpu g3 -m 256 -g 1024x768x32 -icount shift=auto \
      -drive file=DISK,format=raw,if=ide,index=0 \
      -device virtio-tablet-pci \
      -nic none -netdev user,id=n0,hostfwd=tcp:127.0.0.1:10023-:23,hostfwd=tcp:127.0.0.1:10021-:21 \
      -device virtio-net-pci,netdev=n0,disable-legacy=on,romfile= \
      -prom-env 'boot-device=hd:6,\\:tbxi' -prom-env 'boot-args=-v' \
      -display gtk

`--print` shows the command line without starting QEMU. `--patched-kernel`
switches to the patched-kernel layout (no `-icount`, `tulip` instead of
virtio-net, `-usb -device usb-kbd,port=2`; see KERNEL-PATCHES.md).
`--mac99` (PMU, USB) and `--mac99=cuda` (Cuda, ADB) run QEMU's New World
machine instead; they need the mac99 kernel patches and the Floppy line
commented out (see "Three ways to run it"). `-x` adds QEMU
arguments (for example a second disk), `-n` leaves out the network. The
QEMU binary can be changed with the `QEMU` environment variable.

`-a AUDIO` adds QEMU's ES1370 sound device for QEMUES1370, with the QEMU
audio backend AUDIO (`pa`, `alsa`, `sdl`, `coreaudio`, `dsound`, `oss`,
`none`; `wav:FILE` records to a WAV file). Without `-a` there is no sound
device.

Why each part is there:

| Option | Reason (evidence in Phase 1) |
|---|---|
| `-M g3beige -cpu g3` | The only machine type that boots the stock kernel to the desktop. mac99 needs kernel patches and one start-up line commented out (see "Machines and CPUs"). `-cpu 7400`, `750cx` and `7447` also boot (single user in 22 s). `-smp` cannot be used: g3beige supports one CPU. |
| `-icount shift=auto` | Keeps the guest clock at real time **and** avoids the CPU-speed overflow, with the **unpatched** kernel. No kernel patch is needed. (With the `timebase-of` kernel patch it can be left out; see KERNEL-PATCHES.md.) |
| `-L DIR` | Lets QEMU find `qemu_vga.ndrv` (part of QEMU, not included here; see below). OpenBIOS attaches it and Rhapsody's NDRV shim runs it. This gives correct 16/32-bit colour and a resolution list in Monitors. |
| `-g 1024x768x32` | The start-up mode. Any mode in the NDRV's list works. Without the NDRV only `x8` depths display correctly, so the script then starts at `800x600x8`. |
| `virtio-tablet-pci` | Absolute pointer, so no grab and no "escape" key is needed. Needs **QEMUTablet**. The ADB mouse stays as a fallback. |
| `virtio-net-pci,disable-legacy=on,romfile=` | Network. Needs **QEMUVirtioNet**. `romfile=` is required because Ubuntu's package lacks `efi-virtio.rom`. |
| `-nic none` | Removes the default NIC (ne2k_pci), which has no driver and no ROM in this package. |
| `-audiodev ...,id=snd0 -device ES1370,audiodev=snd0` (only with `-a`) | Sound. Needs **QEMUES1370**. The ES1370 needs only an I/O BAR and a polled position, so it works on the stock kernel. |

**Display backends**: the seamless pointer comes from the absolute device.
It should work with any backend that sends absolute coordinates: GTK, SDL,
Cocoa, VNC (`-vnc :1`), and also headless through QMP
`input-send-event`. Only the last was tested here. With GTK/SDL, QEMU
does not grab the pointer when the active pointing device is absolute
(`info mice` shows `* Mouse #3: QEMU Virtio Tablet (absolute)`).
The `romfile=` options are needed only when the `efi-*.rom` files are
missing. Nothing in this setup needs a patched QEMU.

### `qemu_vga.ndrv` (QEMU's VGA driver for Mac OS)

`qemu_vga.ndrv` is part of QEMU: it is `pc-bios/qemu_vga.ndrv` in the QEMU
source tree, and many distributions install it with their QEMU package,
next to QEMU's other firmware files. QEMU builds that include it need no
extra option. Ubuntu's QEMU 8.2 package used for testing did **not** ship
it. It is not included in this repository or its releases.

The copy used for every NDRV measurement here was taken from the QEMU
v8.2.0 source tree:

    qemu_vga.ndrv  18752 bytes
    SHA-256 d8697354bde8a7ac9e6fe3a5fbca03698de623e95433a59c248e8e09b882c6b8

`rhapsody-qemu.sh` looks for it, in this order: the `-f` option or the
`QEMU_VGA_NDRV` environment variable (the file itself, or a directory that
holds it; the name must stay `qemu_vga.ndrv`, because QEMU looks it up by
that name); a `firmware/` directory next to the script or one level up
(ignored by Git); the data directories `qemu-system-ppc -L help` reports;
`/usr/share/qemu`, `/usr/local/share/qemu`, `/opt/homebrew/share/qemu` and
`/opt/local/share/qemu`. If it finds none, it still starts, at
`800x600x8`, and prints a note: without the NDRV only 8-bit (256-colour)
modes display correctly, thousands and millions of colours give a garbled
desktop, and the resolution is whatever `-g` set.

### Guest-side settings (one time, as root)
- Copy the drivers in and register them (see "Installing the drivers").
- Network boot delay: with a NIC present, the test image (a disk image of
  an installed system, with its network settings from a different network)
  waited at "Trying BPWHOAMI" and in AppleTalk start-up. Setting the
  following in `/etc/hostconfig` reduced boot-to-login from 149 s to 98 s:
  `HOSTNAME=rhapsody` and `ROUTER=10.0.2.2` (this also adds the default
  route, which BOOTP alone does not). Also setting `APPLETALK=-NO-`
  brought it to 64.4 s, against 58 s with no NIC. Changing DNS and
  `TIMESYNC` alone made no difference (150 s). For DNS, QEMU's user-mode
  network answers at 10.0.2.3: `niutil -createprop .
  /locations/resolver nameserver 10.0.2.3`. The test image pointed at a
  name server on another network.
- Remote login: telnet and ftp are commented out in `/etc/inetd.conf` as
  shipped. Remove the `#` from the `telnet` and `ftp` lines. root cannot
  log in over telnet, and ftp refuses root (`/etc/ftpusers`), so use a
  normal user.

## Phase 1: what works without new code

### Speed and timekeeping

| Configuration (800x600x8, no NIC) | Single-user prompt | Login window | Guest `sleep 60` takes (host) | awk loop (1 M iter.), host seconds |
|---|---|---|---|---|
| stock kernel, no `-icount` | hangs at `hc0: device detected` (reported by earlier work, not re-run) | – | – | – |
| stock kernel, `-icount shift=4` (older launch scripts) | 19.9 s | 74.3 s | **101 s** (guest clock 0.59× real time) | ≈2.1 |
| `clock`-patched kernel, no `-icount` | 15.3–15.9 s | 33.8–37.4 s | **23 s** (guest clock **2.6× fast**) | ≈1.3 |
| **stock kernel, `-icount shift=auto`** | 22.1–22.2 s | 57.0 s | **61.5 s** (correct; ~1.5 s is the measuring channel) | 1.5–1.8 |
| recommended (`clock`-patched kernel, auto, NDRV 1024x768x32, tablet, idle, no NIC) | – | 58.0 s | guest 61 s in 64.4 s, drivers loaded | 1.54 |
| recommended + virtio-net (test image's network settings unchanged) | – | 149 s | | |
| … + DNS 10.0.2.3, `TIMESYNC=-NO-` | – | 150 s (no effect) | | |
| … + `HOSTNAME=rhapsody`, `ROUTER=10.0.2.2` | – | 97.9 s | | |
| … + `APPLETALK=-NO-` | – | 64.4 s | | |

The `clock` patch is the one applied by `rhap-mdd-patch` from
[rhapsody-patcher-mdd-linux](https://github.com/tin-can-tomatoes/rhapsody-patcher-mdd-linux);
it was written for real hardware and is not needed under QEMU (see below).
For running without `-icount`, the `timebase-of` patch in
`tools/rhap-qemu-kernel.py` replaces it: correct guest time at full speed
(KERNEL-PATCHES.md). The rows in this table are without that patch.
The guest timings are guest-reported and were converted with the
measured clock rate. The awk loop is `awk 'BEGIN{for(i=0;i<1000000;i++)s+=i*2}'`.

Findings:
- The `clock` patch does stop the hang without icount. But the kernel then
  computes the bus frequency (21.86 MHz) from a measurement that is wrong
  under TCG, and derives the timebase as bus/4 = 5.47 MHz. QEMU's g3beige
  timebase is 16.6 MHz, so the guest clock runs about 3× fast: `sleep 10`
  takes about 4 s, and timeouts and the clock are all affected. The chain
  `DetermineClockSpeeds` → `powermac_info.bus_clock_rate_hz` →
  `dec_clock_period` was read in the 1.2v3 disassembly.
- With `-icount shift=auto` the kernel measures `BUS Frequency: 65849696 Hz`
  (QEMU: 66 MHz) and `CPU Frequency: 888970896 Hz`. Time is right, and the
  CPU is about 70–90 % as fast as with no icount (awk loop 1.5–1.8 s against
  about 1.3 s). **This is the
  recommended mode, and the clock patch is not needed for QEMU.**
- `-icount shift=4` keeps time at 0.59× and is the slowest mode.
- With the NDRV, boot to the login window takes the same 58 s as without.
  A NIC adds startup-item waits (see guest-side settings).

### Machines and CPUs
- `-M g3beige`: works (all of the above).
- `-M mac99` (New World): boots to the login window and the Workspace
  desktop with the kernel patches `timebase-of`, `mpic-sources`,
  `mpic-mask-unknown` and `pmu-gpio1-off`, and the Floppy driver's start-up
  line commented out (it panics the kernel there): from the host with
  `tools/rhap-add-drivers.py IMAGE --comment-out Floppy --write`, or with
  `guest/prepare-mac99.sh` run once in the guest. Launcher: `--mac99` or
  `--mac99=cuda`. Causes and measurements are in KERNEL-PATCHES.md,
  "mac99".
  - `via=pmu` (the default; PMU, QEMU's USB keyboard and mouse): input by
    the USB keyboard and the virtio tablet; network by tulip (stock DEC
    driver, interrupts) or virtio-net; `halt` works; `reboot` works with
    QEMUPower 1.1 (6 of 6; without it the firmware dies on the stale BATs,
    as on g3beige).
  - `usb=off` (Cuda, ADB): also needs an Open Firmware `nvramrc` (the
    launcher passes it) because the kernel's `/dev/nvram` probe would
    fault; ADB keyboard; `reboot` works with QEMUPower.
  - Without the patches: with PMU, an interrupt storm right after
    `Registering: /pci@f2000000` (QEMU's PMU interrupt line, OpenPIC
    source 47); with Cuda, `{MPIC INT 14}` and `hc1: interrupt timeout`
    (no kernel id for the second ATA channel's source), then a fault in
    `nvram` during start-up.
  - The boot-device syntax is the same (`hd:6,\\:tbxi`). `-icount` does
    not give correct time on mac99 (its timebase is 100 MHz with a 100 MHz
    bus); `timebase-of` does.
  - Limits seen (one CPU only, as on g3beige): `sungem` stalls after a few
    connections (use tulip); one Cuda boot in ten stopped in OpenBIOS
    ("No valid state has been set by load or init-program") and needed a
    relaunch; `-s` in `boot-args` did not give single-user mode (1 run);
    Rhapsody cannot read or set Open Firmware variables there (use
    `-prom-env`); the CPU speed the kernel prints is wrong (time is not
    affected).
- `-cpu 7400`, `750cx`, `7447` on g3beige: boot to single user (22.1 s
  each, icount auto).
- `-smp 2`: QEMU refuses ("max CPUs supported by machine 'g3beige' is 1";
  the same for mac99).

### Network with the stock drivers
| Device | Result |
|---|---|
| `-device tulip,romfile=` (DEC 21143, 1011:0019), g3beige | The stock `DEC21x4Ethernet` table does not list `pci1011,19`. A copy of its table with the ID added (`DEC21143Q.config`, no `_reloc`) makes the **built-in** DEC21x4 class bind (`en0`, MAC read, MII link PASS). The first `ifconfig en0 up` then **hangs the guest in an interrupt storm**: QEMU models Heathrow inputs 20–28 as level-only; the kernel's Heathrow handler reads only the event registers (traced: `heathrow_read 0x20/0x10 = 0`, about 300,000 times in 0.3 s). With the `heathrow-levels` kernel patch this works (KERNEL-PATCHES.md). |
| tulip on `mac99` | Without `mpic-sources`: binds and reports the link, but its interrupt (OpenPIC source 29 or 30, depending on the slot) has no kernel id and never reaches the driver: `ping` → "Host is down", Opkts 0. With it: works like on g3beige (BOOTP, telnet, ping about 1 ms). |
| `sungem` / `drvPPCGem` on mac99 | Binds and works for a few connections, then traffic stops. One cause is a QEMU 8.2 bug in its MAC-interrupt cascade (KERNEL-PATCHES.md, "mac99"); a full fix was not found. Use tulip. |
| `pci-ohci` + `usb-tablet`, g3beige | `Registering: USBCMD [usb]` appears and boot is fine, but the tablet is never enumerated (QEMU `info usb`: `Device 0.0`, never given an address). The same PCI interrupt problem applies. With the `heathrow-levels` patch, USB keyboard and mouse work and the tablet is enumerated but not driven: it is not a boot-protocol device (KERNEL-PATCHES.md). |
| **`virtio-net-pci` + QEMUVirtioNet** (new, polled) | Works: BOOTP address 10.0.2.15 at boot, ping, telnet, ftp. See Phase 2. |

### Display
- As shipped, the guest drives QEMU's std-VGA through the Open Firmware
  framebuffer (`Registering: Display0 [QEMU,VGA]`).
  - `-g 800x600x8`: correct (other 8-bit sizes were not tried).
  - `-g 800x600x32`, `1024x768x16`, `1024x768x32`: **garbled**. The
    desktop is drawn into a quarter or a half of the width with wrong
    colours, so the WindowServer still renders at 8 bpp.
  - Monitors' mode list without the NDRV was not checked.
- **With `qemu_vga.ndrv` available to QEMU** (`-L` to its directory):
  - 1024x768x32 renders correctly at the login window and on the desktop.
  - Monitors → Colors & Resolution lists **256 / Thousands / Millions**
    and **640x480, 800x600, 1024x768, 1280x768, …**.
  - A change "will take effect when you log out". Switching 1024x768 →
    800x600 was done this way and verified (the screen came back at
    800x600).
  - No errors or unresolved imports were logged. Drawing speed was not
    measured.
  - So a Bochs-VBE display driver is **not needed**, and none was
    written.

### Other integration points
- **Idle host CPU**: 100 % of one core whenever the guest runs, idle or
  not, in every mode. The idle loop `_idle_thread_continue` busy-polls
  and its power hook `PMSetCpuState` is an empty stub. Fixed by
  **QEMUIdle**.
- **Shutdown/restart**: `halt` ends the QEMU process, 23–27 s after the
  command (the kernel's power-off path turns its PMU-style "shutdown"
  into Cuda POWERDOWN, which QEMU implements). Once in 21 runs it
  sat at `syncing disks... Killing all processes` for over a minute
  before QEMU exited; not investigated. `reboot` and QMP `system_reset`
  do **not** work on their own: QEMU resets the machine, but its CPU reset
  keeps the BAT registers the kernel set, OpenBIOS never writes BATs, and
  the firmware dies at once (the CPU loops at address 0x4). Fixed by
  **QEMUPower**.
- **Date/time**: `WARNING: preposterous time in Real Time Clock` at boot
  whenever the root file system was last written more than 90 days before
  (or after) QEMU's clock, which is the case for any factory or golden
  image; with `-rtc base=2000-06-01` it appears too. The kernel then takes
  the date from the file system and writes it back to QEMU's Cuda clock,
  so the wrong date also survives a warm restart. QEMU's answer is right;
  it is the kernel's 90-day rule in `_inittodr` (KERNEL-PATCHES.md). Fixed
  by the optional `rtc-trust` kernel patch. Without it: set the date after
  boot; the next boot of the same image is then right (the file system
  time is recent).
- **Sound**: g3beige has no sound device; `PPCAwacs` and `drvPPCBurgundy`
  report `No Such Device`. QEMU 8.2 offers PCI `ES1370`, `AC97`,
  `intel-hda`/`ich9-intel-hda` and `virtio-sound-pci`; ISA `sb16`,
  `cs4231a`, `gus` and `adlib` (g3beige has no ISA bus); and `usb-audio`
  (USB does not work with the stock kernel; with the kernel patch, USB
  audio was not tried). QEMUES1370 (Phase 2) now drives the ES1370; the
  others still have no driver.
- **Scroll wheel**: this OS has no wheel event. `NX_LASTEVENT` is 15 in
  1.2v3's `bsd/dev/event.h`, and no event type or EventDriver method
  carries wheel deltas. QEMUTablet reads `REL_WHEEL` but only counts it
  (logged at Debug Level 2). A wheel-to-key mapping was not attempted (see
  "Not done").

## Phase 2: drivers built

All five are DriverKit kernel servers (`*.config` bundles in
`/private/Drivers/ppc`). They are built in the guest with the Mac OS X
Server 1.0 developer tools (`cd X.drvproj && gnumake`) and loaded with
`driverLoader D=X`. Each logs through IOLog with a fixed prefix, declines
cleanly when its device is absent, and touches nothing it has not
identified. All of them **poll**: PCI interrupts are unusable on these
machines with the stock kernel (see `VIRTIO-NOTES.md` §5).

| | Source | Release asset |
|---|---|---|
| QEMUTablet | `drivers/QEMUTablet.drvproj` | `QEMUTablet-bundle.tar` |
| QEMUVirtioNet | `drivers/QEMUVirtioNet.drvproj` | `QEMUVirtioNet-bundle.tar` |
| QEMUIdle | `drivers/QEMUIdle.drvproj` | `QEMUIdle-bundle.tar` |
| QEMUES1370 | `drivers/QEMUES1370.drvproj` | `QEMUES1370-bundle.tar` |
| QEMUPower | `drivers/QEMUPower.drvproj` | `QEMUPower-bundle.tar` |
| shared virtio 1.0 transport | `drivers/common/virtio_pci.[ch]` (a copy is in each project that uses it) | |

**The copies of `virtio_pci.[ch]`**: QEMUTablet and QEMUVirtioNet each
carry their own identical copy of `virtio_pci.c` and `virtio_pci.h` in
their `.lksproj`. The copies are needed: Apple's project makefiles
(pb_makefiles, `CFILES = virtio_pci.c`) build only sources inside the
project directory, and this is the layout the released drivers were
compiled from. `drivers/common/` is the reference copy; when you change
the transport, copy it into both projects so that all three stay identical.

### Rebuilding
In the guest, with the Mac OS X Server 1.0 developer tools installed:
copy `drivers/` over, `cd X.drvproj && gnumake`, and take `X.config` from
the build directory pb_makefiles chooses. The `compat/` headers in each
`.lksproj` supply headers that the 1.0 tools lack. A rebuilt module takes
effect only after a restart (the first loaded copy stays loaded).

### Installing the drivers
There are two ways: from the host, into the disk image before it is
booted, or inside the running guest.

#### From the host, without booting: `tools/rhap-add-drivers.py`
`tools/rhap-add-drivers.py` writes driver bundles directly into the
Rhapsody file system of a raw disk image (or of a disk attached to a Linux
host, `/dev/sdX`). The drivers are then loaded from the image's very first
boot, including the first boot of a fresh installation into the Setup
Assistant. It needs Python 3 (standard library only) and no guest.

    tools/rhap-add-drivers.py rhapsody.img QEMUTablet-bundle.tar QEMUIdle-bundle.tar QEMUVirtioNet-bundle.tar QEMUES1370-bundle.tar QEMUPower-bundle.tar
    tools/rhap-add-drivers.py rhapsody.img QEMUTablet-bundle.tar QEMUIdle-bundle.tar QEMUVirtioNet-bundle.tar QEMUES1370-bundle.tar QEMUPower-bundle.tar --write
    tools/rhap-add-drivers.py rhapsody.img --list
    tools/rhap-add-drivers.py rhapsody.img --remove QEMUIdle --write
    tools/rhap-add-drivers.py rhapsody.img --dec21143 --write             # tulip table (patched kernel)
    tools/rhap-add-drivers.py rhapsody.img --comment-out Floppy --write    # for -M mac99
    tools/rhap-add-drivers.py rhapsody.img --undo rhapsody.img.rhap-add-drivers-DATE.undo

The first command only prints the plan; `--write` applies it. The tool does
what `install-qemu-drivers.sh` does in the guest: each bundle goes to
`/private/Drivers/ppc/NAME.config` (root/wheel, directories 555, files
444), replacing a different bundle of that name, and the line
`    driverLoader D=NAME` is added after the `SCSIServer` line of
`/etc/startup/0700_Devices` (the same file as the script produces, given
the bundles in the same order). A bundle that is already installed and
identical, and a line that is already there, are left alone, so running it
twice changes nothing. `--remove NAME` takes the bundle and its line out;
`--no-boot-line` installs the files only; `--dec21143` also installs the
DEC 21143 table for QEMU's `tulip` NIC, made from the image's own
DEC21x4Ethernet table exactly as `install-dec21143.sh` makes it in the
guest; `--comment-out NAME` turns
`    driverLoader D=NAME` into `#   driverLoader D=NAME` and leaves the
bundle (for mac99: `--comment-out Floppy`, the same change as
`guest/prepare-mac99.sh`). Any bundle tar with one
`NAME.config` directory holding `Default.table` and `NAME_reloc` works,
for example `PPCSnapper-bundle.tar` from rhapsody-drivers-mdd (whose own
package puts its line after the Burgundy block instead).

It refuses, without writing anything, when: the image is not raw (convert
qcow2 first: `qemu-img convert -O raw disk.qcow2 disk.img`); there is not
exactly one `Apple_Rhapsody_UFS` partition; the image is shorter than its
partition map says; the file system is not marked clean (shut the guest
down cleanly, or run `fsck -y` in it); the superblock has unexpected values;
a cylinder group's counts do not match its bitmaps; the space would cut
into the file system's minfree reserve; a bundle tar has an unexpected
layout (links, special files, several top-level entries, no `NAME_reloc`);
or the image is open in QEMU (it takes the same file lock QEMU does).

Before writing, it saves every block it will change to an undo file next
to the image (6–80 KB for the three QEMU bundles in the tests; for a device, in the
current directory; `--undo-file` chooses the place). `--undo` checks that
those blocks still hold what the tool wrote, puts the saved contents back
and reads them back; the image is then byte-identical to before. Writes go
in this order, each flushed before the next: the superblock marked not
clean; cylinder groups; new data and directory blocks; new inodes; existing
directory blocks; existing inodes (parent directory, the startup file
switched to its new blocks, removed inodes cleared); the summary area; the
superblock with the new totals, marked clean. Freed blocks are never reused
in the same run. An interrupted run therefore leaves a file system marked
not clean that Rhapsody's fsck repairs: interrupting a test run after the
directory blocks needed one `fsck -y`; interrupting it after the new inodes
but before the directory entries made fsck move the new bundles to
`lost+found`, and this fsck then needed a second `fsck -y` for the parent
directory's link count.

The UFS writer covers what the job needs and no more: inode, block and
fragment allocation in the cylinder groups; files with direct blocks and
one indirect block (up to 4 MB + 48 KB with 4 KB blocks); creating
directories, adding and removing entries, growing a directory (in place or
by moving it); rewriting a file into new blocks; removing a bundle tree.
For every cylinder group it changes it recomputes the counts, fragment
summary, rotational tables and cluster map and summary from the bitmaps
the way fsck's phase 5 does, then updates the summary area and the
superblock totals and time. It does not write files that need double
indirect blocks, does not handle the 4.2BSD inode or rotational-table
formats, and does not touch HFS volumes.

How it was verified (Rhapsody's own fsck, QEMU 8.2, Linux host), on copies
of a clean post-install image (8 GB) and of an installed system with a
different disk geometry (4 GB):
- after installing the three QEMU bundles, a single-user boot ran
  `/sbin/fsck -n -f /dev/rhd0a` on the read-only root (`-f` is needed:
  this fsck skips a clean file system even with `-n`). It went through
  phases 1–5 with no messages, for example
  `(1698 frags, 1938415 blocks, 0.0% fragmentation)`, 15 more files than
  before;
- every installed file was read back with a separate UFS reader and
  matched the tar in bytes, size, mode, owner and block count;
- the first normal boot of the patched clean image loaded all three drivers
  (their probe messages in the boot log), en0 got 10.0.2.15 by BOOTP, and
  a QMP absolute click on the Setup Assistant's arrow moved the pointer
  there and turned the page;
- a second run changed nothing; `--undo` gave an image byte-identical to
  the unpatched copy; `--remove` restored `0700_Devices` byte for byte and
  the free counts exactly, and fsck was clean;
- a stress run (a 300 KB file, a 70-entry directory, files at the 12-block
  boundary, an empty file, 12 more bundles so that `/private/Drivers/ppc`
  had to grow, `PPCSnapper-bundle.tar`), then a replacement and seven
  removals: fsck clean; a directory grown in place: fsck clean;
- the refusals above were each tried and left the image unchanged; the
  block-device path was tried on a Linux loop device.

Not tried: a real disk attached to a Linux machine, and hosts other than
Linux.

#### Inside the guest
Without a network yet (the usual case):
1. On the host, put the release's `*-bundle.tar` files (and
   optionally its `install-qemu-drivers.sh`) in one directory and run
   `scripts/make-driver-disk.sh qemu-drivers.img DIR`
2. Boot single-user with that disk as the second IDE disk:
   `scripts/rhapsody-qemu.sh DISK -s -x "-drive file=qemu-drivers.img,format=raw,if=ide,index=1"`
3. In the guest:

       /sbin/fsck -y
       /sbin/mount -uw /
       mkdir /tmp/q; cd /tmp/q
       dd if=/dev/rhd1h bs=512 count=1000 | tar xf -
       sh install-qemu-drivers.sh
       reboot

If a GUI session shows the driver disk as "unreadable", click Ignore,
never Initialize.

This first `reboot` does not come back under QEMU: QEMUPower is installed
by these steps but loads only at the next boot, and without it the
restarted machine stops in the firmware while QEMU keeps running (see
"Shutdown/restart" above). Once the disks have been synced, quit QEMU and
start it again; with QEMUPower loaded, later restarts come back.

`install-qemu-drivers.sh` unpacks the bundles into `/private/Drivers/ppc`
(root/wheel, read-only, as `driverLoader` requires). It adds `driverLoader
D=QEMUTablet`, `D=QEMUIdle`, `D=QEMUVirtioNet`, `D=QEMUES1370` and
`D=QEMUPower` after the SCSIServer line of `/etc/startup/0700_Devices`.
Run with names to install only some of them. With a network, copy the tars and the script over with ftp
instead and run the script as root in the directory that holds them.

To remove one: delete its line from `0700_Devices` and its
`/private/Drivers/ppc/X.config`, then restart. Do not use `kl_util -u/-d`.

Testing: the released bundles were installed with exactly these steps and
loaded at boot:
- on a fresh copy of a **clean post-install image** (Setup Assistant on
  first boot, no developer tools), using `make-driver-disk.sh`, the typed
  commands above and then `rhapsody-qemu.sh` for the normal boot. All three
  probed and attached, en0 got 10.0.2.15 by BOOTP, and the pointer and
  clicks worked in the Setup Assistant at 1024x768x32. Idle host CPU was
  2.2 %;
- on an image with the developer tools installed;
- an earlier build of the same three was also run on a second clean
  post-install image, where `ping 10.0.2.2` worked and idle CPU was
  4.6–5.6 %.

One caveat for a fresh install: with a working network, the first boot
waits at "Still searching for parent network administration (NetInfo)
server … press 'c'". Press `c`.

### QEMUTablet: seamless absolute pointer
- **Device choice.**
  - USB tablet: with the stock kernel the USB stack never enumerates the
    device (PCI interrupt problem). With the `heathrow-levels` kernel patch
    it is enumerated but still not driven, because QEMU's tablet is not a
    boot-protocol HID device and the stock driver handles only those.
  - ADB: QEMU's ADB mouse is relative only.
  - `virtio-tablet-pci`: needs only memory-mapped registers and a ring
    the driver can poll, so it is independent of the broken interrupt
    paths. This is the device used.
- **How it works.**
  - It is an `IOEventSource` subclass, the class the ADB mouse source
    uses. It registers with the kernel's event driver
    (`+registerEventSource:`) and posts `-absolutePointerEvent:at:
    inProximity:`. That method is present in the 1.2v3 kernel; it moves
    the cursor and generates button events.
  - Device coordinates (0..32767 from ABS_INFO) are scaled to the screen
    area on every report, so resolution changes are followed.
  - `-workspaceBounds` is always 0..0 because of a `<`/`>` bug in
    `-[EventDriver evSetScreen:]`, found in both Darwin 0.3 source and the
    1.2v3 binary. The driver therefore takes the union of the event
    driver's per-screen rectangles. It reads them at offsets verified in
    the 1.2v3 disassembly, guarded by a class-name and sanity check.
  - Log out and resolution changes detach all event sources. The driver
    re-attaches itself when its owner disappears.
  - Left and right buttons map to EV_LB and EV_RB. The middle button maps
    to right (table key `"Middle Button Is Right"`).
- **Verified** (headless, QMP `input-send-event`, screenshots):
  - centre (16384,16384) → cursor at 400,300 at 800x600 and at 512,384 at
    1024x768;
  - corners → 0,0 and 799,599 / 1023,0;
  - clicks focused text fields, pressed buttons and menus, and
    double-clicks opened a disk icon and launched Preferences.app (the
    Monitors test above was driven entirely through the tablet);
  - log out with no mode change: the event driver kept the source, and the
    pointer tracked at the next login window with the final build;
  - mode change (Monitors: 1024x768 Millions → 800x600 Thousands, then log
    out): the event driver dropped the source. With the previous build
    (retry every 6th report) the driver logged `re-attached to the event
    driver (1)` and `workspace is 0..800 x 0..600`, and the pointer
    tracked again. The final build retries on every report;
  - on the clean install: the pointer tracked and clicks worked in the
    Setup Assistant at 1024x768x32 (final build).
- **Table keys**: `"Poll Interval"` (ms, default 10), `"Debug Level"`
  (2 logs each posted position), `"Middle Button Is Right"`, `"Dump Device
  Tree"` (diagnostic, used only when the probe gets a non-PCI
  description).
- **No scrolling.** Rhapsody has no scroll-wheel event type: there is no
  event, and no event-driver method, that carries wheel movement. So no
  scrolling support is provided; QEMUTablet only counts wheel clicks and
  logs them at Debug Level 2.
- **Limits**:
  - one tablet;
  - no wheel (the OS has none);
  - no pressure or proximity;
  - not watched in an interactive GTK/SDL window here; behaviour there
    (no grab, pointer leaving the window) follows from QEMU's
    absolute-device handling but **was not observed**;
  - up to one poll interval (10 ms) of added latency;
  - the per-screen-table offsets are specific to kernel-190.1. On another
    kernel the guard makes the pointer stay still rather than fault.

### QEMUVirtioNet: network
- **How it works.**
  - It is an `IOEthernet` subclass modelled on Darwin 0.3's DEC 2104x
    driver.
  - It drives a virtio 1.0 device: modern ID 1041, or transitional 1000
    through its modern capabilities (the transitional case is untested).
  - Features: only MAC and VERSION_1, no offloads.
  - Two 64-entry queues. Frames are copied through wired 2 KB bounce
    buffers.
  - The rings are polled every 5 ms from the I/O thread's timeout and on
    every transmit.
- **Measured** (host ⇄ guest over QEMU user networking, 20 MB file,
  active-mode FTP with `tools/ftpget.py`):
  - clock-patched / no icount: 8.57 MB/s download from the guest,
    7.81 MB/s upload;
  - `-icount shift=auto`: 7.02 / 8.89 MB/s;
  - ping to 10.0.2.2: 2.6–45 ms, average 15–24 ms;
  - telnet login as a normal user works; BOOTP at boot works;
  - no errors in `netstat -in`.
- **Table keys**: `"Poll Interval"` (ms, default 5), `"Debug Level"`.
- **Limits**:
  - one adapter;
  - no interrupt-driven mode;
  - promiscuous mode is a driver flag only (QEMU delivers everything
    anyway);
  - no multicast filter programming (unwanted multicast is dropped in
    the driver);
  - latency is bounded by the poll interval and the kernel tick;
  - not tested with tap/bridged networking or the transitional device ID.

### QEMUIdle: idle nap
- **How it works.**
  - It starts one kernel thread at priority 0. When that thread gets the
    CPU, it applies the idle loop's own "anything runnable?" test with
    interrupts off (reading the same kernel variables, whose instruction
    encodings it checks first).
  - If nothing is runnable, it sets HID0[NAP] and MSR[POW] in the same
    `mtmsr` that re-enables interrupts. QEMU then halts the virtual CPU
    until the next interrupt. Linux uses the same technique on 6xx/7xx.
  - Afterwards it calls `thread_block()`.
  - It engages only if a `QEMU,…` node is in the device tree (OpenBIOS
    reports "OpenFirmware 3", so the firmware name cannot be used) and
    the kernel is kernel-190.1.
- **Measured** (host CPU of the QEMU process):

  | | Before | After |
  |---|---|---|
  | single user, clock-patched, transfer-disk loop polling every 2 s | 101 % | 16–18 % |
  | login window, icount auto | – | 12.5 % |
  | clean install, Setup Assistant | – | 2.2 % (final build), 4.6–5.6 % (earlier build) |

  Without the module it is 100 % in all modes. A CPU-bound awk loop took
  the same time with and without it (4.72 s vs 4.80 s guest time, same
  boot). An earlier version without the runnable test slowed it to
  9.1 s and was discarded.
- **Limits**:
  - the thread shows as busy in per-thread CPU accounting;
  - wake-up latency is up to one interrupt (10 ms tick) when a thread
    becomes runnable from a non-interrupt source (rare);
  - QEMU 7450-family CPU models (`-cpu 7447`) were not checked for nap
    support;
  - keyboard: at the login window, keys typed through QMP gave one
    auto-repeat ("eee") in 234 keystrokes with QEMUIdle running, and none
    in 156 without it. That is not conclusive, and was not seen with a
    real keyboard because none was available here. If keys repeat,
    remove the `D=QEMUIdle` line from `0700_Devices`.

### QEMUES1370: sound output
- **Device choice.** QEMU's PCI sound devices are ES1370, AC97, HDA and
  virtio-sound. The ES1370 is the simplest: one I/O BAR, one playback
  channel that loops over a buffer and reports its position, and an exact
  44.1 kHz divider. I/O space works on g3beige: OpenBIOS put BAR0 at port
  0x1000, the PCI node's `ranges` maps I/O to CPU 0xfe000000, and the
  registers read back QEMU's reset values through an uncached mapping.
- **How it works.**
  - An `IOAudio` subclass, so the system beep, SoundKit and the Sound
    preferences go through it. Playback only, 44.1 kHz 16-bit stereo.
  - DAC2 loops over a 32 KB physically contiguous ring (assembled from
    wired pages when one allocation is not contiguous). A driver thread
    reads the position every 10 ms and copies IOAudio's data 80 ms ahead,
    swapping to little-endian and applying the volume (QEMU does not
    emulate the codec's mixer). IOAudio's I/O thread retires its blocks
    from its receive timeout. No interrupts.
  - After a sound, DAC2 runs on silence for 500 ms: switched off at once,
    QEMU dropped the last ~0.3 s that it had already taken from the ring.
  - "Keep CPU Awake": on the stock kernel under `-icount shift=auto`, a
    napping CPU (QEMUIdle) stalled the poll thread for up to 0.36 s
    (131 underruns in 60 s). While sound plays the driver keeps a
    lowest-priority thread runnable so QEMUIdle does not nap. `Auto`
    (default) does this unless the kernel has the `timebase-of` patch.
- **Measured** (QEMU 8.2, `wav` backend, analysed with `tools/wavcheck.py`;
  QEMUIdle, QEMUTablet and the network driver loaded):
  - 1000.003 Hz and 440.007 Hz tones; peak 8191 for 8192 at 0 dB;
    left-only and right-only tones in the right channel;
  - a +1-per-frame counter (`qsndtest -r`) arrived complete and in order
    for 90 s on both kernels, and for 120 s and 240 s on the patched
    kernel, also under a compile-and-`find` load;
  - `SNDSetVolume(v, v)`: 43 = 0 dB, 2 dB per step (40: -6.00 dB, 32:
    -21.99 dB, 24: -37.96 dB), 1 and 0 silent;
  - the system beep (`SystemBeep.snd`) recorded sample for sample;
  - rate: 44,089 / 44,105 frames per wall-clock second (stock / patched
    kernel); host CPU while playing 100 % / 12 %;
  - installed with `rhap-add-drivers.py` on a fresh clean image: attached
    at the first boot, beep recorded in the Setup Assistant.
- **Table keys**: `"Poll Interval"` (ms, 10), `"Lookahead"` (ms, 80),
  `"Drain Time"` (ms, 500), `"Keep CPU Awake"` (`Auto`/`Yes`/`No`),
  `"Initial Attenuation"` (dB, 0), `"Debug Level"`, `"Probe Only"`,
  `"Allow Other Hardware"`.
- **Limits**:
  - not yet heard through a real backend (pa, alsa, sdl, coreaudio);
  - on the stock kernel: a full host core while playing, and sounds over
    about 100 s can lose their end (the guest clock runs about 0.84 %
    fast there; 0.95 s of a 240 s sound was lost);
  - real ES1370 cards are refused by default (their mixer is not set up);
  - no recording; one device; the Sound preferences slider itself was not
    operated in testing (the same SoundKit volume call was).
### QEMUPower: restart
- **What was wrong.** The kernel's restart path ends in
  `cuda_restart(0)`, which asks AppleCuda for its PMU-style restart; AppleCuda
  sends the Cuda command RESET_SYSTEM (0x11) and QEMU resets the machine.
  QEMU 8.2's PowerPC CPU reset leaves the BAT registers as the guest set
  them, and OpenBIOS never writes BATs. With the kernel's BATs still active
  the firmware dies a few instructions after the reset (the CPU loops at
  0x4, before the display is initialised). The same happens with QMP
  `system_reset` once the kernel has started, on both rigs and with or
  without `-icount`; a reset while the firmware is still running works.
- **What the driver does (Cuda: g3beige, mac99 `usb=off`).** Through the
  Objective-C runtime it replaces AppleCuda's `-sendMiscCommand:::::::`
  (the original is kept and called for everything else). For the restart
  command it switches interrupts off, enters real mode in a small routine
  copied into a wired page, clears all eight BAT registers, sends
  RESET_SYSTEM to the Cuda by polling its VIA, and waits for QEMU to reset.
  Power-off is left to the kernel's own path, which already works
  (`"Power Off" = "Direct"` sends POWERDOWN the same way).
- **PMU (mac99 `via=pmu`, version 1.1).** There the kernel's power
  controller is ApplePMU, whose `-sendMiscCommand:::::::` only queues the
  request for the driver's thread. QEMUPower replaces ApplePMU's
  `-StartPMUTransmission:`, which the driver calls only when no transfer
  is in progress and which puts the first byte of a request into the VIA
  shift register and drops TREQ. The PMU reset is the one byte 0xD0 (no
  arguments, no reply), and QEMU acts on it as soon as TREQ goes low. For
  that request the routine clears the BATs in real mode and then makes the
  driver's own three register writes (shift register out, SR = 0xD0, TREQ
  low); every other request goes to the original. Power-off stays with the
  kernel (PMU SHUTDOWN works).
- **Safety.** It engages only under OpenBIOS (or a `QEMU,…` device-tree
  node), on kernel-190.1 (eight Cuda-code words checked; for the PMU
  fourteen more ApplePMU words and the two length-table entries for 0xD0),
  when AppleCuda or ApplePMU is the kernel's power controller and its
  method is the expected code, and when the VIA looks right: the Cuda's
  direction register as the Cuda driver sets it, or for the PMU TREQ as an
  output, ApplePMU's register layout and its port-B pointer equal to the
  device tree's `via-pmu`. Otherwise it logs why and declines. It logs the
  Cuda or PMU clock against the kernel clock once at load, and whether the
  kernel has the `rtc-trust` patch.
- **Measured**: with QEMUIdle, QEMUTablet and the network driver loaded,
  version 1.0: guest `reboot` came back 15 times out of 15 on g3beige (rig
  A 10, rig B 5, three of them with QEMUES1370 and `-device ES1370`; 13
  with the released build), 70–81 s from the command to a shell; `halt`
  ended QEMU 14 times out of 14 after 22.9–27.5 s. Version 1.1: mac99 PMU
  6 of 6 (73.9–78.1 s), mac99 Cuda 4 of 4 (67.1–77.5 s), g3beige rig A 3
  of 3 and rig B 3 of 3 (73.8–82.6 s); `halt` 7 of 7 (22.8–28.3 s). On a
  freshly installed clean image the login window's Restart button came
  back 5 of 5 on the PMU variant and 1 of 1 on Cuda, and its Shutdown
  button ended QEMU 20–21 s later (4 of 4). Without the driver (guest
  `reboot` or QMP `system_reset` after the kernel started), or with the
  diagnostic `"Clear BATs" = "No"`, the CPU was left at 0x4 every time
  (g3beige 5 of 5; PMU 1 of 1, where QEMU's trace showed the reset command
  arriving).
- **Table keys**: `"Restart"` (`Yes`), `"Power Off"` (`Kernel`/`Direct`,
  Cuda only), `"Require OpenBIOS"`, `"Probe Only"`, `"Debug Level"`, `"PMU"`
  (`Yes`; `No` keeps the module off ApplePMU machines, as 1.0);
  `"Clear BATs"` exists only to show why it is needed.
- **Limits**: once, on the PMU variant, the first restart after the Setup
  Assistant had configured a fresh clean image restarted the machine but
  start-up then stopped at "Mounting remote file systems" with the CPU
  idle, until QEMU was relaunched; not reproduced in the other PMU
  restarts and not traced.
- **Not verified**: the Workspace's own Restart and Shut Down menu items;
  real hardware.

## Not done, and what next
- **virtio-blk**: not built. Disk throughput did not show up as a
  bottleneck in any measurement here, and a loadable driver cannot hold
  the boot volume (BootX and root-device selection; see
  `VIRTIO-NOTES.md` §7). It would serve secondary volumes only. The notes
  give the request format and the OS hooks.
- **PCI interrupts** are now fixed for g3beige by the optional
  `heathrow-levels` kernel patch (KERNEL-PATCHES.md): the stock DEC21x4 on
  `tulip` and the stock USB keyboard and mouse work with it. QEMU's
  `usb-tablet` still is not driven. The drivers here were not switched to
  interrupts; VIRTIO-NOTES.md §5 sketches what that would take.
- **Wheel**: there are no wheel events. The least-bad mapping would turn
  wheel clicks into arrow or page keys through `-keyboardEvent:...`,
  which needs keymap-correct char codes. It was not attempted; scrolling
  was out of scope for this work.
- **Real-time clock** at boot on the stock kernel: a loadable driver
  cannot repair it (by the time drivers load the kernel has already
  written the disk's date into QEMU's clock); the `rtc-trust` kernel
  patch does. **`halt`**: works; the rare long wait in `proc_shutdown`
  was not investigated.
- **Sound** beyond QEMUES1370: no recording; no AC97, HDA or
  virtio-sound driver; a real audio backend not yet tried.
- **Unverified**:
  - the interactive GTK/SDL/VNC pointer behaviour (only QMP was
    available here);
  - sungem beyond a few connections;
  - the transitional virtio-net ID;
  - tap networking;
  - long-run stability (test runs here lasted up to about 30 minutes);
  - display drawing speed;
  - sound through a real QEMU audio backend; the Sound preferences slider.

## Files
| Path | What |
|---|---|
| `README.md` | this file |
| `VIRTIO-NOTES.md` | guide to writing virtio drivers for this OS (verified vs spec-only statements marked) |
| `KERNEL-PATCHES.md` | the six optional QEMU kernel patches (three for g3beige-era problems, three for mac99): what they change, why, measurements, the tool |
| `tools/rhap-qemu-kernel.py` | applies and removes the kernel patches on a raw disk image from the host (dry run unless `--write`) |
| `guest/install-dec21143.sh` | optional guest step for the patched kernel: lets the stock DEC21x4 driver bind to QEMU's `tulip` |
| `guest/prepare-mac99.sh` | guest step for `-M mac99`: comments out the Floppy driver line (harmless on g3beige); `tools/rhap-add-drivers.py --comment-out Floppy` does the same from the host |
| `drivers/*.drvproj` | driver sources (`gnumake` in the guest) |
| `drivers/common/virtio_pci.[ch]` | the shared virtio 1.0 transport (reference copy; see above) |
| `guest/install-qemu-drivers.sh` | guest-side installer (bundles → `/private/Drivers/ppc`, boot hook); also a release asset |
| `scripts/rhapsody-qemu.sh` | host launcher with the recommended configuration; finds `qemu_vga.ndrv` or falls back to 8-bit colour; `--patched-kernel` for a patched image; `--mac99[=cuda]` for QEMU's New World machine |
| `scripts/make-driver-disk.sh` | builds a raw disk carrying the bundles and the installer, for a guest without network |
| `tools/tn.py` | minimal scriptable telnet client: logs in through the forwarded telnet port, runs one command, prints the session |
| `tools/rhap-add-drivers.py` | installs driver bundles into a raw Rhapsody disk image from the host, without booting it (see "Installing the drivers") |
| `tools/ftpget.py` | FTP throughput test through the forwarded ftp port (active mode over QEMU's user networking); used for the figures above |
| `guest/qsndtest.c` | guest test tool for QEMUES1370: tones, one-channel tones, a frame counter for gap checks, `SNDSetVolume` |
| `tools/wavcheck.py` | analyses a WAV recorded by QEMU's `wav` audio backend: frequency, levels, channels, discontinuities, counter breaks (needs numpy) |

## Related repositories

- [rhapsody-drivers-mdd](https://github.com/tin-can-tomatoes/rhapsody-drivers-mdd):
  drivers for real hardware (Power Mac G4 MDD);
- [rhapsody-patcher-mdd-linux](https://github.com/tin-can-tomatoes/rhapsody-patcher-mdd-linux):
  `rhap-mdd-patch`, including the `clock` kernel patch mentioned above
  (not needed under QEMU).

Licensed under the MIT License; see [LICENSE](LICENSE).
