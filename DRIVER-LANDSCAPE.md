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
| Machine | `-M g3beige` (Heathrow) | kernel's Gossamer support | Stock | **Works** | The only machine type that boots to the desktop. |
| Machine | `-M mac99` (New World) | kernel's Sawtooth support | Stock | **GAP** | With USB and PMU: interrupt storm, hangs early. With `usb=off`: reaches single user, second ATA channel loses interrupts. Multi-user untested. |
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
| **Network** | `tulip` (DEC 21143) | built-in DEC21x4 driver + `heathrow-levels` patch + DEC21143Q table | **This repository** + Stock | **NEW** (needs the kernel patch) | BOOTP, ping under 1 ms, FTP at about 14 MB/s down and 11 MB/s up; 20-minute soak with no errors. Interrupt-driven. `guest/install-dec21143.sh` adds the table. |
| Network | `ne2k_pci` (QEMU's default NIC), `rtl8139`, `e1000`, `pcnet` | none | — | **GAP** | No driver for these chips in the system. |
| Network | `sungem` (mac99 only) | built-in UniNorth Ethernet driver | Stock | *Untested* | mac99's interrupt problems are expected to affect it. |
| PCI interrupts | Heathrow interrupt controller | kernel | Stock | **GAP** with the stock kernel | The kernel never sees PCI interrupts on `g3beige`: QEMU reports them in a register this kernel does not read. This is why the stock network driver and USB fail, and why the drivers here poll. |
| **PCI interrupts** | Heathrow interrupt controller | kernel, `heathrow-levels` patch | **This repository** | **NEW** (needs the kernel patch) | The handler also reads QEMU's level register; interrupts are delivered, masked and re-enabled normally. Shown with tulip and USB. `mac99` (OpenPIC) is not changed by it. |
| USB (keyboard, mouse, tablet, storage, audio) | `pci-ohci` and USB devices | built-in USB controller driver | Stock | **GAP** with the stock kernel | The controller registers, but no device is ever enumerated (the interrupt problem above). |
| USB keyboard and mouse | `pci-ohci`, `usb-kbd`, `usb-mouse` | built-in USB HID (boot protocol) + `heathrow-levels` patch | **This repository** + Stock | **NEW** (needs the kernel patch) | Enumerated; typing and relative motion with clicks work. A device alone on root-hub port 1 was never enumerated, one on port 2 was; the launcher uses `usb-kbd,port=2`. The mouse is relative, so it needs QEMU's pointer grab. |
| USB tablet | `usb-tablet` | built-in USB HID | Stock | **GAP** (even with the kernel patch) | Enumerated with the patch, but never driven: QEMU's tablet is not a boot-protocol device, and the stock driver only handles boot keyboards and mice. Use `virtio-tablet-pci` with QEMUTablet. |
| USB storage, audio, hubs | `usb-storage`, `usb-audio`, … | built-in USB stack | Stock | *Untested* | Not tried, with or without the kernel patch. |
| Sound | none on `g3beige` | PPCAwacs, Burgundy | Stock | **GAP** | The machine has no sound device the stock drivers know. QEMU offers PCI `ES1370`, `AC97`, HDA and `virtio-sound-pci`; there is no driver for any of them. |
| **Idle guest CPU use** | (virtual CPU halt) | **QEMUIdle** | **This repository** | **NEW** | Idle host CPU falls from 100 % of a core to 2–18 %. One inconclusive keyboard auto-repeat observation; see the README. |
| Real-time clock | Cuda RTC | kernel, `rtc-trust` patch | **This repository** | **NEW** (needs the kernel patch) | Stock: "preposterous time in Real Time Clock" whenever the disk was last written more than 90 days from QEMU's clock; the date is then taken from the disk (and written back into QEMU's clock). With `rtc-trust` the kernel keeps QEMU's clock: guest UTC within about 2 s of the host's. See [KERNEL-PATCHES.md](KERNEL-PATCHES.md). |
| Power off | Cuda | kernel | Stock | **GAP** | `halt` stops the system but QEMU keeps running; close it by hand. `reboot` works. Cause (disassembly): the power-off path sends PMU commands and only when a PMU driver exists; g3beige has a Cuda, so nothing is sent. Not patched. |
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
| **`tools/rhap-qemu-kernel.py`** (`heathrow-levels`, `timebase-of`, `rtc-trust`) | lost PCI interrupts; `-icount` for correct time; a wrong date at boot | optional kernel patches for QEMU images: stock DEC network driver on `tulip`, stock USB keyboard and mouse, correct time at full speed, the host's date at boot. Applied from the host, dry run by default, undo restores the image byte for byte. |
| **`guest/install-dec21143.sh`** | a DEC table that omits QEMU's 21143 ID | lets the stock DEC21x4 driver bind to `tulip` (used with the kernel patch) |

The display improvement comes from QEMU's own `qemu_vga.ndrv`, not from a
driver here; the launch script only makes sure QEMU can find it.

## Gaps, most valuable first

PCI interrupts on `g3beige`, the first item of this list before, are no
longer a gap for an image that carries the `heathrow-levels` kernel patch
(see [KERNEL-PATCHES.md](KERNEL-PATCHES.md)). With the stock kernel they
still are.

1. **Sound.** Nothing at all. A polled driver for `ES1370` or
   `virtio-sound-pci` would follow the same pattern as the drivers here (or,
   with the kernel patch, could use interrupts).
2. **Real-time clock on the stock kernel.** Without the `rtc-trust` patch
   the date is wrong at boot whenever the disk image is more than 90 days
   old; a loadable driver cannot repair this (see KERNEL-PATCHES.md).
3. **Power off.** `halt` does not end the QEMU process: the kernel's
   power-off path only talks to a PMU, and g3beige has a Cuda. A fix needs
   new code that sends the Cuda power-down command.
4. **Absolute USB pointer.** QEMU's `usb-tablet` is not driven even with the
   kernel patch; QEMUTablet over virtio covers this.
5. **mac99.** The New World machine type does not boot to the desktop, so
   anything that only exists there (the PMU, the `sungem` NIC, booting an
   installer disc as a CD) is out of reach. The kernel patch does not
   change mac99's interrupt path.
6. **Scrolling.** Not possible as real events; only a key mapping could
   approximate it.
7. **Paravirtual disk.** Useful only for secondary volumes.
8. **Host integration** beyond the network: shared folders, clipboard.

Licensed under the MIT License; see [LICENSE](LICENSE).
