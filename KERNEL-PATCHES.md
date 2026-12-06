# Kernel patches for running Rhapsody 5.6 (Mac OS X Server 1.2v3) under QEMU

Six small binary patches for the stock 1.2v3 kernel (kernel-190.1,
`/mach_kernel`, 2,983,828 bytes) under QEMU. The first three came out of
the work on `g3beige` and let the kernel run well there (`heathrow-levels`
is for g3beige only; `timebase-of` and `rtc-trust` work on both machines,
and mac99 needs `timebase-of`):

| Patch | Fixes | Words |
|---|---|---|
| `heathrow-levels` | PCI device interrupts. QEMU's Heathrow interrupt controller model reports level-triggered (PCI) interrupts in a register this kernel never reads; the result is an interrupt storm or a hang. With the patch, interrupt-driven PCI devices work, including the stock DEC 21x4 Ethernet driver on QEMU's `tulip` NIC and the stock USB stack on QEMU's OHCI controller. | 12 |
| `timebase-of` | Guest time without `-icount`. The kernel takes the timebase rate from the Open Firmware device tree instead of a speed test that goes wrong under emulation. The guest gets correct time at full emulation speed, with no `-icount` and no "clock" patch. | 11 |
| `rtc-trust` | The date at boot. The kernel keeps the clock QEMU's Cuda reports (the host's) instead of replacing it with the root file system's last-write time when the two differ by more than 90 days, and no longer writes that wrong date back into QEMU's clock. Independent of the other two; works with or without `-icount`. | 2 |

The other three are for QEMU's New World machine, `-M mac99` (section
"mac99" below); with them and `timebase-of` the kernel boots there to the
desktop. The g3beige code paths never reach them:

| Patch | Fixes | Words |
|---|---|---|
| `mpic-sources` | The kernel's OpenPIC table has no interrupt id for the sources QEMU uses for the second ATA channel and for PCI INTC/INTD, so those interrupts are never dispatched. | 3 |
| `mpic-mask-unknown` | An OpenPIC source with no handler is masked instead of printing `{MPIC INT n}` for every occurrence. | 2 |
| `pmu-gpio1-off` | With `via=pmu`: QEMU's PMU interrupt line, which this kernel never acknowledges, is never attached (it caused the interrupt storm). | 1 |

`tools/rhap-qemu-kernel.py` applies and removes them on a raw disk image
from the host. It is Python 3, standard library only. `apply all` applies
all six, so one image serves both machines: an image with all six patches
still boots on g3beige (rig B layout, see "mac99" for the runs).

**These patches are for QEMU images only.** The reasons each would or would
not matter on real hardware are given below.

Everything here was observed under QEMU 8.2 (`qemu-system-ppc -M g3beige`,
and `-M mac99` where it says so) on a Linux host, with input injected through QMP; nothing was tried on a
real Mac. Measurements are host wall-clock seconds from single runs on a
shared 4-core host, so expect about ±10 %.

## Results

| | Stock kernel, `-icount shift=auto` | Stock kernel, no icount | Patched, no icount | Patched, `-icount shift=auto` |
|---|---|---|---|---|
| Boots | yes | hangs at `hc0: device detected` (reported by earlier work, not re-run here) | yes | yes |
| Kernel reports (CPU / bus) | 889 / 65.8 MHz (measured) | – | 265.6 / 66.4 MHz (from Open Firmware) | 265.6 / 66.4 MHz |
| Guest `sleep 60` takes | 61.5 s | – | 60–61 s (62.4 s including ~2 s for the measuring channel) | 62.5 s including the channel |
| Clock drift over 20 min | – | – | guest 1219 s vs host 1220 s (1 s resolution) | – |
| awk loop, 1 M iterations | 1.5–1.8 s | – | 1.43–1.65 s | 1.55 s (second run) |
| Single-user prompt | 21–22 s | – | 19.4–20.0 s | – |
| Login window, no NIC | 57 s | – | 51 s | – |
| Login window, tulip + USB kbd/mouse | – | – | 61 s | 66 s |

The "clock" patch of `rhap-mdd-patch` (rhapsody-patcher-mdd-linux) also
boots without icount, but with it guest time runs about 2.6× fast. For QEMU, `timebase-of` replaces it. Both
may be applied at once; the combination boots, but see "Interaction with
the MDD patches" for the tool side.

Network, user-mode NAT, 20 MB active-mode FTP between host and guest,
patched kernel, no icount:

| NIC and driver | Download from guest | Upload to guest | Ping 10.0.2.2 (avg) |
|---|---|---|---|
| `tulip` + stock DEC21x4 (interrupt-driven, needs `heathrow-levels`) | 13.1–13.6 MB/s; 14.1 MB/s average over a 20-min soak | 10.2–12.2 MB/s; 11.2 MB/s average over the soak | 0.12–0.59 ms |
| `virtio-net-pci` + polled QEMUVirtioNet | 8.9–9.4 MB/s | 8.9–10.5 MB/s | 9.5 ms |

20-minute soak: tulip, patched kernel, no icount, `usb-kbd`, `usb-mouse`,
`virtio-tablet-pci` and the QEMUIdle / QEMUTablet drivers loaded.
- 311 back-to-back 20 MB download + 20 MB upload pairs (about 12 GB).
- 0 failed transfers, 0 input or output errors in `netstat -in`, no
  errors in the kernel log.
- Guest clock 1219 s against host 1220 s.

## What the stock drivers now do with QEMU's devices

All results are with `heathrow-levels` applied, on `-M g3beige`.

| QEMU device | Stock driver | Result |
|---|---|---|
| `-device tulip,romfile=` (DEC 21143) | built-in DEC21x4, with the optional `DEC21143Q.config` table (below) | **Works.** It binds at boot (`en0: DECchip 21143 ... irq 0`), gets 10.0.2.15 by BOOTP, and the default route comes from `ROUTER` in `/etc/hostconfig`. ping, telnet and ftp work, with the numbers above. Without the patch the first `ifconfig en0 up` hangs the guest. |
| `-usb -device usb-kbd,port=2` | AppleUSBCMD (built in), boot-protocol keyboard | **Works.** The device is enumerated (address assigned) and typing reaches applications. QEMU sends keystrokes to the USB keyboard once it is present (QEMU source: the HID keyboard handler is activated at creation). A device that is alone on root-hub port 1 was never enumerated (five boots: the keyboard alone on port 1 four times, the mouse alone once); a device on port 2, or two devices on ports 1 and 2, were. The cause was not investigated, so the launcher puts the keyboard on port 2. |
| `-usb -device usb-mouse` | AppleUSBCMD, boot-protocol mouse | **Works, relatively.** Motion (with the system's pointer acceleration) and clicks were verified at the login window. In a desktop window it needs QEMU's mouse grab, like any relative mouse. |
| `-usb -device usb-tablet` | AppleUSBCMD | **Enumerated but not driven.** QEMU's tablet is a non-boot HID device (interface subclass 0, protocol 0). The stock driver never sends it SET_IDLE or polls its interrupt endpoint, so absolute reports never arrive. For a seamless absolute pointer use `virtio-tablet-pci` with the QEMUTablet driver (polled; unaffected by these patches). |
| ADB keyboard and mouse | stock | Unchanged; verified working with the patch. |
| IDE disk and CD | stock | Unchanged (disk boot, `fsck`, 12 GB of FTP traffic). |
| `virtio-net-pci`, `virtio-tablet-pci` + QEMUVirtioNet / QEMUTablet / QEMUIdle | polled drivers | Still work unchanged. Idle host CPU with QEMUIdle: 6.9 % (virtio) and 10 % (tulip, with a test loop polling a disk every 2 s). |

Before the patch, a USB device was never given an address (QEMU `info usb`
showed `Device 0.0`); with the patch they were addressed (`0.24`, `0.25`),
subject to the port-1 observation above.

### Optional item: DEC 21143 table (not a kernel patch)
`guest/install-dec21143.sh` is run once as root in the guest. It builds
`/private/Drivers/ppc/DEC21143Q.config` from the system's own DEC21x4
table, with `pci1011,19` added to `"Matching"` and no `"Server Name"`
(the class is built into the kernel, so nothing is loaded). It then adds
`driverLoader D=DEC21143Q` to `/etc/startup/0700_Devices`. It does not
copy any Apple file. Remove it by deleting that line and the bundle.
From the host, `tools/rhap-add-drivers.py IMAGE --dec21143 --write` makes
the same bundle from the image's own table and adds the same line (the
table it wrote was byte-identical to the script's), so a clean image has
`tulip` networking from its first boot; `--remove DEC21143Q` takes it out.

For a quick boot with a NIC, also set `HOSTNAME=...`, `ROUTER=10.0.2.2`
and `APPLETALK=-NO-` in `/etc/hostconfig`. Otherwise the boot waits at
"Trying BPWHOAMI" and in AppleTalk start-up (README.md, guest-side
settings).

## Recommended QEMU configuration

**With the patches**: `scripts/rhapsody-qemu.sh DISK --patched-kernel`
runs (with `qemu_vga.ndrv` found in `DIR`):

    qemu-system-ppc -L DIR -M g3beige -cpu g3 -m 256 -g 1024x768x32 \
      -drive file=DISK,format=raw,if=ide,index=0 \
      -usb -device usb-kbd,port=2 -device virtio-tablet-pci \
      -nic none -netdev user,id=n0,hostfwd=tcp:127.0.0.1:10023-:23,hostfwd=tcp:127.0.0.1:10021-:21 \
      -device tulip,netdev=n0,romfile= \
      -prom-env 'boot-device=hd:6,\\:tbxi' -prom-env boot-args=-v -display gtk

This exact layout was booted on a patched copy of the installed-system
image with the DEC table installed: login window in 52 s, `en0` by BOOTP,
ping 0.5–2.3 ms, the USB keyboard enumerated on port 2 and typing reached
the login window. The throughput and soak figures above were taken with a
slightly different device order (tulip in the first slot, and a USB mouse
as well).

- No `-icount`: time is right and emulation runs at full speed.
- `tulip` rather than `virtio-net-pci`: the stock driver is interrupt-driven
  and measured faster, about 14/11 MB/s against 9/10 MB/s, with about 20×
  lower latency. It needs only the table item above, and no added kernel
  module.
- `virtio-tablet-pci` with QEMUTablet stays the pointer device, because the
  stock USB stack does not drive `usb-tablet`. `usb-mouse` works but is
  relative.
- `usb-kbd` is optional; the ADB keyboard works as well. It is put on port 2
  (see the USB row above).
- QEMUIdle is still worthwhile: the idle loop still spins.
- `qemu_vga.ndrv` (QEMU's own `pc-bios` file) is still needed for 16/32-bit
  colour.

**Without the patches** (stock kernel): `scripts/rhapsody-qemu.sh DISK`
(the default) uses `-icount shift=auto`, `virtio-net-pci` with QEMUVirtioNet
and `virtio-tablet-pci` with QEMUTablet; see README.md. PCI interrupts must not be enabled there:
`tulip` hangs the guest and USB devices stay unaddressed.

`rtc-trust` needs no QEMU option and does not depend on the other two
patches, so it suits either layout.

## The tool

    tools/rhap-qemu-kernel.py IMAGE status
    tools/rhap-qemu-kernel.py IMAGE apply [NAME ...|all] [--write]
    tools/rhap-qemu-kernel.py IMAGE undo  [NAME ...|all] [--write]
    tools/rhap-qemu-kernel.py --list      # every site: VA, file offset, original -> new, meaning
    tools/rhap-qemu-kernel.py --json      # the patch table as data

- **Dry run is the default.** `apply`/`undo` print every site (image byte
  offset, kernel file offset, VA, old → new). Nothing is written without
  `--write`.
- It works on a raw image of an installed system (for a qcow2, convert it
  or patch the raw image it is based on).
- It finds `/mach_kernel` through the Apple partition map, the NeXT disk
  label and the UFS root directory. Every site is mapped through the file's
  block map (direct, single and double indirect), so a fragmented kernel is
  handled.
- It refuses to act unless:
  - the file is 2,983,828 bytes;
  - every site of the chosen patch holds exactly its original word or
    exactly its patched word;
  - no site is in a mixed state.
- After writing it flushes and reads every site back.
- The patch table (`PATCHES`) is plain data and can be moved into another
  tool.
- **Verified on both kinds of image** (copies of an installed system with
  local changes, and of a clean post-install system): apply → boot →
  measure → undo, after which the images were byte-identical to the
  originals (MD5 compared).

### Interaction with the MDD patches
- **No site overlap.** The MDD tool's sites are clock (5 words), 1080p mode
  table (2) and early NVRAM (1). They are listed in the tool, which checks
  at start-up that no site of its own collides with them.
- **Both sets on one kernel** work as a kernel: clock + 1080p + NVRAM +
  `heathrow-levels` + `timebase-of` booted to the single-user prompt (the
  MDD patches are for real hardware and do nothing useful under QEMU; this
  only shows they coexist). `rtc-trust` was not part of that test.
- **Order matters for the other tool.** The MDD tool identifies the kernel
  by an MD5 of the whole file with only its own sites masked. With these
  patches applied it reports its patches as "unrecognised" and will not
  change them. So apply or remove MDD patches **before** these, or remove
  these first. Undoing in reverse order restored the image byte for byte.
  If the two tables are merged into one tool, its identification step must
  mask both sets.

## Patch details

All addresses are virtual addresses (VA) in the kernel. `__TEXT` has vmaddr
0x5000 and file offset 0, so **file offset = VA − 0x5000**.

### Code cave
`heathrow-levels` and `timebase-of` put words into the first 17 words of
`_test_bcopy` (VA 0x13f7f0–0x13f833). It is a memory-copy self-test.
(`rtc-trust` changes two words in place and uses no cave.)

Proof that it is unused, from a scan of the kernel binary:
- no `b`/`bl`/`bc` anywhere in `__text` targets `_test_bcopy`;
- no `lis`+`addi`/`ori` pair materialises its address;
- no word in `__data`, `__const` or `__OBJC` holds its address;
- no branch from anywhere lands in 0x13f7f0–0x13f833. The only branches
  into `_test_bcopy` at all are its own internal loop branches, at
  0x13f834 and later.

The routine is dead in the stock kernel, so its first words are free.

### heathrow-levels
**The problem.** The Heathrow handler (the static function after
`_heathrow_interrupt_initialize`, entry 0x227fc4) does exactly what Darwin
0.3's `heathrow.c` `heathrow_interrupt()` does:

    irq1 = EVENTS1; irq2 = EVENTS2; CLEAR1 = irq1; CLEAR2 = irq2; dispatch set bits

QEMU 8.2's `heathrow_pic.c` treats inputs 20–28 (the PCI slots) as
level-triggered. It keeps them out of the events register, holds them only
in the levels register, and still raises the CPU interrupt while
`levels & mask` is non-zero. The kernel therefore sees events = 0,
acknowledges nothing, returns, and is interrupted again at once.

That storm was traced (`heathrow_read 0x20/0x10 = 0`, about 300,000
handler entries in 0.3 s) with QEMU's `tulip` (IRQ 23). The same mechanism
is why QEMU's OHCI controller never got its USB devices addressed.

**The change.** The handler now reads `events | (levels & mask)` for both
banks, which is what Linux's PowerMac interrupt code does on the same
chip.

    VA 0x227ff8  lwz r30,32(r11)  83CB0020 -> 4BF177F8  b 0x13f7f0
    cave:
    0x13f7f0  7C0802A6 -> 83CB0020  lwz r30,32(r11)   events1  (moved here)
    0x13f7f4  92A1FFD4 -> 83AB0010  lwz r29,16(r11)   events2  (as at 0x227ffc)
    0x13f7f8  92C1FFD8 -> 800B002C  lwz r0,44(r11)    levels1
    0x13f7fc  92E1FFDC -> 814B0024  lwz r10,36(r11)   mask1
    0x13f800  9301FFE0 -> 7C005038  and r0,r0,r10
    0x13f804  9321FFE4 -> 7FDE0378  or  r30,r30,r0
    0x13f808  9341FFE8 -> 800B001C  lwz r0,28(r11)    levels2
    0x13f80c  9361FFEC -> 814B0014  lwz r10,20(r11)   mask2
    0x13f810  9381FFF0 -> 7C005038  and r0,r0,r10
    0x13f814  93A1FFF4 -> 7FBD0378  or  r29,r29,r0
    0x13f818  93C1FFF8 -> 480E87E8  b 0x228000        back to: eieio; CLEAR1/2; dispatch

**Register use and why it is safe.**
- r11 holds the controller base from `lwz r11,-28648(r9)` at 0x227ff4.
- r0 and r10 are dead at this point: LR was already saved by the prologue;
  r10 is next written at 0x228038 and r0 at 0x228028.
- The original `lwz r29,16(r11)` at 0x227ffc is skipped and re-executed in
  the cave. Everything from 0x228000 on is untouched.
- The register offsets match the kernel's own mask handling: mask1 at
  36 (0x24) and mask2 at 20 (0x14), the same as its enable/disable
  routines. Clear registers are at 40 and 24, and levels at 44 (0x2c) and
  28 (0x1c), matching QEMU's layout.

**Why it does not storm.**
- DriverKit's dispatch, `PPCKernBusInterruptDispatch` (Darwin 0.3
  `PPCKernBus.m`), masks the line with `pmac_disable_irq` before returning,
  unless the handler asks to stay enabled.
- The driver unmasks the line in `enableAllInterrupts` after it has
  serviced the device. A still-asserted level is therefore dispatched once,
  not repeatedly.
- Writing the level bits to CLEAR is a no-op in QEMU (it ignores CLEAR for
  level inputs) and also on real hardware.

Measured: with tulip active, about 19 interrupts in 2 s at idle, mostly the
VIA timer.

**Real hardware.** Apple's code relies on real Heathrow showing asserted
level inputs in the events register; PCI cards worked on real Gossamer
machines with this kernel. Adding `levels & mask` would then only repeat
bits already present, which is harmless and is what Linux does on real
Heathrow anyway. The Power Mac G4 MDD (KeyLargo/MPIC) never runs this
handler.

The cave overwrites a dead routine. Not tested on real hardware;
**intended for QEMU images only.**

### timebase-of
**The problem.**
- `_DetermineClockSpeeds` calls `_do_clock_test`. That routine
  (`_run_clock_test`) starts VIA timer 1, which counts at 783.36 kHz
  (1/20 of the 15.67 MHz VIA clock). It runs a fixed loop of 1,250,000 × 9
  instructions, then reads how far the decrementer (which counts at the
  timebase rate) and the VIA timer have advanced.
- From those counts and a table of known Mac bus speeds it derives the CPU
  and bus frequencies. The timebase is then taken as bus/4: `identify_machine2`
  sets `dec_clock_period` and the ns conversion factors from
  `powermac_info.bus_clock_rate_hz`.
- Under TCG without icount the loop takes a host-speed-dependent time, and
  the arithmetic overflows: the result exceeds 32 bits on CPUs faster than
  about 1.07 GHz, and boot hangs.
- The existing "clock" patch reorders the arithmetic so it no longer
  overflows. But under emulation the counts it reads give 21.86 MHz for the
  bus, so the kernel assumes a 5.47 MHz timebase while QEMU's g3beige
  timebase runs at 16.6 MHz. Guest time then runs about 3× fast (measured
  about 2.6×).
- With `-icount shift=auto` the same test gives 65.85 MHz. That is close,
  but still about 0.8 % from QEMU's 4 × 16.6 MHz.

**The change.**
- The kernel already contains `_derive_from_of`, which has no callers. It
  looks up the node with `device_type` "cpu" in the Open Firmware device
  tree and reads `clock-frequency` and `bus-frequency`. It fills the same
  three variables `_do_clock_test` fills, with the same rounding to standard
  speeds.
- The patch calls it instead of the speed test, and makes it read
  `timebase-frequency` (×4) in place of `bus-frequency`. The kernel's
  "timebase = bus/4" is therefore exact on QEMU, where `bus-frequency`
  (66 MHz) and `timebase-frequency` (16.6 MHz) are not in a 4:1 ratio.

        VA 0x226ed8  480000C1 -> 48000379  bl _derive_from_of     (was bl _do_clock_test)
        VA 0x2272bc  3C800024 -> 3C800014  lis  r4,0x14            property name ->
        VA 0x2272c0  38848E10 -> 3884F820  addi r4,r4,-0x7e0         0x13f820 "timebase-frequency"
        VA 0x2272e0  90090000 -> 5400103A  slwi r0,r0,2            bus = 4 x timebase
        VA 0x2272ec  814A8474 -> 7C0A0378  mr   r10,r0             (was reload of the same variable)
        VA 0x2272f0  4C000382 -> 90090000  stw  r0,0(r9)           (was crmove filler; r9 = &bus)
        VA 0x13f820..0x13f830              "timebase-frequency\0" (5 words in the cave)

- OpenBIOS on g3beige provides `clock-frequency` = 266 MHz and
  `timebase-frequency` = 16.6 MHz on the CPU node. The kernel then reports
  `CPU Frequency: 265600000 Hz`, `BUS Frequency: 66400000 Hz`.
- The rounding in `_derive_from_of` leaves 66.4 MHz alone because it is
  not near a 0.5 MHz multiple, so the timebase is taken as exactly
  16.6 MHz.
- No speed test runs, so `-icount` makes no difference to the result.

**Combine or replace?** For QEMU this **replaces** the "clock" patch:
`_do_clock_test` is no longer called, so the overflow cannot happen.
Applying both is harmless: the clock patch's other words only reorder a
multiply and a divide that do not overflow with these inputs. That
combination was booted.

**Real hardware.** Real Open Firmware also has `timebase-frequency` on the
CPU node, and on real Macs the timebase is bus/4 by design. The patch
should therefore give the same result as a correct measurement. It was not
tested on real hardware. **Intended for QEMU images only.**

### rtc-trust
- **Problem.** `_inittodr` (VA 0xb5668) is called while the root file
  system is mounted, with the file system's last-write time. The kernel
  clock has already been set from the Cuda (`set_boot_time`, at the
  AppleCuda probe). If the two differ by more than 2 days the code tests
  "clock after 1971" (unsigned) and then calls a difference over 90 days
  "preposterous": it sets the time from the file system (`setthetime`),
  which also sends SET_TIME to the Cuda. QEMU's Cuda honours SET_TIME, so
  QEMU keeps the wrong date until it exits, and a warm restart reads it
  back. Disk images are routinely older than 90 days. (Earlier versions of
  this file guessed at an ordering problem with the Cuda reply; the reply
  arrives in time and is right.)
- **Patch (2 words).** At 0xb5714 `cmplw cr1,r0,r9` becomes `cmpw` (a
  clock before 1970, which is what a Mac clock reset to 1904 reads as,
  still falls back to the file system with "clock not set properly"), and
  at 0xb5718 the branch to the 90-day test goes to the function's normal
  exit at 0xb579c instead: a clock after 1971 is kept, without a message.
- **Time zone.** The kernel converts the Cuda's Mac-epoch seconds with the
  GMT offset stored in XPRAM 0xEC; under QEMU that reads as 0 and the
  Cuda gives UTC (QEMU's default `-rtc base=utc`), so the guest's UTC is
  the host's UTC. With `-rtc base=localtime` the guest would be off by the
  host's offset.
- **Measured** (stale images: file system time set a year before the
  host's date): stock kernel, 3 cold boots: "preposterous" and the date a
  year behind every time, also after a warm restart. With `rtc-trust`,
  rig A and rig B, 3 cold boots each plus a warm restart each: guest
  `date -u` within -2.5…+0.9 s of the host (1 s resolution), no warning,
  no SET_TIME in QEMU's trace. Undo restored the image byte for byte.
- **On real hardware** it was not tried. A Mac with a working clock
  battery would only lose the 90-day check; one with a dead battery reads
  a pre-1970 time and keeps the stock behaviour (inferred).

### mac99
For `-M mac99` (UniNorth, KeyLargo, OpenPIC). All observations are from
QEMU 8.2 with its own OpenBIOS. The kernel runs its "Sawtooth class"
code there, as it does on the Power Mac G4 MDD after its `PowerMac3,1`
spoof.

**What else is needed.** `timebase-of` (QEMU's mac99 timebase is 100 MHz
with a 100 MHz `bus-frequency`, so the stock speed test gives a guest
clock about 0.9x real time with `-icount shift=auto` and about 4x without
it; with `timebase-of`, `sleep 60` takes 60.1-60.2 s); the Floppy driver's
start-up line commented out (from the host with `tools/rhap-add-drivers.py
IMAGE --comment-out Floppy --write`, or in the guest with
`guest/prepare-mac99.sh`); and, for `usb=off` (Cuda), an Open Firmware
`nvramrc` (below). `scripts/rhapsody-qemu.sh --mac99[=cuda]` sets up the
rest. `heathrow-levels` may stay applied; it is not reached on mac99.

**Interrupt numbering.** The kernel calls an Open Firmware interrupt *n*
"irq *n* XOR 24" (`ata-3@20000`, `interrupts` 0xd, prints as "irq 21"),
and maps it back to an OpenPIC source through `_sawtooth_interrupts`
(__DATA 0x2865f4): one 16-byte entry per source, word 3 = the kernel's
interrupt id, -1 = none. Registration looks the id up; the enable routine
(0x228754) unmasks the source directly; the dispatch loop (0x228834) reads
the vector (= source) from IACK, writes EOI, and calls the entry's handler
or prints `{MPIC INT n}`.

**mpic-sources.** QEMU wires `ata-3@21000` to source 14 and INTA-D of all
three UniNorth buses to sources 27-30, swizzled by slot (QEMU
`hw/misc/macio/macio.c`, `hw/ppc/mac_newworld.c`,
`hw/pci-host/uninorth.c`; OpenBIOS's `interrupt-map` matches). The table
has ids for 27 and 28 but not for 14, 29, 30. A driver's interrupt there is
registered under id -1 (the lookup lands on slot 0) while the enable
routine unmasks the real source, which then has no handler: `{MPIC INT 14}`,
`hc1: interrupt timeout`; a NIC on 29/30 never sees an interrupt.

    VA 0x2866e0  FFFFFFFF -> 0000004E   source 14 -> id 0x4e
    VA 0x2867d0  FFFFFFFF -> 0000005D   source 29 -> id 0x5d
    VA 0x2867e0  FFFFFFFF -> 0000005E   source 30 -> id 0x5e

The ids are used by no other code (the only ids the kernel passes as
literals are 6 and 137). For these __DATA words, too, file offset = VA -
0x5000 (vmaddr 0x239000, file offset 0x234000). With the patch the second
channel and QEMU's DVD-ROM register, and tulip works interrupt-driven on
source 27 (`via=pmu` layout) and 30 (`usb=off` layout).

**pmu-gpio1-off and mpic-mask-unknown.** QEMU's PMU signals events only on
its GPIO1 line (OpenPIC source 47, level), and asserts it from the first
one-second tick, because its interrupt mask resets to ADB|TICK (QEMU
`hw/misc/macio/pmu.c`). This kernel's ApplePMU takes PMU requests from
VIA CB1 instead (IER bit 0x10, `-EnablePMUInterrupt` 0x158748), which
QEMU's PMU never raises. A `PPCKernBusInterrupt` (irq 0x37, i.e. source
47) is still attached early, with the generic handler 0x1c4594, which masks
the line only when a client took the interrupt; nobody does, so the level
line re-enters the dispatch loop for ever (seen: NIP in the loop, the
table's only handlers at 25 and 47). Deleting the `interrupts` property of
`extint-gpio1` and/or `programmer-switch` did not stop the attach; where
irq 0x37 comes from was not found. `pmu-gpio1-off` removes the id of
source 47, so the attach is refused; `mpic-mask-unknown` makes the dispatch
loop mask a source without a handler (otherwise the still-unmasked source
47 printed `{MPIC INT 47}` without end).

    VA 0x2868f0  00000101 -> FFFFFFFF   source 47: no id
    VA 0x2288b8  387E8F60 -> 68830018   xori r3,r4,24   (r4 = vector)
    VA 0x2288bc  4BE8EDD9 -> 4BFFFF09   bl 0x2287c4     (the kernel's mask routine; was bl _printf)

**Not kernel patches, but needed:**
- *Floppy*: `Floppy.config` has no `"Matching"`, so its probe always runs;
  it assumes a floppy when there is no PMU (and with a PMU when mac-io byte
  0x35 reads 0, as under QEMU), then registers the SWIM interrupt by its
  fixed id 0x88, which only the Old World tables have: `mpic_register_int:
  Interrupt 136 not found` (panic). `rhap-add-drivers.py --comment-out
  Floppy` (host) or `guest/prepare-mac99.sh` (guest) comments the driver
  out; QEMU has no floppy on g3beige either.
- *NVRAM, Cuda only*: without a PMU the kernel's `/dev/nvram` probe
  (`_nvprobe` 0x151c98) treats a 2-cell `reg` of the `nvram` node as an Old
  World NVRAM inside mac-io; OpenBIOS's `/nvram@fff04000` then gives
  0x80000000 + 0xfff04000 = 0x7ff04000, and `nvram` in
  `/etc/startup/0200_Tune` faults there. The launcher's `nvramrc` gives
  the node a 12-byte `reg`, which the probe ignores, so `nvram` reports
  "Operation not supported by device" and start-up goes on. With a PMU the
  kernel uses its Sawtooth flash code instead (no fault; `nvram` finds no
  partition).

**Real hardware.** All three are for QEMU only. `mpic-sources` and
`pmu-gpio1-off` change what the kernel does with KeyLargo sources 14, 29,
30 and 47, which mean other things on a real Mac; `mpic-mask-unknown`
would only change the handling of an interrupt nobody handles. None was
tried on real hardware. On g3beige none of them is reached: an image with
five patches (all but `rtc-trust`) booted there to multi-user (rig B, 2
runs), and a clean post-install image with all six (`apply all`) and the
DEC table reached the Setup Assistant on rig B with BOOTP over tulip (1
run).

**`reboot`.** With `via=pmu` QEMU resets on the kernel's PMU command 0xD0,
and the firmware then dies on the stale BATs as on g3beige; QEMUPower 1.1
handles this (README.md, "QEMUPower: restart"). With Cuda, QEMUPower works
as on g3beige.

**Seen but not fixed.** `sungem` with the stock `drvPPCGem`: works for a few connections, then
stops; QEMU 8.2's `sungem_eval_cascade_irq()` has the MAC status and mask
operands swapped, so the driver's mask-all writes set RXMAC, which the
driver leaves enabled, and the line stays asserted (millions of status
reads); masking RXMAC in the driver alone did not cure the stall. The CPU
speed the kernel reports with `timebase-of` is wrong on mac99 (900 MHz in
the device tree, "200000000 Hz" printed): `_derive_from_of` computes clock
x 4 in a signed 32-bit word; time is not affected.

## Investigated, no patch
- **`halt`**: no patch needed. `cuda_restart(1)` sends its PMU-style
  0x7E to the power-controller object, which on g3beige is the AppleCuda
  instance; AppleCuda's `-sendMiscCommand:::::::` maps 0x7E to Cuda
  POWERDOWN (0x0A) and 0xD0 to RESET_SYSTEM (0x11). QEMU's trace shows
  POWERDOWN arriving, and QEMU exits 23–27 s after `halt`. (Earlier
  versions of this file said nothing was sent; that was wrong.)
- **`reboot`**: not a kernel problem but a QEMU/OpenBIOS one (QEMU's CPU
  reset keeps the BATs; OpenBIOS never sets them). Fixed by the QEMUPower
  driver, which clears the BATs in real mode before sending the reset.

## Not verified
- Real hardware, for any of the patches.
- USB storage, hubs and audio devices.
- Interactive QEMU windows (all input here went through QMP).
- Long runs beyond the 20-minute soak.
- The clean post-install image was checked with `heathrow-levels` alone
  (tulip, BOOTP, ping at icount auto), with `heathrow-levels` and
  `timebase-of` together (time with and without icount), and with `timebase-of` alone (boot). USB input and the
  soak ran only on the image with local changes.
- `rtc-trust` was tested on the two development images only, not on the
  clean post-install image, and not with `-rtc base=localtime` or other
  `-rtc` settings.
- mac99: only QEMU's default CPU there (a 7400) and up to 2 GB; no session
  longer than about 20 minutes; the ADB mouse of the Cuda variant, USB
  mice, hubs and storage; writing NVRAM from the guest with the PMU.

## What interrupts would give the polled drivers
These drivers were not changed. With `heathrow-levels`:
- **QEMUVirtioNet** (an IOEthernet, so an `IODirectDevice`) could:
  - clear `VIRTQ_AVAIL_F_NO_INTERRUPT` and the PCI INTx-disable bit;
  - call `enableAllInterrupts`;
  - handle `-interruptOccurred`: read the ISR byte (which acknowledges the
    device), service the rings, and re-enable.

  The kernel would get the line from the node's `AAPL,interrupts` property.
  Expected gain, by comparison with the interrupt-driven DEC driver on the
  same machine: latency from about 10 ms to under 1 ms, and some throughput.
  It would also drop the 5 ms poll timer.
- **QEMUTablet** is an `IOEventSource`, not an `IODirectDevice`. It would
  need a small helper object to own the interrupt. A 10 ms poll is already
  adequate for a pointer, so the gain is small.

## Files
| File | What |
|---|---|
| `tools/rhap-qemu-kernel.py` | the patch tool, with the patch table as data |
| `guest/install-dec21143.sh` | optional: lets the stock DEC driver bind to QEMU's `tulip` |
| `scripts/rhapsody-qemu.sh --patched-kernel` | launcher mode for a patched image |
| `scripts/rhapsody-qemu.sh --mac99[=cuda]` | launcher mode for `-M mac99` (PMU by default, or Cuda with the `nvramrc`) |
| `guest/prepare-mac99.sh` | guest step for mac99: comments out the Floppy driver line (`tools/rhap-add-drivers.py --comment-out Floppy` does the same from the host) |

Licensed under the MIT License; see [LICENSE](LICENSE).
