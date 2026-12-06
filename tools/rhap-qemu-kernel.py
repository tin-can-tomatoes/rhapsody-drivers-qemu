#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""rhap-qemu-kernel.py - QEMU guest patches for the Rhapsody 5.6 / Mac OS X
Server 1.2v3 kernel (kernel-190.1, /mach_kernel of 2,983,828 bytes), applied
to or removed from a raw disk image of an installed system, from the host.

    rhap-qemu-kernel.py IMAGE status
    rhap-qemu-kernel.py IMAGE apply [NAME ...|all] [--write]
    rhap-qemu-kernel.py IMAGE undo  [NAME ...|all] [--write]
    rhap-qemu-kernel.py --list | --json

apply/undo only report what they would do unless --write is given.  Every
site is checked first: it must hold exactly the original or the patched word
of the chosen patch, otherwise nothing at all is written.  After writing,
every site is read back.

Standard library only.  The patch table (PATCHES) is plain data.
"""
import os
import struct
import sys

KERNEL_SIZE = 2983828          # kernel-190.1 as shipped on 1.2v3
TEXT_VMADDR = 0x5000           # __TEXT vmaddr; its fileoff is 0, so file offset = VA - 0x5000


def site(va, orig, new, note=""):
    return {"va": va, "off": va - TEXT_VMADDR, "orig": orig, "new": new, "note": note}


# ---------------------------------------------------------------------------
# The patch table.  "cave" words overwrite the first 17 words of _test_bcopy
# (0x13f7f0), a self-test routine with no callers (no branch to it and no
# address of it anywhere in __text, __data, __const or __OBJC; no branch from
# outside lands inside its first 0x44 bytes).
# ---------------------------------------------------------------------------
PATCHES = [
    {
        "name": "heathrow-levels",
        "title": "deliver level-triggered (PCI) interrupts from QEMU's Heathrow model",
        "sites": [
            # heathrow interrupt handler (static, after _heathrow_interrupt_initialize):
            #   0x227ff8  lwz r30,32(r11)   events1   -> b cave
            site(0x227ff8, 0x83CB0020, 0x4BF177F8, "b 0x13f7f0 (cave)"),
            # cave: read events, OR in (levels & mask) for both banks, branch back
            site(0x13f7f0, 0x7C0802A6, 0x83CB0020, "lwz r30,32(r11)   events1"),
            site(0x13f7f4, 0x92A1FFD4, 0x83AB0010, "lwz r29,16(r11)   events2"),
            site(0x13f7f8, 0x92C1FFD8, 0x800B002C, "lwz r0,44(r11)    levels1"),
            site(0x13f7fc, 0x92E1FFDC, 0x814B0024, "lwz r10,36(r11)   mask1"),
            site(0x13f800, 0x9301FFE0, 0x7C005038, "and r0,r0,r10"),
            site(0x13f804, 0x9321FFE4, 0x7FDE0378, "or  r30,r30,r0"),
            site(0x13f808, 0x9341FFE8, 0x800B001C, "lwz r0,28(r11)    levels2"),
            site(0x13f80c, 0x9361FFEC, 0x814B0014, "lwz r10,20(r11)   mask2"),
            site(0x13f810, 0x9381FFF0, 0x7C005038, "and r0,r0,r10"),
            site(0x13f814, 0x93A1FFF4, 0x7FBD0378, "or  r29,r29,r0"),
            site(0x13f818, 0x93C1FFF8, 0x480E87E8, "b 0x228000 (eieio; clear; dispatch)"),
        ],
    },
    {
        "name": "timebase-of",
        "title": "take the bus/timebase rate from Open Firmware instead of measuring it",
        "sites": [
            # _DetermineClockSpeeds: bl _do_clock_test -> bl _derive_from_of
            site(0x226ed8, 0x480000C1, 0x48000379, "bl _derive_from_of"),
            # _derive_from_of (no callers in the stock kernel): read
            # "timebase-frequency" instead of "bus-frequency", and use 4 x it
            site(0x2272bc, 0x3C800024, 0x3C800014, "lis r4,0x14"),
            site(0x2272c0, 0x38848E10, 0x3884F820, "addi r4,r4,-0x7e0 -> 0x13f820 \"timebase-frequency\""),
            site(0x2272e0, 0x90090000, 0x5400103A, "slwi r0,r0,2       (bus = 4 x timebase)"),
            site(0x2272ec, 0x814A8474, 0x7C0A0378, "mr r10,r0"),
            site(0x2272f0, 0x4C000382, 0x90090000, "stw r0,0(r9)       (was crmove 0,0 filler)"),
            # the property name, in the cave after the heathrow code
            site(0x13f820, 0x90010008, 0x74696D65, "'time'"),
            site(0x13f824, 0x9421FF90, 0x62617365, "'base'"),
            site(0x13f828, 0x3D20002D, 0x2D667265, "'-fre'"),
            site(0x13f82c, 0x3BC9EE44, 0x7175656E, "'quen'"),
            site(0x13f830, 0x3B600000, 0x63790000, "'cy\\0\\0'"),
        ],
    },
    {
        "name": "rtc-trust",
        "title": "keep the Cuda (QEMU host) clock at boot instead of the file system's time",
        "sites": [
            # _inittodr: when the clock read from the Cuda is more than 2 days
            # from the root file system's time, the stock code tests "after
            # 1971" (unsigned), then calls a difference over 90 days
            # "preposterous", sets the time from the file system and writes
            # it back to the Cuda.  Patched: a signed test, and a clock after
            # 1971 is kept silently (0xb579c is the function's normal exit).
            site(0x0b5714, 0x7C804840, 0x7C804800, "cmpw cr1,r0,r9   (signed: a clock before 1970 is not trusted)"),
            site(0x0b5718, 0x41850010, 0x41850084, "bt cr1.gt,0xb579c (clock after 1971: keep it, return)"),
        ],
    },
    # ---- -M mac99 (New World: UniNorth, KeyLargo, OpenPIC).  Data and code
    # of the kernel's Sawtooth/OpenPIC support only; the g3beige (Heathrow)
    # paths never use them.  See KERNEL-PATCHES.md, "mac99".
    {
        "name": "mpic-sources",
        "title": "mac99: give OpenPIC sources 14, 29, 30 (QEMU's IDE1, PCI INTC/INTD) a kernel interrupt id",
        "sites": [
            # _sawtooth_interrupts (__DATA 0x2865f4): one 16-byte entry per
            # OpenPIC source, word 3 = the kernel's interrupt id (-1 = none)
            site(0x2866e0, 0xFFFFFFFF, 0x0000004E, "source 14 (ata-3@21000, kernel irq 22) -> id 0x4e"),
            site(0x2867d0, 0xFFFFFFFF, 0x0000005D, "source 29 (PCI INTC, kernel irq 5) -> id 0x5d"),
            site(0x2867e0, 0xFFFFFFFF, 0x0000005E, "source 30 (PCI INTD, kernel irq 6) -> id 0x5e"),
        ],
    },
    {
        "name": "mpic-mask-unknown",
        "title": "OpenPIC dispatch: mask a source with no handler instead of printing {MPIC INT n} for ever",
        "sites": [
            # dispatch loop (_mpic_interrupt_initialize+0x6b4); r4 = vector = source
            site(0x2288b8, 0x387E8F60, 0x68830018, "xori r3,r4,24      (was: format string for printf)"),
            site(0x2288bc, 0x4BE8EDD9, 0x4BFFFF09, "bl 0x2287c4        (mask the source; was bl _printf)"),
        ],
    },
    {
        "name": "pmu-gpio1-off",
        "title": "mac99,via=pmu: never attach OpenPIC source 47 (QEMU's PMU interrupt line, GPIO1)",
        "sites": [
            site(0x2868f0, 0x00000101, 0xFFFFFFFF, "_sawtooth_interrupts[47] id 0x101 -> none"),
        ],
    },
]

# Sites of the MDD patches in rhapsody-patcher-common core.c (file offsets),
# checked here so that the two sets can never overlap.
MDD_SITES = [2236584, 2236152, 2236168, 2236172, 2236180,   # clock
             2285972, 2285976,                              # 1080p mode table
             2232204]                                       # early NVRAM


class DiskError(Exception):
    pass


def be16(b, o):
    return struct.unpack(">H", b[o:o + 2])[0]


def be32(b, o):
    return struct.unpack(">I", b[o:o + 4])[0]


class Disk:
    """Apple partition map -> Apple_Rhapsody_UFS -> NeXT label -> UFS -> /mach_kernel."""

    def __init__(self, path, writable=False):
        self.f = open(path, "r+b" if writable else "rb")
        self._find_ufs()
        self._read_super()
        self.kernel = self._lookup("/mach_kernel")

    def rd(self, off, n):
        self.f.seek(off)
        d = self.f.read(n)
        if len(d) != n:
            raise DiskError("short read at %d" % off)
        return d

    def _find_ufs(self):
        b = self.rd(0, 512)
        if b[:2] != b"ER":
            raise DiskError("no Apple partition map")
        count, n, found = 1, 1, []
        while n <= count and n < 256:
            p = self.rd(n * 512, 512)
            if p[:2] != b"PM":
                break
            if n == 1:
                count = be32(p, 4)
            if p[48:80].split(b"\0")[0] == b"Apple_Rhapsody_UFS":
                found.append((be32(p, 8), be32(p, 12)))
            n += 1
        if len(found) != 1:
            raise DiskError("expected exactly one Apple_Rhapsody_UFS partition, found %d" % len(found))
        self.part, self.partlen = found[0][0] * 512, found[0][1] * 512

    def _read_super(self):
        l = self.rd(self.part, 512)
        if l[:4] not in (b"dlV3", b"dlV2", b"NeXT"):
            raise DiskError("no NeXT disk label at the start of the UFS partition")
        secsize, front = be32(l, 92), be16(l, 112)
        if secsize not in (512, 1024, 2048, 4096):
            raise DiskError("NeXT label: unexpected sector size %d" % secsize)
        self.base = self.part + front * secsize
        sb = self.rd(self.base + 8192, 2048)
        if be32(sb, 1372) != 0x011954:
            raise DiskError("no UFS superblock where the NeXT label puts it")
        g = lambda o: be32(sb, o)
        self.iblkno, self.cgoffset, self.cgmask = g(16), g(24), g(28)
        self.ncg, self.bsize, self.fsize = g(44), g(48), g(52)
        self.nindir, self.inopb, self.ipg, self.fpg = g(116), g(120), g(184), g(188)
        if (self.bsize not in (4096, 8192, 16384) or self.bsize % self.fsize or
                self.nindir != self.bsize // 4 or self.inopb != self.bsize // 128):
            raise DiskError("unsupported UFS superblock values")

    def _inode(self, ino):
        cg = ino // self.ipg
        cgbase = self.fpg * cg + self.cgoffset * (cg & ~self.cgmask)
        frag = cgbase + self.iblkno + ((ino % self.ipg) // self.inopb) * (self.bsize // self.fsize)
        d = self.rd(self.base + frag * self.fsize + (ino % self.inopb) * 128, 128)
        return {"mode": be16(d, 0), "size": struct.unpack(">Q", d[8:16])[0],
                "db": struct.unpack(">12i", d[40:88]), "ib": struct.unpack(">3i", d[88:100])}

    def _blocks(self, ino):
        """Fragment address of every logical block of the file (direct, single, double)."""
        n = (ino["size"] + self.bsize - 1) // self.bsize
        out = list(ino["db"][:min(n, 12)])
        if n > 12:
            ind = struct.unpack(">%di" % self.nindir, self.rd(self.base + ino["ib"][0] * self.fsize, self.bsize))
            out += list(ind[:n - 12])
        if n > 12 + self.nindir:
            rem = n - 12 - self.nindir
            dind = struct.unpack(">%di" % self.nindir, self.rd(self.base + ino["ib"][1] * self.fsize, self.bsize))
            for p in dind:
                if rem <= 0:
                    break
                ind = struct.unpack(">%di" % self.nindir, self.rd(self.base + p * self.fsize, self.bsize))
                out += list(ind[:rem])
                rem -= self.nindir
        if len(out) != n or any(b <= 0 for b in out):
            raise DiskError("file has holes or an unreadable block map")
        return out

    def _read_file(self, ino):
        out, left = [], ino["size"]
        for b in self._blocks(ino):
            k = min(left, self.bsize)
            out.append(self.rd(self.base + b * self.fsize, k))
            left -= k
        return b"".join(out)

    def _lookup(self, path):
        ino = 2
        for comp in [c for c in path.split("/") if c]:
            d, o, nxt = self._read_file(self._inode(ino)), 0, None
            while o + 8 <= len(d):
                i, rl, _t, nl = struct.unpack(">IHBB", d[o:o + 8])
                if rl == 0:
                    break
                if i and d[o + 8:o + 8 + nl].decode("latin-1") == comp:
                    nxt = i
                    break
                o += rl
            if nxt is None:
                raise DiskError("%s not found" % path)
            ino = nxt
        node = self._inode(ino)
        node["blockmap"] = self._blocks(node)
        return node

    def disk_offset(self, fileoff):
        """Map a byte offset in /mach_kernel to a byte offset in the image."""
        if fileoff < 0 or fileoff + 4 > self.kernel["size"]:
            raise DiskError("offset %d outside the kernel" % fileoff)
        blk, within = divmod(fileoff, self.bsize)
        if within + 4 > self.bsize:
            raise DiskError("site straddles a block boundary")
        return self.base + self.kernel["blockmap"][blk] * self.fsize + within

    def word(self, fileoff):
        return be32(self.rd(self.disk_offset(fileoff), 4), 0)

    def put(self, fileoff, value):
        self.f.seek(self.disk_offset(fileoff))
        self.f.write(struct.pack(">I", value))


def check_table():
    seen = {}
    for p in PATCHES:
        for s in p["sites"]:
            if s["off"] in seen:
                raise SystemExit("patch table error: %s and %s share offset %d" % (seen[s["off"]], p["name"], s["off"]))
            if s["off"] in MDD_SITES:
                raise SystemExit("patch table error: %s collides with an MDD patch site" % p["name"])
            seen[s["off"]] = p["name"]


def state(disk, p):
    have = [disk.word(s["off"]) for s in p["sites"]]
    if all(h == s["orig"] for h, s in zip(have, p["sites"])):
        return "not applied"
    if all(h == s["new"] for h, s in zip(have, p["sites"])):
        return "applied"
    bad = [(s, h) for h, s in zip(have, p["sites"]) if h not in (s["orig"], s["new"])]
    if bad:
        return "UNRECOGNISED (%d site(s) hold neither word, e.g. VA 0x%x = %08X)" % (len(bad), bad[0][0]["va"], bad[0][1])
    return "partly applied"


def main(argv):
    check_table()
    if argv[1:] == ["--json"]:
        import json
        print(json.dumps({"kernel_size": KERNEL_SIZE, "patches": PATCHES}, indent=1))
        return 0
    if argv[1:] == ["--list"]:
        for p in PATCHES:
            print("%-17s %s (%d words)" % (p["name"], p["title"], len(p["sites"])))
            for s in p["sites"]:
                print("    VA 0x%06x  file 0x%06x  %08X -> %08X  %s" % (s["va"], s["off"], s["orig"], s["new"], s["note"]))
        return 0
    if len(argv) < 3 or argv[2] not in ("status", "apply", "undo"):
        print(__doc__.strip().split("\n\n")[1])
        return 2
    image, cmd, rest = argv[1], argv[2], argv[3:]
    write = "--write" in rest
    names = [a for a in rest if a != "--write"]
    if cmd != "status" and not names:
        print("name the patches (or 'all'); known: %s" % " ".join(p["name"] for p in PATCHES))
        return 2
    chosen = PATCHES if (not names or names == ["all"]) else []
    for n in names:
        if n == "all":
            continue
        m = [p for p in PATCHES if p["name"] == n]
        if not m:
            print("unknown patch %r; known: %s" % (n, " ".join(p["name"] for p in PATCHES)))
            return 2
        chosen.append(m[0])
    try:
        disk = Disk(image, writable=write)
    except (OSError, DiskError) as e:
        print("cannot read %s: %s" % (image, e))
        return 1
    k = disk.kernel
    print("/mach_kernel: %d bytes, %d blocks of %d" % (k["size"], len(k["blockmap"]), disk.bsize))
    if k["size"] != KERNEL_SIZE:
        print("not the kernel these patches are for (expected %d bytes); nothing done" % KERNEL_SIZE)
        return 1
    states = {p["name"]: state(disk, p) for p in PATCHES}
    if cmd == "status":
        for p in PATCHES:
            print("%-17s %s" % (p["name"], states[p["name"]]))
        return 0
    want_new = (cmd == "apply")
    todo = []
    for p in chosen:
        st = states[p["name"]]
        if st.startswith("UNRECOGNISED") or st == "partly applied":
            print("%s: %s; nothing written" % (p["name"], st))
            return 1
        if (st == "applied") == want_new:
            print("%s: already %s" % (p["name"], "applied" if want_new else "original"))
            continue
        todo.append(p)
    if not todo:
        return 0
    for p in todo:
        print("%s %s:" % ("apply" if want_new else "undo", p["name"]))
        for s in p["sites"]:
            a, b = (s["orig"], s["new"]) if want_new else (s["new"], s["orig"])
            print("    image 0x%010x (kernel 0x%06x, VA 0x%06x)  %08X -> %08X" % (disk.disk_offset(s["off"]), s["off"], s["va"], a, b))
    if not write:
        print("dry run: add --write to change the image")
        return 0
    for p in todo:
        for s in p["sites"]:
            disk.put(s["off"], s["new"] if want_new else s["orig"])
    disk.f.flush()
    os.fsync(disk.f.fileno())
    bad = 0
    for p in todo:
        for s in p["sites"]:
            if disk.word(s["off"]) != (s["new"] if want_new else s["orig"]):
                bad += 1
                print("READ-BACK MISMATCH at VA 0x%x" % s["va"])
    print("written and read back: %s" % ("OK" if not bad else "%d mismatches" % bad))
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
