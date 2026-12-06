# Driver landscape: Rhapsody 5.6 under QEMU

What each piece of QEMU's emulated hardware gets from Rhapsody 5.6 (Mac OS X
Server 1.2v3), which driver provides it, and where the gaps are. Everything
here was observed with QEMU 8.2 on the `g3beige` machine unless a row says
otherwise; the evidence and measurements are in [README.md](README.md).

How to read the **State** column:

- **Works** — usable as is.
- **NEW** — works with a driver or kernel patch from this repository
  (a row that needs the kernel patch says so).
- **Limited** — works, with a restriction that matters.
- **GAP** — poor or no support. These are listed again, ranked, at the end.
- *Untested* — nobody has tried it.

"Stock" means a driver that ships with the system. "QEMU" means a file that
ships with QEMU itself.

## By function

| Function | QEMU device | Driver | From | State | Notes |
|---|---|---|---|---|---|
| Machine | `-M g3beige` (Heathrow) | kernel's Gossamer support | Stock | **Works** | The only machine type that boots the stock kernel to the desktop. |
| Machine | `-M mac99` (New World) | kernel's Sawtooth support | Stock | **GAP** with the stock kernel | With USB and PMU: interrupt storm, hangs early. With `usb=off`: second ATA channel loses interrupts, then `nvram` faults in start-up. Both: the Floppy driver panics the kernel. |
| **Machine** | `-M mac99` (New World), `via=pmu` or `usb=off` | kernel's Sawtooth support + `timebase-of`, `mpic-sources`, `mpic-mask-unknown`, `pmu-gpio1-off` patches; Floppy driver line commented out | **This repository** + Stock | **NEW** (needs the kernel patches) | Login window and Workspace desktop with both variants; IDE on both channels, NDRV display, USB keyboard (PMU) or ADB (Cuda), tulip interrupt-driven, `halt`, and `reboot` with QEMUPower (Cuda and PMU). One CPU only. See [KERNEL-PATCHES.md](KERNEL-PATCHES.md), "mac99". |
| CPU | `g3`, `7400`, `750cx`, `7447` | kernel | Stock | **Works** | One CPU only; `g3beige` refuses `-smp`. |
| Timebase and guest clock speed | (QEMU timing) | kernel's speed measurement | Stock | **Limited** | Correct only with `-icount shift=auto`. Without it the stock kernel hangs at boot; a clock-patched kernel boots but runs guest time about 2.6 times fast. |
| Timebase and guest clock speed, no icount | (QEMU timing) | kernel, `timebase-of` patch | **This repository** | **NEW** (needs the kernel patch) | The kernel takes the timebase from Open Firmware (16.6 MHz): `sleep 60` correct, guest clock 1219 s against host 1220 s over 20 minutes (1 s resolution), full emulation speed. See [KERNEL-PATCHES.md](KERNEL-PATCHES.md). |
| Hard disk | mac-io IDE | built-in ATA driver | Stock | **Works** | DMA transfers; the boot disk is `hd0`. |
| CD-ROM | mac-io IDE, ATAPI | built-in ATAPI/SCSI layer | Stock | **Limited** | The drive registers (`sd0`). OpenBIOS cannot start the system's boot loader from it as a CD-ROM; an installer disc image boots when attached as a hard disk instead. Reading media in a running system is untested. |
| Display, 256 colours | std VGA | Open Firmware framebuffer class | Stock | **Limited** | Correct only at 8-bit depth, at the size given by `-g`. No mode switching. 16- and 32-bit modes are garbled. |
| Display, thousands/millions of colours, resolution list | std VGA | `qemu_vga.ndrv` run by the system's NDRV shim | QEMU | **Works** | Needs QEMU to find `qemu_vga.ndrv` (see the README). 1024x768x32 verified; switching resolution in Monitors verified. Drawing speed not measured. |
| Keyboard | ADB (via Cuda) | built-in ADB keyboard driver | Stock | **Works** | |
| Mouse, relative | ADB (via Cuda) | built-in ADB pointer driver | Stock | **Limited** | Works, but QEMU has to grab the host pointer. |
| **Pointer, absolute (no grab)** | `virtio-tablet-pci` | **QEMUTablet** | **This repository** | **NEW** | Tracks the host pointer at the current resolution; clicks and double-clicks; survives log out and resolution changes. Tested with injected input only, not yet in an interactive window. |
| Scroll wheel | any | none possible as events | — | **GAP** | The system has no scroll-wheel event type. A wheel-to-keys mapping was not attempted. |
| **Network** | `virtio-net-pci` (modern) | **QEMUVirtioNet** | **This repository** | **NEW** | Address by BOOTP, ping, telnet, ftp at 7–9 MB/s with user-mode networking. Tap/bridged networking and the transitional device untested. |
| Network | `tulip` (DEC 21143) | built-in DEC21x4 driver | Stock | **GAP** with the stock kernel | Binds once its table lists the device ID, then hangs the guest in an interrupt storm when the interface comes up. |
| **Network** | `tulip` (DEC 21143) | built-in DEC21x4 driver + `heathrow-levels` patch + DEC21143Q table | **This repository** + Stock | **NEW** (needs the kernel patch) | BOOTP, ping under 1 ms, FTP at about 14 MB/s down and 11 MB/s up; 20-minute soak with no errors. Interrupt-driven. `guest/install-dec21143.sh` (guest) or `tools/rhap-add-drivers.py --dec21143` (host) adds the table. |
| Network | `ne2k_pci` (QEMU's default NIC), `rtl8139`, `e1000`, `pcnet` | none | — | **GAP** | No driver for these chips in the system. |
| Network | `sungem` (mac99 only) | built-in UniNorth Ethernet driver | Stock | **GAP** | Binds and works for a few connections, then traffic stops (with the mac99 patches; one cause is a QEMU 8.2 bug in its interrupt cascade). Use tulip on mac99. |
| PCI interrupts | Heathrow interrupt controller | kernel | Stock | **GAP** with the stock kernel | The kernel never sees PCI interrupts on `g3beige`: QEMU reports them in a register this kernel does not read. This is why the stock network driver and USB fail, and why the drivers here poll. |
| **PCI interrupts** | Heathrow interrupt controller | kernel, `heathrow-levels` patch | **This repository** | **NEW** (needs the kernel patch) | The handler also reads QEMU's level register; interrupts are delivered, masked and re-enabled normally. Shown with tulip and USB. `mac99` (OpenPIC) is not changed by it. |
| **PCI interrupts, mac99** | OpenPIC | kernel, `mpic-sources` patch | **This repository** | **NEW** (needs the kernel patch) | The kernel's OpenPIC table gains ids for the sources QEMU uses for PCI INTC/INTD and the second ATA channel. Shown with tulip and the second IDE channel. |
| USB (keyboard, mouse, tablet, storage, audio) | `pci-ohci` and USB devices | built-in USB controller driver | Stock | **GAP** with the stock kernel | The controller registers, but no device is ever enumerated (the interrupt problem above). |
| USB keyboard and mouse | `pci-ohci`, `usb-kbd`, `usb-mouse` | built-in USB HID (boot protocol) + `heathrow-levels` patch | **This repository** + Stock | **NEW** (needs the kernel patch) | Enumerated; typing and relative motion with clicks work. A device alone on root-hub port 1 was never enumerated, one on port 2 was; the launcher uses `usb-kbd,port=2`. The mouse is relative, so it needs QEMU's pointer grab. |
| USB tablet | `usb-tablet` | built-in USB HID | Stock | **GAP** (even with the kernel patch) | Enumerated with the patch, but never driven: QEMU's tablet is not a boot-protocol device, and the stock driver only handles boot keyboards and mice. Use `virtio-tablet-pci` with QEMUTablet. |
| USB storage, audio, hubs | `usb-storage`, `usb-audio`, … | built-in USB stack | Stock | *Untested* | Not tried, with or without the kernel patch. |
| **Sound output** | `ES1370` | **QEMUES1370** | **This repository** | **NEW** | 44.1 kHz 16-bit stereo through IOAudio: system beep, SoundKit, volume. Polled, works on the stock kernel (keeps QEMUIdle from napping while playing there). Verified by recording with QEMU's `wav` backend; not yet through a real audio backend. No recording. |
| Sound | `AC97`, `intel-hda`, `virtio-sound-pci` | none | — | **GAP** (low priority now) | No driver; QEMUES1370 covers playback. PPCAwacs and Burgundy find no device on g3beige. |
| **Idle guest CPU use** | (virtual CPU halt) | **QEMUIdle** | **This repository** | **NEW** | Idle host CPU falls from 100 % of a core to 2–18 %. One inconclusive keyboard auto-repeat observation; see the README. |
| Real-time clock | Cuda RTC | kernel, `rtc-trust` patch | **This repository** | **NEW** (needs the kernel patch) | Stock: "preposterous time in Real Time Clock" whenever the disk was last written more than 90 days from QEMU's clock; the date is then taken from the disk (and written back into QEMU's clock). With `rtc-trust` the kernel keeps QEMU's clock: guest UTC within about 2 s of the host's. See [KERNEL-PATCHES.md](KERNEL-PATCHES.md). |
| Power off | Cuda; PMU on mac99 | kernel | Stock | **Works** | `halt` ends QEMU 23–27 s after the command (Cuda POWERDOWN; on mac99 with `via=pmu`, PMU SHUTDOWN, about 23 s). |
| Restart | Cuda; PMU on mac99 | **QEMUPower** | **This repository** | **NEW** | Stock: `reboot` (and QMP `system_reset`) leaves the CPU dead in the firmware, because QEMU's CPU reset keeps the kernel's BAT registers. QEMUPower clears them before the reset: on g3beige 15 of 15 restarts came back with 1.0 and 6 of 6 with 1.1; on mac99 4 of 4 with Cuda and 6 of 6 with the PMU (1.1). |
| Paravirtual disk | `virtio-blk-pci`, `virtio-scsi-pci` | none | — | **GAP** (low priority) | Not written. Disk speed was not a bottleneck, and a loadable driver could not hold the boot volume. [VIRTIO-NOTES.md](VIRTIO-NOTES.md) describes what it would take. |
| Other PCI SCSI | e.g. `lsi53c895a` | built-in Symbios driver | Stock | *Untested* | Expected to be stopped by the PCI interrupt problem with the stock kernel; not tried with the kernel patch. |
| Serial ports | ESCC | PPCSerialPort | Stock | *Untested* | |
| Open Firmware variables (NVRAM) | mac-io NVRAM | kernel, `nvram` | Stock | **Limited** | `boot-args` set with `-prom-env` reach the kernel. Writing from the guest is untested. |
| Host file sharing, clipboard, guest agent | `virtio-9p`, `virtio-serial`, and so on | none | — | **GAP** (workaround) | No driver. With QEMUVirtioNet, ftp and telnet through forwarded ports cover file transfer; without a network, a driver disk (see the README). `tools/rhap-add-drivers.py` installs driver bundles into a disk image from the host before the guest ever boots. |

## What this repository adds

| Driver | Replaces or fills | Effect |
|---|---|---|
| **QEMUTablet** | relative ADB mouse with pointer grab | the guest pointer follows the host pointer |
| **QEMUVirtioNet** | no usable network at all | working network under user-mode networking |
| **QEMUIdle** | an idle loop that spins | an idle guest no longer uses a whole host core |
| **QEMUES1370** | no sound at all | system beep and application sound through `-device ES1370` |
| **QEMUPower** | a restart that kills the firmware | `reboot` restarts the guest |
| **`tools/rhap-qemu-kernel.py`** (`heathrow-levels`, `timebase-of`, `rtc-trust`; for mac99 `mpic-sources`, `mpic-mask-unknown`, `pmu-gpio1-off`) | lost PCI interrupts; `-icount` for correct time; a wrong date at boot; no boot at all on mac99 | optional kernel patches for QEMU images: stock DEC network driver on `tulip`, stock USB keyboard and mouse, correct time at full speed, the host's date at boot, and the desktop on mac99. Applied from the host, dry run by default, undo restores the image byte for byte. |
| **`guest/install-dec21143.sh`**, `rhap-add-drivers.py --dec21143` | a DEC table that omits QEMU's 21143 ID | lets the stock DEC21x4 driver bind to `tulip` (used with the kernel patch), in the guest or from the host |
| **`guest/prepare-mac99.sh`**, `rhap-add-drivers.py --comment-out Floppy` | a Floppy driver that panics the kernel on mac99 | comments out its start-up line, in the guest or from the host |

The display improvement comes from QEMU's own `qemu_vga.ndrv`, not from a
driver here; the launch script only makes sure QEMU can find it.

## Gaps, most valuable first

PCI interrupts on `g3beige`, the first item of this list before, are no
longer a gap for an image that carries the `heathrow-levels` kernel patch
(see [KERNEL-PATCHES.md](KERNEL-PATCHES.md)). With the stock kernel they
still are.

1. **Real-time clock on the stock kernel.** Without the `rtc-trust` patch
   the date is wrong at boot whenever the disk image is more than 90 days
   old; a loadable driver cannot repair this (see KERNEL-PATCHES.md).
2. **Absolute USB pointer.** QEMU's `usb-tablet` is not driven even with the
   kernel patch; QEMUTablet over virtio covers this.
3. **mac99 gaps.** With the mac99 kernel patches the New World machine
   boots to the desktop, but the `sungem` NIC stalls, and booting an
   installer disc as a CD is still out of reach.
4. **Scrolling.** Not possible as real events; only a key mapping could
   approximate it.
5. **Paravirtual disk.** Useful only for secondary volumes.
6. **Host integration** beyond the network: shared folders, clipboard.
7. **Sound input, and sound through other devices.** QEMUES1370 plays
   only; nothing records, and AC97, HDA and virtio-sound have no driver.

Licensed under the MIT License; see [LICENSE](LICENSE).
