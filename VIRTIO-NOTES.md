# Writing virtio drivers for Rhapsody 5.6 (Mac OS X Server 1.2v3) under QEMU

A practical guide for whoever writes the next virtio driver (virtio-blk, a
better virtio-net, virtio-console ...) for this OS: pre-IOKit Mach kernel
(kernel-190.1) with Objective-C DriverKit, big-endian PowerPC, run on
`qemu-system-ppc` 8.2 `-M g3beige`.

Everything here was learned while writing three working drivers in this
repository: `QEMUTablet` (virtio-input), `QEMUVirtioNet` (virtio-net) and the
shared transport `drivers/common/virtio_pci.[ch]`. Each statement carries a
tag:

- **[verified]**: observed in the guest under QEMU 8.2 g3beige in this work
  (log lines, screenshots, timings or a working driver).
- **[source]**: read in the kernel binary's disassembly (kernel-190.1),
  in Darwin 0.3 source (one release older), or in QEMU 8.2
  source. It was not exercised separately.
- **[spec]**: taken from the OASIS virtio specification, Version 1.0
  (cs04, 2016). For virtio-input it comes from Version 1.1 (cs01, 2019),
  because 1.0 has no input device. Section numbers are given as "§".

## 1. The short version

1. Use **modern (virtio 1.0) PCI** devices and give QEMU `romfile=` (empty).
   For network and block, also give `disable-legacy=on`. Legacy I/O-port
   BARs are not assigned by OpenBIOS on g3beige, so the legacy interface
   is unreachable anyway. [verified]
2. **Do not use interrupts on a stock kernel.** On g3beige, PCI interrupt
   lines reach this kernel's Heathrow handler in a way it cannot
   acknowledge, and the result is an interrupt storm. On mac99 the kernel
   has no interrupt id for two of the four PCI interrupt lines (details in
   §5). The `heathrow-levels` kernel patch fixes g3beige, `mpic-sources`
   mac99; see §5 and KERNEL-PATCHES.md. **Poll** the used rings from a kernel thread or from IOEthernet's
   timeout. Tell the device not to interrupt
   (`VIRTQ_AVAIL_F_NO_INTERRUPT`), and set INTx Disable in the PCI command
   register. [verified]
3. Make your class report **`+deviceStyle` = `IO_DirectDevice`**. Otherwise
   `+probe:` receives a plain `IODeviceDescription` built from the table
   instead of the matched `IOPCIDevice`. [verified]
4. Map BARs with **`kmem_alloc_pageable(kernel_map)` + `pmap_map_bd()`**.
   Do not use `IOMapPhysicalIntoIOTask()`: it maps into the IOTask's map.
   From a probe running in the kernel map you then read zero-filled
   anonymous memory, and the "registers" read back only what you wrote.
   [verified]
5. All virtio 1.0 fields are **little-endian**. Use `lwbrx/stwbrx/lhbrx/
   sthbrx` for both MMIO and ring memory. [verified]
6. Ring memory: one `kmem_alloc_wired()` page per queue (wired and
   physically contiguous within the page). Get its physical address from
   `IOPhysicalFromVirtual(IOVmTaskSelf(), va, &pa)`. [verified]

The transport in `drivers/common/virtio_pci.c` does all of the above. A new
device driver needs only to call `vp_attach`, `vp_reset`/`vp_set_status`,
`vp_negotiate`, `vq_setup`, `vq_post`/`vq_kick`/`vq_get`.

## 2. Device discovery under QEMU's PPC Mac machines

### PCI IDs [spec §4.1.2]
Vendor `0x1AF4`. Modern device ID = `0x1040 + virtio device type`: net
`0x1041`, block `0x1042`, console `0x1043`, entropy `0x1044`, input
`0x1052`. Transitional IDs `0x1000`–`0x103F` are also used: `0x1000` net,
`0x1001` block. The transport maps both kinds to a type (`vp_dev.type`).

### Which QEMU options give which device [verified]
| QEMU option | PCI ID seen | Notes |
|---|---|---|
| `-device virtio-tablet-pci` | 1af4:1052 | virtio-input exists only as a modern device |
| `-device virtio-net-pci,netdev=n0,disable-legacy=on,romfile=` | 1af4:1041 | what `QEMUVirtioNet` was tested with |
| `-device virtio-net-pci,netdev=n0,romfile=` (default, transitional) | 1af4:1000 | the driver matches it too and uses the modern capabilities. **Not tested**. The legacy BAR0 (I/O) is left unassigned by OpenBIOS. |
| `-device virtio-blk-pci,drive=d1,disable-legacy=on` | 1af4:1042 | not tested |

Without `romfile=`, QEMU 8.2 from Ubuntu refuses to start, because the
package lacks `efi-virtio.rom`. [verified]

### How the device appears in the Open Firmware tree [verified]
OpenBIOS on g3beige names an unknown PCI function `pciVVVV,DDDD`, with no
`compatible` property. Example from the kernel's device tree (dumped by
QEMUTablet's "Dump Device Tree" option):

    DT node 'pci1af4,1052' compatible '-'
      reg: 00001000 00000000 00000000 00000000 00000000 c3001020 00000000 00000000 00000000 00004000
      assigned-addresses: c3001020 00000000 81020000 00000000 00004000
      AAPL,interrupts: 00000017

`c3001020` describes a **64-bit prefetchable memory BAR** (space code 3,
register 0x20 = BAR4). OpenBIOS assigns it below 4 GB (here 0x81020000,
16 KB). The kernel still publishes the node as an `IOPCIDevice` under
`IOGracklePCIBridge`.

### Binding a DriverKit driver [verified]
- `Default.table`: `"Matching" = "pci1af4,1041 pci1af4,1000";` matches the
  node name. Do **not** add `"Bus Type" = "PCI"`, because it is not needed.
- The kernel's `NewLoadDriver()` finds the node (`+[IOTreeDevice
  findMatchingDevice:location:]`) and calls `StartDriver()`. For
  `IO_DirectDevice` classes, `StartDriver()` passes the `IOPCIDevice` as the
  description. For the default style it builds a new `IODeviceDescription`
  from the table and the PCI node is lost. [source: Darwin 0.3
  `autoconf_ppc.m`; verified by the behaviour change]
- Config space: `-[IOPCIDevice configReadLong:value:]` /
  `configWriteLong:value:` exist in the 1.2v3 kernel. The 1.0 developer
  headers do not ship `IOPCIDevice.h`, so declare them in a category on
  `Object` and test with `respondsTo:`. Values come back as numbers: word 0
  reads `0x10521af4`. [verified]
- Load with `driverLoader D=Name`. Add that line to
  `/etc/startup/0700_Devices` to load at boot.
  `guest/install-qemu-drivers.sh` does this. [verified]
- A probe that declines leaves the module loaded. A rebuilt module takes
  effect only after a restart. Never unload with `kl_util`. [verified, and
  seen in earlier driver work on this OS]

## 3. The transport on a big-endian guest

### Modern PCI capabilities [spec §4.1.4]
Walk the capability list: status bit 4 set (config 0x06), pointer at 0x34.
Vendor capabilities have ID `0x09`. For each one: `cfg_type` (byte 3: 1
common, 2 notify, 3 ISR, 4 device), `bar` (byte 4), `offset` (dword 2),
`length` (dword 3). The notify capability adds
`notify_off_multiplier` (dword 4).

QEMU 8.2 layout, all in BAR4 [verified]:

    common@BAR+0x0000  isr@BAR+0x1000  device@BAR+0x2000 (4096 bytes)  notify@BAR+0x3000 (x4)

Enable memory decoding and bus mastering, and disable INTx: `command |=
0x0002 | 0x0004 | 0x0400`. [verified that it works; bus mastering is
needed for DMA in current QEMU, per source]

### Common configuration [spec §4.1.4.3]
| off | field | access |
|---|---|---|
| 0x00 | device_feature_select | le32 |
| 0x04 | device_feature | le32 |
| 0x08 | driver_feature_select | le32 |
| 0x0C | driver_feature | le32 |
| 0x12 | num_queues | le16 |
| 0x14 | device_status | u8 |
| 0x16 | queue_select | le16 |
| 0x18 | queue_size | le16 (write a smaller power of 2 if you like) |
| 0x1C | queue_enable | le16 |
| 0x1E | queue_notify_off | le16 |
| 0x20/0x28/0x30 | queue_desc / queue_driver(avail) / queue_device(used) | le64, as two le32 |

Pitfall [verified]: QEMU's common-config region returns 0 for byte reads
of 32-bit fields (for example `device_feature` read byte by byte). Access
each field at its natural width.

### Initialization sequence [spec §3.1.1]
reset (write 0, wait for 0) → ACKNOWLEDGE (1) → DRIVER (2) → read the
features (select 0 and 1) → write the features you accept, including
**VIRTIO_F_VERSION_1 (bit 32)** → FEATURES_OK (8), read it back → set up
the queues → DRIVER_OK (4). If anything fails, write FAILED (128). [verified
for input and net: final status `0f`]

### Legacy interface, for reference only [spec §4.1.4.8, §2.4.2]
Legacy devices use an I/O BAR0 with fixed registers (host features 0,
guest features 4, queue PFN 8, queue size 12, select 14, notify 16, status
18, ISR 19, config 20). The fields are in *guest-native* endianness
(big-endian here). The ring must be one contiguous, 4096-aligned block.
On g3beige, OpenBIOS left the I/O BARs it was offered unassigned
(`BAR0: I/O at 0xffffffffffffffff` for the tulip NIC), so this path is not
usable without assigning I/O space yourself. [verified for the tulip BAR;
the virtio legacy path itself is untried]

## 4. Virtqueues and memory

### Layout used (split ring) [spec §2.4.5, §2.4.6, §2.4.8]
One 4 KB wired page per queue, 64 entries:

    desc  at +0     16 * N     {le64 addr, le32 len, le16 flags, le16 next}
    avail at +16N   6 + 2N     {le16 flags, le16 idx, le16 ring[N], le16 used_event}
    used  at align4 6 + 8N     {le16 flags, le16 idx, {le32 id, le32 len}[N], le16 avail_event}

Modern devices take three separate addresses, so the old single-block,
4096-alignment rule does not apply. The transport caps N at 128 so that
everything fits in one page. [verified with N = 64]

### Physically contiguous wired memory in 1.2v3 [verified]
- `kmem_alloc_wired(kernel_map, &va, page_size)` gives wired memory. One
  page is always physically contiguous, but larger allocations need not
  be. Allocate page by page and keep one physical address per page.
  Example: QEMUVirtioNet uses two 2 KB bounce buffers per page.
- `IOPhysicalFromVirtual(IOVmTaskSelf(), va, &pa)` returns the physical
  address.
- These functions have no header in the 1.0 tools. Declare them yourself:
  `extern int kmem_alloc_wired(void *map, unsigned *addr, unsigned size);
  extern void *kernel_map; extern unsigned page_size;`.
- Netbufs (`nb_alloc`) are ordinary kernel memory and need not be
  contiguous. The simplest correct design copies through bounce buffers.
  Zero copy would need `IOPhysicalFromVirtual` per page and a split at page
  boundaries.

### MMIO mapping [verified]
    kmem_alloc_pageable(kernel_map, &va, len);                 /* reserve kernel VA */
    pmap_map_bd(va, bar_phys, bar_phys + len, VM_PROT_READ|VM_PROT_WRITE); /* cache-inhibited */
`pmap_map_bd` is the kernel's own "back door" for device mappings: it
maps with caching disabled [source: Darwin 0.3 `pmap.c`]. Its mappings are
permanent, so map once per boot.

### Barriers and caches
- Use `eieio` after each MMIO access and `sync` before publishing
  `avail->idx` and before reading `used->idx`. The transport does this.
  [source / good practice]
- Under QEMU TCG no cache is modelled, so a missing barrier or cache
  flush does not show up in testing. On a real G3/G4 with real DMA, ring
  memory would need `flush_cache_v` / `dcbf`. That case does not arise
  for virtio. [source]

## 5. Interrupts

Short answer: poll. [verified]

- **g3beige (Heathrow PIC model)**: QEMU marks Heathrow inputs 20–28, the
  PCI slots, as level-triggered. It reports them only in the "levels"
  register and keeps the CPU interrupt asserted, but never sets them in
  "events" [source: QEMU 8.2 `heathrow_pic.c`]. This kernel's Heathrow
  handler reads only the event registers, sees 0, acknowledges nothing
  and returns. The result is an endless interrupt storm: about 300,000
  handler calls per 0.3 s, and the guest hangs. Reproduced with the stock
  DEC21x4 driver on `-device tulip` (IRQ 23) as soon as `ifconfig en0 up`
  enabled the chip's interrupts. [verified with QEMU traces
  `heathrow_read 0x20/0x10 = 0`]
- **mac99 (OpenPIC)**: the PCI interrupt is asserted (QEMU trace
  `tulip_irq ... assert`) but never reaches the driver, and the kernel logs
  `{MPIC INT 14}`. The same thing happens to the second ATA channel.
  [verified] Cause: QEMU routes PCI INTA-D to OpenPIC sources 27-30 by
  slot, and the kernel's Sawtooth table has ids only for 27 and 28 (and
  none for 14, the second ATA channel). With the `mpic-sources` patch the
  stock DEC driver works interrupt-driven on mac99 (KERNEL-PATCHES.md,
  "mac99"). [verified, with the patch]
- So set `VIRTQ_AVAIL_F_NO_INTERRUPT`, disable INTx, and poll:
  - for an `IOEthernet` subclass: re-arm `-setRelativeTimeout:ms` in
    `-timeoutOccurred` (runs in the driver's I/O thread), and also service
    the rings in `-transmit:`;
  - for anything else: `IOForkThread()` plus `IOSleep(ms)` in a loop.
  Measured cost: QEMUVirtioNet polling every 5 ms plus QEMUTablet polling
  every 10 ms adds no visible host CPU. An idle guest with QEMUIdle sits at
  5–13 % of one host core. [verified]
- **With the `heathrow-levels` kernel patch** (`tools/rhap-qemu-kernel.py`,
  [KERNEL-PATCHES.md](KERNEL-PATCHES.md)), the kernel's Heathrow handler
  also reads the level register, and PCI interrupts on g3beige are
  delivered, masked and re-enabled normally. Shown with the stock DEC21x4
  driver on `tulip` (BOOTP, ping 0.1–1 ms, FTP at 13–14 MB/s down,
  11–12 MB/s up, a 20-minute soak with no errors) and with the stock USB
  stack. [verified, with the patch only] Without the patch the polling
  advice above stands, and the drivers here keep polling either way.

### Interrupt mode for a virtio driver (design notes, untested)
Nothing below has been tried. It is what switching QEMUVirtioNet to
interrupts would take on a patched kernel:
- Keep `+deviceStyle` = `IO_DirectDevice`. The kernel already registers the
  node's interrupt (`AAPL,interrupts`; the DEC driver's log shows the
  kernel's own number for it, for example `irq 0` or `irq 13` depending on
  the slot) when it builds the device description. [source]
- Do not set `VIRTQ_AVAIL_F_NO_INTERRUPT` on the receive (and, if wanted,
  transmit) queue, and leave INTx Disable (PCI command bit 10) clear.
- After the queues are set up and DRIVER_OK is written, call
  `[self enableAllInterrupts]`.
- Implement `-interruptOccurred`: read the ISR status byte (spec §4.1.4.5;
  reading it acknowledges the device and drops INTx), service the used
  rings as the poll routine does now, then call `[self enableAllInterrupts]`
  again. DriverKit's dispatch masks the line before the message reaches the
  I/O thread, so the driver must re-enable it. [source: Darwin 0.3
  `PPCKernBus.m`]
- Keep a slow timeout (for example 100 ms) as a safety net for lost
  notifications, and fall back to polling when the kernel is unpatched.
  There is no reliable way for the driver to detect the patch other than
  checking the patched kernel words, so a table key ("Use Interrupts") is
  simpler.
- Expected gain, by comparison with the interrupt-driven DEC driver on the
  same patched kernel: round-trip latency from about 10 ms to under 1 ms,
  and some throughput (DEC 13–14 MB/s against QEMUVirtioNet's 9–10 MB/s).
  Not measured for virtio.
- QEMUTablet is an `IOEventSource`, not an `IODirectDevice`, so it would
  need a helper object to own the interrupt. Its 10 ms poll is already
  adequate for a pointer.

## 6. Plugging a network driver into the OS [verified with QEMUVirtioNet]

- Subclass `IOEthernet` (itself an `IODirectDevice`), with
  `+deviceStyle` = `IO_DirectDevice`.
- `+probe:` allocates an instance and calls `-initFromDeviceDescription:`.
  That method calls `[super initFromDeviceDescription:]`, brings up the
  hardware and calls `[self resetAndEnable:NO]`. It ends with `network =
  [super attachToNetworkWithAddress:mac]`. This creates `en0`
  (`Registering: en0 [pci1af4,1041]`). The template for all of this is
  Darwin 0.3 `kernel-7/bsd/dev/ppc/drvDECchip21040`.
- `-resetAndEnable:YES` is called by `ifconfig up`. Start the poll timer
  there.
- `-transmit:(netbuf_t)` copies `nb_map(pkt)` / `nb_size(pkt)` into a tx
  buffer behind a 12-byte zero `virtio_net_hdr`, then calls `nb_free(pkt)`
  and `[network incrementOutputPackets]`. Queue packets in an
  `IONetbufQueue` when the ring is full.
- Receive: allocate with `nb_alloc(ETHERMAXPACKET+32)`, align the start,
  then `nb_shrink_bot` to the frame length. Copy the frame, then call
  `[network handleInputPacket:nb extra:0]`. Drop unwanted multicast with
  `[super isUnwantedMulticastPacket:]`.
- Headers: import `<sys/types.h>` before `<driverkit/IOEthernet.h>`, or
  `sys/socket.h` fails on `u_char`. Netbuf calls are in `<net/netbuf.h>`
  (shipped as `System.framework/Headers/bsd/net/netbuf.h`). The 1.0 tools
  lack `machkit/NXLock.h`, which `IOEventSource.h` needs; a stub is in
  `compat/`.
- `/etc/iftab` (`* inet -AUTOMATIC-`) gets 10.0.2.15 from QEMU's BOOTP. The
  default route is **not** set automatically ("No network routing"). Add
  `route add default 10.0.2.2` or set ROUTER in `/etc/hostconfig`.
  [verified]

### virtio-net essentials [spec §5.1]
- Queues: 0 receiveq, 1 transmitq (2 controlq only with
  VIRTIO_NET_F_CTRL_VQ) [§5.1.2].
- Device config: `mac[6]` at 0 (valid with VIRTIO_NET_F_MAC, bit 5),
  `status` le16 at 6 (VIRTIO_NET_F_STATUS, bit 16) [§5.1.4].
- Header: with VERSION_1 the header is always 12 bytes:
  `{u8 flags, u8 gso_type, le16 hdr_len, le16 gso_size, le16 csum_start,
  le16 csum_offset, le16 num_buffers}` [§5.1.6]. Zero it for tx.
- Refuse everything you do not implement: CSUM (0), GUEST_CSUM (1), all
  GSO/TSO/UFO bits, MRG_RXBUF (15), CTRL_VQ (17). Then each rx buffer
  holds exactly one complete frame with its checksum already done
  [§5.1.3, §5.1.6.3]. QEMUVirtioNet accepts only MAC + VERSION_1.
  [verified that QEMU accepts this set]
- Without a control queue, QEMU's rx filter stays promiscuous, so filter
  in the driver if it matters. [source: QEMU virtio-net defaults]

## 7. Plugging a disk driver into the OS (virtio-blk), not implemented

What the OS expects [source: Darwin 0.3 driverkit `IODisk.h`,
`IODiskPartition.h`, `drvATADisk`, and the 1.2v3 boot log]:
- A disk driver is an `IODisk` subclass that registers as `hdN`/`sdN`.
  Block and character majors come from its table, as for the EIDE
  driver: `"Block Major" = "3"; "Character Major" = "15"` give
  `IDE: block major 3, character major 15` in the log. It implements the
  `IOPhysicalDiskMethods` read/write entry points (`deviceRead:` /
  `deviceWrite:` and their async forms). The kernel's `IODiskPartition`
  then reads the Apple partition map and creates the partition devices
  (`/dev/rhd0a` ...). Choose your own major numbers so you do not collide
  with hd/sd.
- The stock disk appears as `hd0` through `hc0: device detected at port
  0x810a0000 irq 21` → `ATADisk probed ...` → `Registering: hd0` →
  `Root device for /pci@80000000/mac-io@10/ata-3@20000/disk@0:8,\mach_kernel
  found: hd0`. [verified]
- **Booting from a virtio disk is not something a loadable driver can do.**
  BootX reads the kernel through Open Firmware's disk package, and the
  kernel chooses its root device from the boot path before any loadable
  driver runs. A loadable virtio-blk driver can serve **secondary**
  volumes only, unless it is built into the kernel or the booter. The root
  disk stays on emulated ATA.
- Is it worth it? Disk throughput was not the bottleneck in any test here.
  Boot to the login window is about 58 s with icount auto and is dominated
  by startup items. This was not measured further.

### virtio-blk essentials [spec §5.2]
- One request queue (0) [§5.2.2]. Config: `capacity` le64 in 512-byte
  sectors at offset 0 [§5.2.4].
- Request = three descriptors chained with `VQ_DESC_F_NEXT`:
  `{le32 type, le32 reserved, le64 sector}` (device-readable), data
  (device-writable for reads), `u8 status` (device-writable) [§5.2.6].
  Types: IN 0, OUT 1, FLUSH 4 (only with VIRTIO_BLK_F_FLUSH, bit 9).
  Status: 0 OK, 1 IOERR, 2 UNSUPP.
- `vq_post` in the transport posts single descriptors. For blk, add a
  chained variant that fills `next` and sets NEXT on all but the last.

## 8. Recommended order of work and test method
1. Start from `drivers/QEMUTablet.drvproj` or `QEMUVirtioNet.drvproj`.
   Copy `common/virtio_pci.[ch]` into the new `.lksproj`; pb_makefiles
   wants the sources in the project. Keep `WIRE` in `Load_Commands.sect`.
2. First build a probe-only version: it attaches, logs the capability
   layout and the device config, and declines. Check the log with
   `dmesg | grep Prefix`.
3. Add one queue and poll it. Confirm progress from the host without
   trusting the guest: `xp /4hx <ring pa + used offset>` in the QEMU
   monitor shows `used->idx` advancing (that is how the tablet's event
   flow was confirmed).
4. Add the OS plumbing (IOEthernet / IOEventSource / IODisk).
5. Test with a fresh restart for every rebuild. A module stays loaded
   until the restart.
6. QEMU-side tracing helps: `log trace:virtio*` and `log
   trace:heathrow*` from the HMP monitor (`human-monitor-command` over
   QMP); set `logfile` first.

Build and test loop used here, before the network driver existed: a raw
transfer disk (a plain tar written at the start of a second IDE disk
image, as `scripts/make-driver-disk.sh` builds) that a shell loop in the
guest polled every 2 s (`dd` from `/dev/rhd1h` into `tar`), so that new
files reached the guest without a network. Once QEMUVirtioNet is
installed, use telnet/ftp to the guest instead (`tools/tn.py` and
`tools/ftpget.py` script both from the host).

## 9. Pitfalls actually hit (all [verified])
1. `+probe:` got `IODeviceDescription`, not `IOPCIDevice` → missing
   `+deviceStyle` = `IO_DirectDevice`.
2. All device registers read 0 except those just written →
   `IOMapPhysicalIntoIOTask` maps into the wrong map; use
   `kmem_alloc_pageable` + `pmap_map_bd`.
3. `efi-virtio.rom` missing → `romfile=` on the device.
4. `sys/socket.h: undefined type u_char` → import `<sys/types.h>` first.
5. `machkit/NXLock.h not found` (IOEventSource) → stub header in `compat/`.
6. The event driver's `-workspaceBounds` is always 0..0 for a single screen
   at the origin, because of a `<` / `>` mix-up in `evSetScreen:` (present
   in Darwin 0.3 source and in the 1.2v3 binary). The tablet driver
   rebuilds the bounds from the event driver's per-screen table instead.
7. After log out or a resolution change, the event driver detaches every
   event source and re-attaches only its own. A loadable event source has
   to call `+[IOEventSource registerEventSource:]` again when `-owner`
   becomes nil.
8. A PCI interrupt storm (g3beige) or lost interrupts (mac99) → poll, or
   apply `heathrow-levels` / `mpic-sources`.
9. Rebuilt module not picked up → restart; the first loaded copy stays.
