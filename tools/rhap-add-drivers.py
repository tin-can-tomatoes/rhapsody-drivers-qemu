#!/usr/bin/env python3
"""rhap-add-drivers.py - install loadable driver bundles into a Rhapsody 5.6
(Mac OS X Server 1.2v3, PowerPC) disk image without booting it, so that the
drivers are present and loaded from the image's very first boot.

  rhap-add-drivers.py IMAGE BUNDLE.tar [BUNDLE.tar ...]   plan (dry run)
  rhap-add-drivers.py IMAGE BUNDLE.tar ... --write        install
  rhap-add-drivers.py IMAGE --remove NAME [--write]       take a bundle out
  rhap-add-drivers.py IMAGE --comment-out NAME [--write]  disable a driver's boot line
  rhap-add-drivers.py IMAGE --dec21143 [--write]          DEC 21143 table for tulip
  rhap-add-drivers.py IMAGE --list                        show what is there
  rhap-add-drivers.py IMAGE --undo UNDOFILE               restore the image

IMAGE is a raw disk image or block device (Apple partition map with one
Apple_Rhapsody_UFS partition).  qcow2 and other formats must be converted
to raw first (qemu-img convert -O raw).

Each bundle tar holds one NAME.config directory (NAME_reloc, Default.table,
...).  It is written to /private/Drivers/ppc/NAME.config (root/wheel,
directories 555, files 444), replacing a bundle of that name, and the line
"    driverLoader D=NAME" is added after "    driverLoader D=SCSIServer" in
/private/etc/startup/0700_Devices, as guest/install-qemu-drivers.sh does.
--comment-out NAME turns "    driverLoader D=NAME" into "#   driverLoader
D=NAME" and leaves the bundle in place (for -M mac99, --comment-out Floppy
does what guest/prepare-mac99.sh does).  --dec21143 makes the table-only
bundle DEC21143Q.config from the image's own DEC21x4Ethernet table and adds
its line, as guest/install-dec21143.sh does in the guest.

The file system is changed with a small UFS (FFS) writer: inodes,
fragments and blocks (with a single indirect block), directory entries, and
the cylinder-group and superblock bookkeeping.  Before writing, every block
that will change is saved to an undo file.  Python 3 standard library only.
"""
import argparse
import fcntl
import hashlib
import json
import os
import re
import signal
import stat
import struct
import sys
import tarfile
import time
import zlib

VERSION = '1.1'
DRIVERS = '/private/Drivers/ppc'
STARTUP = '/private/etc/startup/0700_Devices'
ANCHOR = '    driverLoader D=SCSIServer'

DIRBLKSIZ = 1024          # Apple's UFS (ufs/dir.h: 1024 under __APPLE__)
NDADDR, NIADDR = 12, 3
ROOTINO = 2
MAXNAMLEN = 255
IFMT, IFDIR, IFREG, IFLNK = 0o170000, 0o040000, 0o100000, 0o120000
DT_DIR, DT_REG = 4, 8
FS_MAGIC, CG_MAGIC = 0x011954, 0x090255
SBOFF = 8192

# write phases, in the order they reach the disk
PH_CG, PH_NEW, PH_INODE, PH_OLD, PH_LATE, PH_CSUM = 1, 2, 3, 4, 5, 6
PHASE_NAMES = {PH_CG: 'cylinder groups (bitmaps and counts)',
               PH_NEW: 'newly allocated data and directory blocks',
               PH_INODE: 'new inodes',
               PH_OLD: 'existing directory blocks',
               PH_LATE: 'existing inodes (changed or cleared)',
               PH_CSUM: 'cylinder group summary area'}

UNDO_MAGIC = b'RHAP-ADD-DRIVERS-UNDO 1\n'

INODE_FMT = '>HhHHQiiiiii12i3iIiiII8s'


class Refuse(Exception):
    pass


def howmany(x, y):
    return (x + y - 1) // y


def popcount(b):
    return bin(int.from_bytes(b, 'big')).count('1')


# ---------------------------------------------------------------- image ----

class Image:
    """A raw disk image file or block device."""

    def __init__(self, path, write):
        self.path = path
        try:
            st = os.stat(path)
        except OSError as e:
            raise Refuse('%s: %s' % (path, e.strerror))
        self.isdev = stat.S_ISBLK(st.st_mode)
        if not (self.isdev or stat.S_ISREG(st.st_mode)):
            raise Refuse('%s is neither a regular file nor a block device' % path)
        if self.isdev and write:
            self.check_not_mounted(st)
        try:
            self.fd = os.open(path, os.O_RDWR if write else os.O_RDONLY)
        except OSError as e:
            raise Refuse('%s: cannot open%s: %s' % (path, ' for writing' if write else '', e.strerror))
        self.size = os.lseek(self.fd, 0, os.SEEK_END)
        self.writable = write
        if write:
            self.lock()

    def check_not_mounted(self, st):
        dev = os.path.realpath(self.path)
        try:
            with open('/proc/mounts') as f:
                for line in f:
                    src = line.split()[0]
                    if src.startswith('/dev/') and os.path.realpath(src).startswith(dev):
                        raise Refuse('%s (or a partition of it) is mounted: %s' % (self.path, line.strip()))
        except OSError:
            pass

    def lock(self):
        # QEMU locks bytes 100..299 of the images it opens (file-posix.c);
        # an exclusive lock on them fails while QEMU has the image open, and
        # keeps QEMU from opening it while this tool writes.
        try:
            fcntl.lockf(self.fd, fcntl.LOCK_EX | fcntl.LOCK_NB, 200, 100)
        except OSError:
            raise Refuse('%s is in use by another program (QEMU running?); stop it first' % self.path)

    def read(self, off, n):
        if off < 0 or off + n > self.size:
            raise Refuse('read past the end of the image at byte %d: the image is truncated '
                         'or its partition map is wrong' % (off + n))
        data = os.pread(self.fd, n, off)
        if len(data) != n:
            raise Refuse('short read at byte %d' % off)
        return data

    def write(self, off, data):
        if off < 0 or off + len(data) > self.size:
            raise Refuse('internal error: write outside the image')
        done = 0
        while done < len(data):
            done += os.pwrite(self.fd, data[done:], off + done)

    def sync(self):
        os.fsync(self.fd)


# ------------------------------------------------------------- inodes ------

class Inode:
    __slots__ = ('ino', 'mode', 'nlink', 'ouid', 'ogid', 'size', 'atime', 'atimens',
                 'mtime', 'mtimens', 'ctime', 'ctimens', 'db', 'ib', 'flags',
                 'blocks', 'gen', 'uid', 'gid', 'spare')

    def __init__(self, ino, raw):
        v = struct.unpack(INODE_FMT, raw)
        self.ino = ino
        (self.mode, self.nlink, self.ouid, self.ogid, self.size, self.atime, self.atimens,
         self.mtime, self.mtimens, self.ctime, self.ctimens) = v[:11]
        self.db = list(v[11:23])
        self.ib = list(v[23:26])
        self.flags, self.blocks, self.gen, self.uid, self.gid, self.spare = v[26:32]

    def pack(self):
        return struct.pack(INODE_FMT, self.mode, self.nlink, self.ouid, self.ogid, self.size,
                           self.atime, self.atimens, self.mtime, self.mtimens, self.ctime,
                           self.ctimens, *self.db, *self.ib, self.flags, self.blocks,
                           self.gen, self.uid, self.gid, self.spare)

    @property
    def ftype(self):
        return self.mode & IFMT


# --------------------------------------------------------- file system -----

class FS:
    def __init__(self, img, quiet=False):
        self.img = img
        self.overlay = {}        # fragment -> bytes (fsize), pending writes
        self.phase = {}          # fragment -> write phase
        self.newfrags = set()    # fragments allocated in this run
        self.freefrags = []      # (frag, n) to free at the end
        self.freeinos = []       # inode numbers to free at the end
        self.newinos = set()     # inodes allocated in this run
        self.dirtycg = set()
        self.ndir_delta = {}
        self.now = int(time.time())
        self.gen = self.now & 0x3fffffff
        self.log = []
        self.locate()
        self.read_superblock()
        self.load_cgs()

    # ---- locating the file system ----
    def locate(self):
        img = self.img
        if img.size < 64 * 512:
            raise Refuse('%s is too small to be a disk image' % img.path)
        b0 = img.read(0, 512)
        if b0[:4] == b'QFI\xfb':
            raise Refuse('%s is a qcow2 image; convert it to raw first: '
                         'qemu-img convert -O raw IMAGE.qcow2 IMAGE.img' % img.path)
        if b0[:2] != b'ER':
            raise Refuse('%s has no Apple partition map (not a raw Rhapsody disk image?)' % img.path)
        if struct.unpack('>H', b0[2:4])[0] not in (512, 2048):
            raise Refuse('unexpected device block size in the partition map')
        ufs = []
        n, count = 1, 1
        while n <= count and n < 256:
            e = img.read(n * 512, 512)
            if e[:2] != b'PM':
                break
            if n == 1:
                count = struct.unpack('>I', e[4:8])[0]
            pstart, plen = struct.unpack('>II', e[8:16])
            if (pstart + plen) * 512 > img.size:
                raise Refuse('partition %d (%s) ends at byte %d but the image has only %d bytes '
                             '(truncated image?)' % (n, e[48:80].split(b'\0')[0].decode('latin-1'),
                                                     (pstart + plen) * 512, img.size))
            if e[48:80].split(b'\0')[0] == b'Apple_Rhapsody_UFS':
                ufs.append((pstart, plen))
            n += 1
        if len(ufs) != 1:
            raise Refuse('%d Apple_Rhapsody_UFS partitions in the partition map; '
                         'exactly one is required' % len(ufs))
        start, blocks = ufs[0]
        self.part_off, self.part_len = start * 512, blocks * 512
        if self.part_off + self.part_len > img.size:
            raise Refuse('the Apple_Rhapsody_UFS partition ends at byte %d but the image has '
                         'only %d bytes (truncated image?)' % (self.part_off + self.part_len, img.size))
        lab = img.read(self.part_off, 512)
        if lab[:4] not in (b'dlV3', b'dlV2', b'NeXT'):
            raise Refuse('no NeXT disk label at the start of the Apple_Rhapsody_UFS partition')
        self.secsize = struct.unpack('>I', lab[92:96])[0]
        front = struct.unpack('>H', lab[112:114])[0]
        if self.secsize not in (512, 1024, 2048, 4096):
            raise Refuse('NeXT disk label: unexpected sector size %d' % self.secsize)
        # The file system starts after the label's front porch (dl_front
        # sectors of dl_secsize bytes); the label's own position fields are
        # not used.
        self.rel = front * self.secsize
        self.base = self.part_off + self.rel
        if self.rel + SBOFF + 8192 > self.part_len:
            raise Refuse('NeXT disk label puts the file system outside its partition')

    # ---- superblock ----
    def read_superblock(self):
        raw = self.img.read(self.base + SBOFF, 8192)
        if struct.unpack('>i', raw[1372:1376])[0] != FS_MAGIC:
            raise Refuse('no UFS superblock where the NeXT disk label puts the file system')
        g = lambda o: struct.unpack('>i', raw[o:o + 4])[0]
        # struct fs (ufs/ffs/fs.h): 48 int32 fields from fs_firstfield to fs_fpg
        names = ('firstfield unused_1 sblkno cblkno iblkno dblkno cgoffset cgmask time size '
                 'dsize ncg bsize fsize frag minfree rotdelay rps bmask fmask bshift fshift '
                 'maxcontig maxbpg fragshift fsbtodb sbsize csmask csshift nindir inopb nspf '
                 'optim npsect interleave trackskew headswitch trkseek csaddr cssize cgsize '
                 'ntrak nsect spc ncyl cpg ipg fpg').split()
        for k, n in enumerate(names):
            setattr(self, n, g(4 * k))
        for n, o in (('contigsumsize', 1316), ('maxsymlinklen', 1320), ('inodefmt', 1324),
                     ('postblformat', 1356), ('nrpos', 1360), ('magic', 1372)):
            setattr(self, n, g(o))
        if self.sbsize < 1376 or self.sbsize > 8192:
            raise Refuse('UFS superblock: unexpected fs_sbsize %d' % self.sbsize)
        self.sb = bytearray(raw[:self.sbsize])
        self.sb_orig = bytes(self.sb)
        self.clean = raw[209]
        self.cstotal = list(struct.unpack('>4i', raw[192:208]))
        self.check_geometry()

    def check_geometry(self):
        bad = []
        if self.bsize not in (4096, 8192, 16384):
            bad.append('block size %d' % self.bsize)
        if self.frag not in (1, 2, 4, 8) or self.fsize * self.frag != self.bsize:
            bad.append('fragment size %d x %d' % (self.fsize, self.frag))
        if self.bsize != 1 << self.bshift or self.fsize != 1 << self.fshift or \
           self.frag != 1 << self.fragshift:
            bad.append('shift values')
        if self.nindir != self.bsize // 4 or self.inopb != self.bsize // 128:
            bad.append('NINDIR/INOPB')
        if self.fsize % self.secsize or self.nspf != self.fsize // self.secsize or \
           self.nspf != 1 << self.fsbtodb:
            bad.append('sectors per fragment (label sector %d, fs_nspf %d, fs_fsbtodb %d)'
                       % (self.secsize, self.nspf, self.fsbtodb))
        if self.ncg <= 0 or self.ipg <= 0 or self.fpg <= 0 or self.fpg % self.frag or \
           self.ipg % self.inopb or self.size <= 0 or self.size > self.ncg * self.fpg or \
           self.size <= (self.ncg - 1) * self.fpg:
            bad.append('cylinder group geometry')
        if self.cgsize > self.bsize or self.cgsize % self.fsize or self.cssize < 16 * self.ncg:
            bad.append('cylinder group or summary sizes')
        if self.postblformat != 1:
            bad.append('rotational table format %d (only the dynamic format is handled)' % self.postblformat)
        if self.inodefmt != 2:
            bad.append('inode format %d (only the 4.4BSD format is handled)' % self.inodefmt)
        if self.nrpos <= 0 or self.nsect <= 0 or self.npsect <= 0 or self.spc <= 0 or self.cpg <= 0:
            bad.append('rotational layout values')
        if self.contigsumsize < 0 or self.contigsumsize > 16 or self.maxsymlinklen < 0:
            bad.append('cluster/symlink values')
        if self.minfree < 0 or self.minfree > 99:
            bad.append('minfree %d' % self.minfree)
        if self.rel + self.size * self.fsize > self.part_len:
            bad.append('file system larger than its partition')
        if bad:
            raise Refuse('UFS superblock has unsupported or inconsistent values: ' + '; '.join(bad))
        if self.clean != 1:
            raise Refuse('the file system is not marked clean (fs_clean=%d); run fsck on it in '
                         'Rhapsody (or shut it down cleanly) first' % self.clean)

    # ---- fragment I/O through the overlay ----
    def frag_off(self, f):
        return self.base + f * self.fsize

    def rfrag(self, f, n=1):
        if f < 0 or f + n > self.size:
            raise Refuse('fragment %d..%d outside the file system (damaged block pointer?)' % (f, f + n))
        if not any((f + i) in self.overlay for i in range(n)):
            return self.img.read(self.frag_off(f), n * self.fsize)
        out = []
        for i in range(n):
            d = self.overlay.get(f + i)
            out.append(d if d is not None else self.img.read(self.frag_off(f + i), self.fsize))
        return b''.join(out)

    def wfrag(self, f, data, phase):
        assert len(data) % self.fsize == 0
        for i in range(len(data) // self.fsize):
            fr = f + i
            if fr < 0 or fr >= self.size:
                raise Refuse('internal error: write to fragment %d outside the file system' % fr)
            self.overlay[fr] = bytes(data[i * self.fsize:(i + 1) * self.fsize])
            self.phase[fr] = PH_NEW if fr in self.newfrags else phase

    # ---- cylinder groups ----
    def cgbase(self, c):
        return self.fpg * c

    def cgstart(self, c):
        return self.cgbase(c) + self.cgoffset * (c & ~self.cgmask)

    def cgtod(self, c):
        return self.cgstart(c) + self.cblkno

    def load_cgs(self):
        nf = howmany(self.cssize, self.fsize)
        self.csum_raw = bytearray(self.rfrag(self.csaddr, nf))
        self.cg = []
        tot = [0, 0, 0, 0]
        # per-block tables for the rotational summaries (same for every group)
        nsf = self.nspf
        self.cylno = []
        self.rpos = []
        for i in range(0, self.fpg, self.frag):
            x = i * nsf % self.spc
            self.cylno.append(i * nsf // self.spc)
            self.rpos.append(((x // self.nsect * self.trackskew + x % self.nsect * self.interleave)
                              % self.nsect) * self.nrpos // self.npsect)
        for c in range(self.ncg):
            buf = bytearray(self.rfrag(self.cgtod(c), self.cgsize // self.fsize))
            magic, cgx = struct.unpack_from('>ii', buf, 4)[0], struct.unpack_from('>i', buf, 12)[0]
            if magic != CG_MAGIC or cgx != c:
                raise Refuse('cylinder group %d: bad magic number or index' % c)
            ndblk = struct.unpack_from('>i', buf, 20)[0]
            dmax = min(self.cgbase(c) + self.fpg, self.size)
            if ndblk != dmax - self.cgbase(c):
                raise Refuse('cylinder group %d: unexpected number of data fragments' % c)
            offs = struct.unpack_from('>8i', buf, 84)
            if not (168 <= offs[0] < offs[1] < offs[2] < offs[3] < offs[4] <= self.cgsize):
                raise Refuse('cylinder group %d: map offsets out of order' % c)
            rotor, frotor, irotor = struct.unpack_from('>3i', buf, 40)
            if not (0 <= rotor < ndblk and 0 <= frotor < ndblk and 0 <= irotor < self.ipg):
                raise Refuse('cylinder group %d: rotor out of range (fsck would reset it)' % c)
            check = bytearray(buf)
            self.recompute(c, check)
            if check != buf:
                diff = [o for o in range(len(buf)) if buf[o] != check[o]]
                raise Refuse('cylinder group %d: its counts and summaries do not match its bitmaps '
                             '(first difference at byte %d); run fsck in Rhapsody first' % (c, diff[0]))
            cs = struct.unpack_from('>4i', buf, 24)
            if list(cs) != list(struct.unpack_from('>4i', self.csum_raw, 16 * c)):
                raise Refuse('cylinder group %d: its counts differ from the summary area; '
                             'run fsck in Rhapsody first' % c)
            for k in range(4):
                tot[k] += cs[k]
            self.cg.append(buf)
        if tot != self.cstotal:
            raise Refuse('the superblock\'s total counts differ from the cylinder groups; '
                         'run fsck in Rhapsody first')

    def recompute(self, c, buf):
        """Recompute a cylinder group's counts and summaries from its free-block
        and inode bitmaps, as Apple's fsck (pass5) computes them."""
        frag = self.frag
        ndblk = struct.unpack_from('>i', buf, 20)[0]
        btotoff, boff, iusedoff, freeoff, nextfreeoff, clsumoff, cloff, nclblks = \
            struct.unpack_from('>8i', buf, 84)
        inomap = howmany(self.ipg, 8)
        freemap = howmany(self.cpg * self.spc // self.nspf, 8)
        clmap = howmany(self.cpg * self.spc // (self.nspf << self.fragshift), 8)
        # zero everything fsck regenerates, except the two bitmaps
        buf[btotoff:iusedoff] = bytes(iusedoff - btotoff)
        # fsck builds the maps with bits only for the group's own fragments
        # and inodes; anything set beyond them shows up as a difference
        keep_free = bytearray(buf[freeoff:freeoff + freemap])
        for i in range(ndblk, freemap * 8):
            keep_free[i >> 3] &= ~(1 << (i & 7)) & 0xff
        keep_ino = bytearray(buf[iusedoff:iusedoff + inomap])
        for i in range(self.ipg, inomap * 8):
            keep_ino[i >> 3] &= ~(1 << (i & 7)) & 0xff
        buf[iusedoff:nextfreeoff] = bytes(nextfreeoff - iusedoff)
        buf[iusedoff:iusedoff + inomap] = keep_ino
        buf[freeoff:freeoff + freemap] = keep_free
        full = (1 << frag) - 1
        nbfree = nffree = 0
        frsum = [0] * 8
        btot = {}
        bpos = {}
        clbits = bytearray(clmap)
        fm = keep_free
        for k, i in enumerate(range(0, ndblk, frag)):
            bits = (fm[i >> 3] >> (i & 7)) & full
            if bits == full:
                nbfree += 1
                cy = self.cylno[k]
                btot[cy] = btot.get(cy, 0) + 1
                key = (cy, self.rpos[k])
                bpos[key] = bpos.get(key, 0) + 1
                if self.contigsumsize > 0:
                    clbits[k >> 3] |= 1 << (k & 7)
            elif bits:
                run = 0
                for j in range(frag):
                    if bits & (1 << j):
                        run += 1
                        nffree += 1
                    elif run:
                        frsum[run] += 1
                        run = 0
                if run:
                    frsum[run] += 1
        for cy, v in btot.items():
            struct.pack_into('>i', buf, btotoff + 4 * cy, v)
        for (cy, rp), v in bpos.items():
            struct.pack_into('>h', buf, boff + 2 * (cy * self.nrpos + rp), v)
        if self.contigsumsize > 0:
            buf[cloff:cloff + clmap] = clbits
            sump = [0] * (self.contigsumsize + 1)
            run = 0
            for k in range(nclblks):
                if clbits[k >> 3] & (1 << (k & 7)):
                    run += 1
                elif run:
                    sump[min(run, self.contigsumsize)] += 1
                    run = 0
            if run:
                sump[min(run, self.contigsumsize)] += 1
            for k in range(1, self.contigsumsize + 1):
                struct.pack_into('>i', buf, clsumoff + 4 * k, sump[k])
        nifree = self.ipg - popcount(keep_ino)
        ndir = struct.unpack_from('>i', buf, 24)[0]
        struct.pack_into('>4i', buf, 24, ndir, nbfree, nifree, nffree)
        struct.pack_into('>8i', buf, 52, *frsum)

    def cg_offs(self, c):
        return struct.unpack_from('>8i', self.cg[c], 84)

    def isfree(self, c, i):
        freeoff = self.cg_offs(c)[3]
        return (self.cg[c][freeoff + (i >> 3)] >> (i & 7)) & 1

    def setfree(self, c, i, v):
        freeoff = self.cg_offs(c)[3]
        if v:
            self.cg[c][freeoff + (i >> 3)] |= 1 << (i & 7)
        else:
            self.cg[c][freeoff + (i >> 3)] &= ~(1 << (i & 7)) & 0xff

    def cg_counts(self, c):
        return struct.unpack_from('>4i', self.cg[c], 24)   # ndir, nbfree, nifree, nffree

    # ---- allocation ----
    def take(self, f, n):
        c = f // self.fpg
        for k in range(n):
            i = f - self.cgbase(c) + k
            if not self.isfree(c, i):
                raise Refuse('internal error: allocating a used fragment')
            self.setfree(c, i, 0)
            self.newfrags.add(f + k)
        self.dirtycg.add(c)

    def alloc(self, pref_cg, n):
        order = [(pref_cg + k) % self.ncg for k in range(self.ncg)]
        for c in order:
            f = self.alloc_in_cg(c, n)
            if f is not None:
                return f
        raise Refuse('not enough free space in the file system')

    def alloc_in_cg(self, c, n):
        buf = self.cg[c]
        ndblk = struct.unpack_from('>i', buf, 20)[0]
        freeoff = self.cg_offs(c)[3]
        fm = buf[freeoff:]
        frag, full = self.frag, (1 << self.frag) - 1
        nblk = ndblk // frag
        if n == frag:
            rotor = struct.unpack_from('>i', buf, 40)[0] // frag
            for k in list(range(rotor, nblk)) + list(range(0, rotor)):
                i = k * frag
                if (fm[i >> 3] >> (i & 7)) & full == full:
                    self.take(self.cgbase(c) + i, n)
                    struct.pack_into('>i', buf, 40, i)
                    return self.cgbase(c) + i
            return None
        # fragments: the smallest free run of at least n inside a partly used
        # block (as ffs_alloccg does with cg_frsum), else break a free block
        frotor = struct.unpack_from('>i', buf, 44)[0] // frag
        best = None
        for k in list(range(frotor, nblk)) + list(range(0, frotor)):
            i = k * frag
            bits = (fm[i >> 3] >> (i & 7)) & full
            if bits == full or bits == 0:
                continue
            j = 0
            while j < frag:
                if bits & (1 << j):
                    s = j
                    while j < frag and bits & (1 << j):
                        j += 1
                    run = j - s
                    if run >= n and (best is None or run < best[0]):
                        best = (run, i + s)
                else:
                    j += 1
            if best and best[0] == n:
                break
        if best is None:
            for k in list(range(frotor, nblk)) + list(range(0, frotor)):
                i = k * frag
                if (fm[i >> 3] >> (i & 7)) & full == full:
                    best = (frag, i)
                    break
        if best is None:
            return None
        i = best[1]
        self.take(self.cgbase(c) + i, n)
        struct.pack_into('>i', buf, 44, i - i % frag)
        return self.cgbase(c) + i

    def can_extend(self, f, have, want):
        if (f % self.frag) + want > self.frag:
            return False
        c = f // self.fpg
        return all(self.isfree(c, f - self.cgbase(c) + k) for k in range(have, want))

    def free(self, f, n):
        if f <= 0 or f + n > self.size or (f % self.frag) + n > self.frag:
            raise Refuse('bad block pointer %d (+%d) in a file to be removed' % (f, n))
        self.freefrags.append((f, n))

    def ialloc(self, pref_cg, isdir):
        for k in range(self.ncg):
            c = (pref_cg + k) % self.ncg
            buf = self.cg[c]
            if self.cg_counts(c)[2] <= 0:
                continue
            iusedoff = self.cg_offs(c)[2]
            irotor = struct.unpack_from('>i', buf, 48)[0]
            for i in list(range(irotor, self.ipg)) + list(range(0, irotor)):
                if buf[iusedoff + (i >> 3)] & (1 << (i & 7)):
                    continue
                ino = c * self.ipg + i
                if ino < ROOTINO:
                    continue
                old = self.get_inode(ino)
                if old.mode != 0 or old.size != 0 or any(old.db) or any(old.ib):
                    raise Refuse('inode %d is marked free but is not empty; run fsck first' % ino)
                buf[iusedoff + (i >> 3)] |= 1 << (i & 7)
                self.newinos.add(ino)
                struct.pack_into('>i', buf, 48, i)
                if isdir:
                    self.ndir_delta[c] = self.ndir_delta.get(c, 0) + 1
                self.dirtycg.add(c)
                self.gen += 1
                old.gen = self.gen
                return old
        raise Refuse('no free inodes left in the file system')

    def ifree(self, ino, isdir):
        self.freeinos.append(ino)
        c = ino // self.ipg
        if isdir:
            self.ndir_delta[c] = self.ndir_delta.get(c, 0) - 1
        self.dirtycg.add(c)

    # ---- inodes ----
    def ino_frag(self, ino):
        c = ino // self.ipg
        return self.cgstart(c) + self.iblkno + ((ino % self.ipg) // self.inopb) * self.frag

    def get_inode(self, ino):
        if ino < ROOTINO or ino >= self.ncg * self.ipg:
            raise Refuse('inode number %d out of range' % ino)
        f = self.ino_frag(ino)
        within = (ino % self.inopb) * 128
        fr = f + within // self.fsize
        raw = self.rfrag(fr)[within % self.fsize:within % self.fsize + 128]
        return Inode(ino, raw)

    def put_inode(self, ip):
        f = self.ino_frag(ip.ino)
        within = (ip.ino % self.inopb) * 128
        fr = f + within // self.fsize
        d = bytearray(self.rfrag(fr))
        d[within % self.fsize:within % self.fsize + 128] = ip.pack()
        self.wfrag(fr, d, PH_INODE)

    def clear_inode(self, ip):
        z = Inode(ip.ino, bytes(128))
        self.put_inode(z)

    # ---- block maps ----
    def nfrags_of(self, size, lbn):
        if lbn >= NDADDR or size >= (lbn + 1) * self.bsize:
            return self.frag
        return howmany(size - lbn * self.bsize, self.fsize)

    def indir(self, f):
        return list(struct.unpack('>%di' % self.nindir, self.rfrag(f, self.frag)))

    def bmap(self, ip):
        """[(frag address or 0, nfrags)] for each logical block of the file."""
        nb = howmany(ip.size, self.bsize)
        out = []
        for lbn in range(min(nb, NDADDR)):
            out.append((ip.db[lbn], self.nfrags_of(ip.size, lbn)))
        rest = nb - NDADDR
        if rest > 0:
            if ip.ib[0]:
                out += [(a, self.frag) for a in self.indir(ip.ib[0])[:rest]]
            else:
                out += [(0, self.frag)] * min(rest, self.nindir)
            rest -= self.nindir
        if rest > 0:
            if not ip.ib[1]:
                out += [(0, self.frag)] * rest
            else:
                for p in self.indir(ip.ib[1]):
                    if rest <= 0:
                        break
                    k = min(rest, self.nindir)
                    out += [(a, self.frag) for a in self.indir(p)[:k]] if p else [(0, self.frag)] * k
                    rest -= k
        if rest > 0:
            raise Refuse('inode %d needs a triple indirect block; not handled' % ip.ino)
        return out

    def read_file(self, ip):
        if ip.ftype == IFLNK and ip.size < self.maxsymlinklen and ip.blocks == 0:
            return ip.pack()[40:40 + ip.size]
        out = []
        left = ip.size
        for a, n in self.bmap(ip):
            k = min(left, self.bsize)
            out.append(bytes(k) if a == 0 else self.rfrag(a, n)[:k])
            left -= k
        return b''.join(out)

    def all_blocks(self, ip):
        """Every (frag, n) the inode owns, data and indirect blocks."""
        if ip.ftype == IFLNK and ip.size < self.maxsymlinklen and ip.blocks == 0:
            return []
        if ip.ftype not in (IFREG, IFDIR, IFLNK):
            return []
        out = [(a, n) for a, n in zip(ip.db, [self.nfrags_of(ip.size, k) for k in range(NDADDR)]) if a]

        def walk(f, level):
            out.append((f, self.frag))
            for p in self.indir(f):
                if p:
                    if level == 0:
                        out.append((p, self.frag))
                    else:
                        walk(p, level - 1)
        for lvl in range(NIADDR):
            if ip.ib[lvl]:
                walk(ip.ib[lvl], lvl)
        return out

    def write_file(self, ip, data, cow):
        """Give inode ip the contents data.  Blocks are reused in place unless
        cow; otherwise (or when a block must grow and cannot be extended in
        place) new ones are allocated and the old ones freed."""
        size = len(data)
        nb = howmany(size, self.bsize)
        if nb > NDADDR + self.nindir:
            raise Refuse('a file of %d bytes would need a double indirect block; not handled' % size)
        if ip.ib[1] or ip.ib[2]:
            raise Refuse('inode %d uses double or triple indirect blocks; not handled' % ip.ino)
        old = self.bmap(ip) if (ip.size and ip.ftype in (IFREG, IFDIR)) else []
        if any(a == 0 for a, n in old):
            raise Refuse('inode %d has holes; not handled' % ip.ino)
        pref = ip.ino // self.ipg
        newmap = []
        for lbn in range(nb):
            want = self.nfrags_of(size, lbn)
            chunk = data[lbn * self.bsize:lbn * self.bsize + want * self.fsize]
            chunk = chunk + bytes(want * self.fsize - len(chunk))
            if not cow and lbn < len(old):
                oa, on = old[lbn]
                if on == want or on > want:
                    if on > want:
                        self.free(oa + want, on - want)
                    cur = self.rfrag(oa, want)
                    if cur[:len(data) - lbn * self.bsize] != chunk[:len(data) - lbn * self.bsize]:
                        self.wfrag(oa, chunk, PH_OLD)
                    newmap.append(oa)
                    continue
                if self.can_extend(oa, on, want):
                    self.take(oa + on, want - on)
                    cur = self.rfrag(oa, on)
                    if cur != chunk[:on * self.fsize]:
                        self.wfrag(oa, chunk[:on * self.fsize], PH_OLD)
                    self.wfrag(oa + on, chunk[on * self.fsize:], PH_NEW)
                    newmap.append(oa)
                    continue
                a = self.alloc(oa // self.fpg, want)
                self.free(oa, on)
                self.wfrag(a, chunk, PH_NEW)
                newmap.append(a)
                continue
            if lbn < len(old):
                self.free(*old[lbn])
            a = self.alloc(pref, want)
            self.wfrag(a, chunk, PH_NEW)
            newmap.append(a)
        for lbn in range(nb, len(old)):
            self.free(*old[lbn])
        ib0 = ip.ib[0] if old else 0
        if nb > NDADDR:
            ptrs = newmap[NDADDR:] + [0] * (self.nindir - (nb - NDADDR))
            blk = struct.pack('>%di' % self.nindir, *ptrs)
            if ib0 and not cow:
                if self.rfrag(ib0, self.frag) != blk:
                    self.wfrag(ib0, blk, PH_OLD)
                newib = ib0
            else:
                if ib0:
                    self.free(ib0, self.frag)
                newib = self.alloc(pref, self.frag)
                self.wfrag(newib, blk, PH_NEW)
        else:
            if ib0:
                self.free(ib0, self.frag)
            newib = 0
        ip.db = (newmap[:NDADDR] + [0] * NDADDR)[:NDADDR]
        ip.ib = [newib, 0, 0]
        ip.size = size
        nfr = sum(self.nfrags_of(size, k) for k in range(nb)) + (self.frag if newib else 0)
        ip.blocks = nfr * self.nspf

    # ---- directories ----
    def dir_entries(self, ip):
        data = self.read_file(ip)
        if ip.ftype != IFDIR:
            raise Refuse('inode %d is not a directory' % ip.ino)
        if len(data) % DIRBLKSIZ or not data:
            raise Refuse('directory inode %d: size %d is not a multiple of %d' % (ip.ino, len(data), DIRBLKSIZ))
        ents = []
        for base in range(0, len(data), DIRBLKSIZ):
            o = 0
            while o < DIRBLKSIZ:
                ino, reclen, typ, nlen = struct.unpack_from('>IHBB', data, base + o)
                if reclen < 8 or reclen % 4 or o + reclen > DIRBLKSIZ or \
                   (ino and (8 + nlen + 1 > reclen or typ > 15)) or ino >= self.ncg * self.ipg:
                    raise Refuse('directory inode %d is damaged at offset %d' % (ip.ino, base + o))
                name = bytes(data[base + o + 8:base + o + 8 + nlen])
                ents.append((base + o, ino, reclen, typ, name))
                o += reclen
        return bytearray(data), ents

    def lookup_in(self, dino, name):
        _, ents = self.dir_entries(self.get_inode(dino))
        for off, ino, rl, typ, nm in ents:
            if ino and nm == name:
                return ino
        return 0

    def lookup(self, path):
        ino = ROOTINO
        for comp in [c for c in path.split('/') if c]:
            ip = self.get_inode(ino)
            if ip.ftype != IFDIR:
                raise Refuse('%s: a path component is not a directory' % path)
            ino = self.lookup_in(ino, comp.encode())
            if not ino:
                return 0
        return ino

    @staticmethod
    def dirsiz(nlen):
        return 8 + ((nlen + 1 + 3) & ~3)

    def dir_add(self, dip, name, ino, typ):
        data, ents = self.dir_entries(dip)
        need = self.dirsiz(len(name))
        rec = struct.pack('>IHBB', ino, 0, typ, len(name)) + name
        for off, eino, rl, etyp, nm in ents:
            used = self.dirsiz(len(nm)) if eino else 0
            if rl - used >= need:
                if eino:
                    struct.pack_into('>H', data, off + 4, used)
                    noff, nrl = off + used, rl - used
                else:
                    noff, nrl = off, rl
                data[noff:noff + nrl] = bytes(nrl)
                data[noff:noff + len(rec)] = rec
                struct.pack_into('>H', data, noff + 4, nrl)
                break
        else:
            blk = bytearray(DIRBLKSIZ)
            blk[:len(rec)] = rec
            struct.pack_into('>H', blk, 4, DIRBLKSIZ)
            data += blk
            self.log.append('directory inode %d grows to %d bytes' % (dip.ino, len(data)))
        self.write_file(dip, bytes(data), cow=False)
        dip.mtime = dip.ctime = self.now
        dip.mtimens = dip.ctimens = 0

    def dir_remove(self, dip, name):
        data, ents = self.dir_entries(dip)
        prev = None
        for off, eino, rl, etyp, nm in ents:
            if off % DIRBLKSIZ == 0:
                prev = None
            if eino and nm == name:
                # as ufs_dirremove: the first entry of a directory block is
                # emptied, any other is merged into the entry before it
                if prev is None:
                    struct.pack_into('>I', data, off, 0)
                else:
                    struct.pack_into('>H', data, prev[0] + 4, prev[1] + rl)
                break
            prev = (off, rl)
        else:
            raise Refuse('internal error: %r not in directory %d' % (name, dip.ino))
        self.write_file(dip, bytes(data), cow=False)
        dip.mtime = dip.ctime = self.now
        dip.mtimens = dip.ctimens = 0

    @staticmethod
    def build_dir(entries):
        """entries: [(name bytes, ino, type)] including '.' and '..'."""
        recs = []
        for name, ino, typ in entries:
            recs.append(struct.pack('>IHBB', ino, FS.dirsiz(len(name)), typ, len(name)) +
                        name + bytes(FS.dirsiz(len(name)) - 8 - len(name)))
        out = bytearray()
        cur = bytearray()
        last = None
        for r in recs:
            if len(cur) + len(r) > DIRBLKSIZ:
                struct.pack_into('>H', cur, last, struct.unpack_from('>H', cur, last)[0] + DIRBLKSIZ - len(cur))
                out += cur + bytes(DIRBLKSIZ - len(cur))
                cur = bytearray()
            last = len(cur) + 4
            cur += r
        struct.pack_into('>H', cur, last, struct.unpack_from('>H', cur, last)[0] + DIRBLKSIZ - len(cur))
        out += cur + bytes(DIRBLKSIZ - len(cur))
        return bytes(out)

    # ---- removal ----
    def remove_tree(self, parent, ino, name):
        ip = self.get_inode(ino)
        if ip.ftype == IFDIR:
            _, ents = self.dir_entries(ip)
            for off, cino, rl, typ, nm in ents:
                if cino and nm not in (b'.', b'..'):
                    self.remove_tree(ip, cino, nm)
            for f, n in self.all_blocks(ip):
                self.free(f, n)
            self.clear_inode(ip)
            self.ifree(ino, True)
            parent.nlink -= 1
        else:
            ip.nlink -= 1
            if ip.nlink > 0:
                ip.ctime = self.now
                self.put_inode(ip)
            else:
                for f, n in self.all_blocks(ip):
                    self.free(f, n)
                self.clear_inode(ip)
                self.ifree(ino, False)

    # ---- finishing ----
    def finish(self):
        """Apply the deferred frees, recompute every changed cylinder group,
        update the summary area and the superblock.  Returns the list of
        (byte offset, new bytes, old bytes, phase) to write."""
        for f, n in self.freefrags:
            c = f // self.fpg
            for k in range(n):
                i = f - self.cgbase(c) + k
                if self.isfree(c, i):
                    raise Refuse('internal error: freeing a free fragment %d' % (f + k))
                self.setfree(c, i, 1)
            self.dirtycg.add(c)
        for ino in self.freeinos:
            c, i = ino // self.ipg, ino % self.ipg
            iusedoff = self.cg_offs(c)[2]
            if not self.cg[c][iusedoff + (i >> 3)] & (1 << (i & 7)):
                raise Refuse('internal error: freeing a free inode %d' % ino)
            self.cg[c][iusedoff + (i >> 3)] &= ~(1 << (i & 7)) & 0xff
        tot = [0, 0, 0, 0]
        for c in range(self.ncg):
            buf = self.cg[c]
            if c in self.dirtycg:
                nd = struct.unpack_from('>i', buf, 24)[0] + self.ndir_delta.get(c, 0)
                struct.pack_into('>i', buf, 24, nd)
                self.recompute(c, buf)
                struct.pack_into('>i', buf, 8, self.now)
                self.wfrag(self.cgtod(c), buf, PH_CG)
                self.csum_raw[16 * c:16 * c + 16] = buf[24:40]
            cs = struct.unpack_from('>4i', buf, 24)
            for k in range(4):
                tot[k] += cs[k]
        if self.dirtycg:
            nf = howmany(self.cssize, self.fsize)
            self.wfrag(self.csaddr, bytes(self.csum_raw) + bytes(nf * self.fsize - len(self.csum_raw)), PH_CSUM)
        reserve = self.dsize * self.minfree // 100
        if tot[1] * self.frag + tot[3] - reserve <= 0:
            raise Refuse('not enough free space: the minfree reserve (%d%%) would be used' % self.minfree)
        struct.pack_into('>4i', self.sb, 192, *tot)
        struct.pack_into('>i', self.sb, 32, self.now)
        self.cstotal_new = tot

    def pending(self):
        """Changed fragments as coalesced runs.  Returns (runs, early):
        runs = [(byte offset, new, old, phase)] with every changed fragment
        once, in its final form; early = [(byte offset, bytes)], inode
        fragments in which pre-existing inodes also change: written in the
        new-inode phase with only the new inodes filled in, and again in
        final form (PH_LATE) after the directory blocks."""
        per = []
        early = []
        for fr in sorted(self.overlay):
            new = self.overlay[fr]
            old = self.img.read(self.frag_off(fr), self.fsize)
            if new == old:
                continue
            ph = self.phase[fr]
            if ph == PH_INODE:
                e = bytearray(old)
                late = False
                for slot in range(self.fsize // 128):
                    ino = self.frag_first_ino(fr) + slot
                    a, b = slot * 128, slot * 128 + 128
                    if ino in self.newinos:
                        e[a:b] = new[a:b]
                    elif new[a:b] != old[a:b]:
                        late = True
                if late:
                    ph = PH_LATE
                    if bytes(e) != old:
                        early.append((self.frag_off(fr), bytes(e)))
            per.append((fr, new, old, ph))
        runs = []
        for fr, new, old, ph in per:
            if runs and runs[-1][4] == fr - 1 and runs[-1][3] == ph:
                o, n, od, p, _ = runs[-1]
                runs[-1] = (o, n + new, od + old, p, fr)
            else:
                runs.append((self.frag_off(fr), new, old, ph, fr))
        return [(o, n, od, p) for o, n, od, p, _ in runs], early

    def frag_first_ino(self, fr):
        """First inode number stored in inode-table fragment fr."""
        c = fr // self.fpg
        k = fr - (self.cgstart(c) + self.iblkno)
        if k < 0 or k >= self.ipg // self.inopb * self.frag:
            raise Refuse('internal error: fragment %d is not in an inode table' % fr)
        return c * self.ipg + k * (self.fsize // 128)


# ------------------------------------------------------------- bundles -----

class Bundle:
    """A driver bundle read from a tar: NAME.config/..."""

    def __init__(self, path):
        self.path = path
        try:
            tf = tarfile.open(path, 'r:*')
        except (OSError, tarfile.TarError) as e:
            raise Refuse('%s: not a readable tar file (%s)' % (path, e))
        self.dirs = set()
        self.files = {}
        self.mtime = {}
        top = set()
        with tf:
            for m in tf.getmembers():
                name = m.name
                while name.startswith('./'):
                    name = name[2:]
                name = name.rstrip('/')
                if not name or name == '.':
                    continue
                parts = name.split('/')
                if name.startswith('/') or any(p in ('', '.', '..') for p in parts):
                    raise Refuse('%s: unexpected member name %r' % (path, m.name))
                for p in parts:
                    if len(p.encode()) > MAXNAMLEN or not re.fullmatch(r'[\x21-\x7e][\x20-\x7e]*', p) or '/' in p:
                        raise Refuse('%s: unsupported file name %r' % (path, p))
                top.add(parts[0])
                if m.isdir():
                    self.dirs.add(name)
                elif m.isreg():
                    if name in self.files:
                        raise Refuse('%s: %s appears twice' % (path, name))
                    self.files[name] = tf.extractfile(m).read()
                else:
                    raise Refuse('%s: %s is not a plain file or directory (links and special '
                                 'files are not handled)' % (path, m.name))
                self.mtime[name] = int(m.mtime)
                for k in range(1, len(parts)):
                    self.dirs.add('/'.join(parts[:k]))
        if len(top) != 1:
            raise Refuse('%s: expected exactly one top-level NAME.config directory, found %s'
                         % (path, ', '.join(sorted(top)) or 'nothing'))
        self.top = top.pop()
        m = re.fullmatch(r'([A-Za-z0-9_][A-Za-z0-9_.+-]*)\.config', self.top)
        if not m or self.top not in self.dirs:
            raise Refuse('%s: the top-level entry %r is not a NAME.config directory' % (path, self.top))
        self.name = m.group(1)
        for need in ('Default.table', self.name + '_reloc'):
            if self.top + '/' + need not in self.files:
                raise Refuse('%s: %s/%s is missing; this does not look like a loadable driver bundle'
                             % (path, self.top, need))
        for f in self.files:
            if f in self.dirs:
                raise Refuse('%s: %s is both a file and a directory' % (path, f))

    @classmethod
    def table_only(cls, name, table, origin):
        """A bundle with only NAME.config/Default.table (no NAME_reloc): a
        table that adds matching ids to a driver built into the kernel."""
        b = cls.__new__(cls)
        b.path = origin
        b.name = name
        b.top = name + '.config'
        b.dirs = {b.top}
        b.files = {b.top + '/Default.table': table}
        now = int(time.time())
        b.mtime = {b.top: now, b.top + '/Default.table': now}
        return b

    def children(self, d):
        out = []
        for x in sorted(self.dirs | set(self.files)):
            if x.rsplit('/', 1)[0] == d and '/' in x:
                out.append(x)
        return out


# ---------------------------------------------------------- operations -----

DIR_MODE, FILE_MODE = IFDIR | 0o555, IFREG | 0o444


def installed_matches(fs, ino, bundle, rel):
    """True if the installed tree at ino equals the bundle's tree rel
    (names, types, contents, modes 555/444, owner root/wheel)."""
    ip = fs.get_inode(ino)
    if ip.uid or ip.gid:
        return False
    if rel in bundle.files:
        return ip.mode == FILE_MODE and fs.read_file(ip) == bundle.files[rel]
    if ip.mode != DIR_MODE:
        return False
    _, ents = fs.dir_entries(ip)
    names = {nm.decode('latin-1'): ci for off, ci, rl, t, nm in ents if ci and nm not in (b'.', b'..')}
    want = {c.rsplit('/', 1)[1]: c for c in bundle.children(rel)}
    if set(names) != set(want):
        return False
    return all(installed_matches(fs, names[n], bundle, want[n]) for n in want)


def create_tree(fs, parent_ip, bundle, rel, cginode):
    """Create the bundle subtree rel under parent_ip; returns the new inode."""
    isdir = rel in bundle.dirs
    ip = fs.ialloc(cginode, isdir)
    mt = bundle.mtime.get(rel, fs.now)
    ip.uid = ip.gid = ip.ouid = ip.ogid = 0
    ip.atime = ip.mtime = mt
    ip.ctime = fs.now
    ip.atimens = ip.mtimens = ip.ctimens = 0
    ip.flags = 0
    ip.spare = bytes(8)
    if isdir:
        ip.mode = DIR_MODE
        ip.nlink = 2
        ents = [(b'.', ip.ino, DT_DIR), (b'..', parent_ip.ino, DT_DIR)]
        ip.size = 0
        ip.db, ip.ib = [0] * NDADDR, [0] * NIADDR
        for c in bundle.children(rel):
            child = create_tree(fs, ip, bundle, c, ip.ino // fs.ipg)
            ents.append((c.rsplit('/', 1)[1].encode(), child.ino,
                         DT_DIR if c in bundle.dirs else DT_REG))
        fs.write_file(ip, FS.build_dir(ents), cow=True)
        parent_ip.nlink += 1
    else:
        ip.mode = FILE_MODE
        ip.nlink = 1
        ip.size = 0
        ip.db, ip.ib = [0] * NDADDR, [0] * NIADDR
        fs.write_file(ip, bundle.files[rel], cow=True)
    fs.put_inode(ip)
    fs.log.append('  %s %-48s inode %-8d %7d bytes  %s' % (
        'dir ' if isdir else 'file', DRIVERS + '/' + rel, ip.ino, ip.size,
        ' '.join('%d+%d' % (a, fs.nfrags_of(ip.size, k)) for k, a in enumerate(ip.db) if a) +
        (' ind %d' % ip.ib[0] if ip.ib[0] else '')))
    return ip


def read_startup(fs):
    ino = fs.lookup(STARTUP)
    if not ino:
        raise Refuse('%s not found in the image' % STARTUP)
    ip = fs.get_inode(ino)
    if ip.ftype != IFREG:
        raise Refuse('%s is not a regular file' % STARTUP)
    return ip, fs.read_file(ip)


def startup_add(text, names):
    lines = text.split(b'\n')
    added = []
    for n in names:
        if any(l.endswith(b'D=' + n.encode()) for l in lines):
            continue
        idx = [k for k, l in enumerate(lines) if l == ANCHOR.encode()]
        if len(idx) != 1:
            raise Refuse('%s: expected exactly one line %r, found %d; add the driverLoader line '
                         'by hand or use --no-boot-line' % (STARTUP, ANCHOR, len(idx)))
        lines.insert(idx[0] + 1, b'    driverLoader D=' + n.encode())
        added.append(n)
    return b'\n'.join(lines), added


def startup_remove(text, name):
    lines = text.split(b'\n')
    pat = re.compile(rb'^\s*driverLoader\s+D=' + re.escape(name.encode()) + rb'\s*$')
    keep = [l for l in lines if not pat.match(l)]
    return b'\n'.join(keep), len(lines) - len(keep)


def startup_comment_out(text, name):
    """'    driverLoader D=NAME' -> '#   driverLoader D=NAME' (same length, as
    guest/prepare-mac99.sh does for Floppy).  Returns (text, changed, already)."""
    lines = text.split(b'\n')
    want = b'    driverLoader D=' + name.encode()
    pat = re.compile(rb'^' + re.escape(want) + rb'(\s.*)?$')
    done = re.compile(rb'^#\s*driverLoader\s+D=' + re.escape(name.encode()) + rb'(\s.*)?$')
    changed = already = 0
    for k, l in enumerate(lines):
        if pat.match(l):
            lines[k] = b'#   ' + l[4:]
            changed += 1
        elif done.match(l):
            already += 1
    return b'\n'.join(lines), changed, already


DEC_STOCK = DRIVERS + '/DEC21x4Ethernet.config/Default.table'


def dec21143_bundle(fs):
    """DEC21143Q.config from the image's own DEC21x4Ethernet table, as
    guest/install-dec21143.sh makes it: "Server Name" removed (the DEC21x4
    class is built into the kernel), "pci1011,19" (QEMU's tulip) put first
    in "Matching"."""
    ino = fs.lookup(DEC_STOCK)
    if not ino:
        raise Refuse('--dec21143: %s not found in the image' % DEC_STOCK)
    ip = fs.get_inode(ino)
    if ip.ftype != IFREG:
        raise Refuse('--dec21143: %s is not a regular file' % DEC_STOCK)
    out = []
    for l in fs.read_file(ip).split(b'\n'):     # per line, first match, like sed
        l = l.replace(b'"Server Name" = "DEC21x4Ethernet";', b'', 1)
        l = l.replace(b'"Matching" = "', b'"Matching" = "pci1011,19 ', 1)
        out.append(l)
    table = b'\n'.join(out)
    if b'pci1011,19' not in table:
        raise Refuse('--dec21143: no "Matching" line found in %s' % DEC_STOCK)
    return Bundle.table_only('DEC21143Q', table, 'the image\'s ' + DEC_STOCK)


def describe(fs):
    print('image: %s (%d bytes%s)' % (fs.img.path, fs.img.size, ', block device' if fs.img.isdev else ''))
    print('Rhapsody UFS at byte %d: %d-byte blocks, %d-byte fragments, %d cylinder groups, '
          '%d free blocks + %d free fragments, %d free inodes; marked clean'
          % (fs.base, fs.bsize, fs.fsize, fs.ncg, fs.cstotal[1], fs.cstotal[3], fs.cstotal[2]))


def do_list(fs):
    describe(fs)
    dino = fs.lookup(DRIVERS)
    if not dino:
        raise Refuse('%s not found' % DRIVERS)
    _, ents = fs.dir_entries(fs.get_inode(dino))
    print('bundles in %s (* = loadable: has NAME_reloc):' % DRIVERS)
    for off, ino, rl, t, nm in sorted(ents, key=lambda e: e[4]):
        n = nm.decode('latin-1')
        if not ino or not n.endswith('.config'):
            continue
        base = n[:-7]
        ip = fs.get_inode(ino)
        reloc = ip.ftype == IFDIR and fs.lookup_in(ino, (base + '_reloc').encode())
        print('  %s %s' % ('*' if reloc else ' ', n))
    ip, text = read_startup(fs)
    print('driverLoader lines in %s:' % STARTUP)
    for k, l in enumerate(text.split(b'\n'), 1):
        if b'driverLoader' in l:
            print('  %3d: %s' % (k, l.decode('latin-1')))


def plan(fs, bundles, removes, boot_line, comment_out=()):
    """Make every change in memory.  Returns a list of human-readable actions."""
    actions = []
    dino = fs.lookup(DRIVERS)
    if not dino:
        raise Refuse('%s not found in the image' % DRIVERS)
    dip = fs.get_inode(dino)
    if dip.ftype != IFDIR:
        raise Refuse('%s is not a directory' % DRIVERS)
    sip, text = read_startup(fs)
    newtext = text
    dir_changed = False
    for name in removes:
        cino = fs.lookup_in(dino, (name + '.config').encode())
        if cino:
            fs.remove_tree(dip, cino, (name + '.config').encode())
            fs.dir_remove(dip, (name + '.config').encode())
            dir_changed = True
            actions.append('remove %s/%s.config (inode %d)' % (DRIVERS, name, cino))
        newtext, k = startup_remove(newtext, name)
        if k:
            actions.append('remove %d driverLoader D=%s line(s) from %s' % (k, name, STARTUP))
        if not cino and not k:
            actions.append('%s: not installed and no boot line; nothing to remove' % name)
    for b in bundles:
        cname = (b.name + '.config').encode()
        cino = fs.lookup_in(dino, cname)
        if cino and installed_matches(fs, cino, b, b.top):
            actions.append('%s/%s is already installed and identical; left alone' % (DRIVERS, b.top))
            continue
        if cino:
            fs.remove_tree(dip, cino, cname)
            fs.dir_remove(dip, cname)
            actions.append('replace %s/%s (old inode %d removed)' % (DRIVERS, b.top, cino))
        else:
            actions.append('install %s/%s from %s' % (DRIVERS, b.top, b.path))
        n0 = len(fs.log)
        nip = create_tree(fs, dip, b, b.top, dino // fs.ipg)
        fs.dir_add(dip, cname, nip.ino, DT_DIR)
        dir_changed = True
        actions.extend(fs.log[n0:])
        del fs.log[n0:]
    if boot_line:
        newtext, added = startup_add(newtext, [b.name for b in bundles])
        for n in added:
            actions.append('add "    driverLoader D=%s" after the SCSIServer line of %s' % (n, STARTUP))
        for b in bundles:
            if b.name not in added:
                ls = [l for l in newtext.split(b'\n') if l.endswith(b'D=' + b.name.encode())]
                actions.append('%s already has a line for %s: %s' % (STARTUP, b.name, ls[0].decode('latin-1').strip()))
    for name in comment_out:
        newtext, k, already = startup_comment_out(newtext, name)
        if k:
            actions.append('comment out %d "    driverLoader D=%s" line(s) in %s' % (k, name, STARTUP))
        elif already:
            actions.append('%s: the driverLoader D=%s line is already commented out' % (STARTUP, name))
        else:
            actions.append('%s: no driverLoader D=%s line; nothing to comment out' % (STARTUP, name))
    if newtext != text:
        fs.write_file(sip, newtext, cow=True)     # new blocks, then the inode switches over
        sip.mtime = sip.ctime = fs.now
        sip.mtimens = sip.ctimens = 0
        fs.put_inode(sip)
    if dir_changed:
        fs.put_inode(dip)
    actions.extend(fs.log)
    return actions, newtext != text or dir_changed


# ----------------------------------------------------------- commit/undo ---

def default_undo_path(img_path, isdev):
    stamp = time.strftime('%Y%m%d-%H%M%S')
    if isdev:
        return os.path.join(os.getcwd(), '%s.rhap-add-drivers-%s.undo' % (os.path.basename(img_path), stamp))
    return '%s.rhap-add-drivers-%s.undo' % (img_path, stamp)


def write_undo(path, fs, runs):
    regions = []
    payload = bytearray()
    sb_off = fs.base + SBOFF
    allruns = [(sb_off, bytes(fs.sb), fs.sb_orig)] + [(o, n, od) for o, n, od, p in runs]
    for o, n, od in allruns:
        regions.append([o, len(od), hashlib.sha256(od).hexdigest(), hashlib.sha256(n).hexdigest()])
        payload += od
    head = dict(tool='rhap-add-drivers.py', version=VERSION, image_size=fs.img.size,
                fs_base=fs.base, superblock=sb_off, created=time.strftime('%Y-%m-%d %H:%M:%S'),
                regions=regions, payload_sha256=hashlib.sha256(payload).hexdigest())
    try:
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644)
    except OSError as e:
        raise Refuse('cannot create the undo file %s: %s' % (path, e.strerror))
    with os.fdopen(fd, 'wb') as f:
        f.write(UNDO_MAGIC)
        f.write(json.dumps(head).encode() + b'\n')
        f.write(zlib.compress(bytes(payload), 9))
        f.flush()
        os.fsync(f.fileno())
    d = os.open(os.path.dirname(os.path.abspath(path)), os.O_RDONLY)
    try:
        os.fsync(d)
    finally:
        os.close(d)


def commit(fs, runs, early):
    """Write order: (0) superblock marked not clean; (1) cylinder groups;
    (2) newly allocated data, indirect and directory blocks; (3) new inodes;
    (4) existing directory blocks (entries added or removed); (5) existing
    inodes (parent directory link count and size, the startup file switched
    to its new blocks, removed inodes cleared); (6) summary area; (7)
    superblock with the new totals, marked clean.  Each step is flushed to
    the disk before the next starts.  Blocks freed in a run are never reused
    in the same run."""
    img = fs.img
    sb_off = fs.base + SBOFF
    dirty = bytearray(fs.sb_orig)
    dirty[209] = 0
    old_sigint = signal.signal(signal.SIGINT, signal.SIG_IGN)
    try:
        img.write(sb_off, bytes(dirty))
        img.sync()
        for ph in (PH_CG, PH_NEW, PH_INODE, PH_OLD, PH_LATE, PH_CSUM):
            if ph == PH_INODE:
                for o, n in early:
                    img.write(o, n)
            for o, n, od, p in runs:
                if p == ph:
                    img.write(o, n)
            img.sync()
        final = bytearray(fs.sb)
        final[209] = 1
        img.write(sb_off, bytes(final))
        img.sync()
    finally:
        signal.signal(signal.SIGINT, old_sigint)
    bad = [o for o, n, od, p in runs if img.read(o, len(n)) != n]
    if img.read(sb_off, len(fs.sb)) != bytes(fs.sb):
        bad.append(sb_off)
    if bad:
        raise Refuse('read-back after writing differs at byte(s) %s; restore with --undo' % bad[:5])


def do_undo(img, path, force):
    try:
        with open(path, 'rb') as f:
            if f.read(len(UNDO_MAGIC)) != UNDO_MAGIC:
                raise Refuse('%s is not an undo file of this tool' % path)
            head = json.loads(f.readline())
            payload = zlib.decompress(f.read())
    except (OSError, ValueError, zlib.error) as e:
        raise Refuse('%s: unreadable undo file (%s)' % (path, e))
    if hashlib.sha256(payload).hexdigest() != head['payload_sha256']:
        raise Refuse('%s: the undo file is damaged (checksum)' % path)
    if head['image_size'] != img.size:
        raise Refuse('the image is %d bytes but the undo file was made for one of %d bytes'
                     % (img.size, head['image_size']))
    regs = []
    pos = 0
    for o, ln, hold, hnew in head['regions']:
        regs.append((o, payload[pos:pos + ln], hold, hnew))
        pos += ln
    state = []
    for o, old, hold, hnew in regs:
        cur = hashlib.sha256(img.read(o, len(old))).hexdigest()
        state.append('new' if cur == hnew else 'old' if cur == hold else 'other')
    if all(s == 'old' for s in state):
        print('the image already holds the saved contents; nothing to do')
        return
    if 'other' in state and not force:
        n = state.count('other')
        raise Refuse('%d of the %d saved regions were changed after the tool wrote them (was the image '
                     'booted or modified since?); restoring would mix old and new data. '
                     'Use --force to restore anyway.' % (n, len(regs)))
    sb = head['superblock']
    sbreg = [r for r in regs if r[0] == sb]
    if len(sbreg) != 1:
        raise Refuse('%s: the undo file has no superblock region' % path)
    old_sigint = signal.signal(signal.SIGINT, signal.SIG_IGN)
    try:
        cur_sb = bytearray(img.read(sb, len(sbreg[0][1])))
        cur_sb[209] = 0                  # marked not clean while restoring
        img.write(sb, bytes(cur_sb))
        img.sync()
        for o, old, hold, hnew in regs:
            if o != sb:
                img.write(o, old)
        img.sync()
        for o, old, hold, hnew in regs:
            if o == sb:
                img.write(o, old)
        img.sync()
    finally:
        signal.signal(signal.SIGINT, old_sigint)
    for o, old, hold, hnew in regs:
        if img.read(o, len(old)) != old:
            raise Refuse('read-back after restoring differs at byte %d' % o)
    print('restored %d regions (%d bytes) from %s; every restored region reads back identical to '
          'the saved contents' % (len(regs), len(payload), path))


# ----------------------------------------------------------------- main ----

def main(argv=None):
    ap = argparse.ArgumentParser(
        description='Install loadable driver bundles into a Rhapsody 5.6 (Mac OS X Server 1.2v3) '
                    'raw disk image without booting it. Dry run unless --write is given.')
    ap.add_argument('image', help='raw disk image or block device (not qcow2)')
    ap.add_argument('bundles', nargs='*', help='driver bundle tar files (NAME.config/...)')
    ap.add_argument('--write', action='store_true', help='apply the changes (default: only show the plan)')
    ap.add_argument('--remove', action='append', default=[], metavar='NAME',
                    help='remove /private/Drivers/ppc/NAME.config and its driverLoader line')
    ap.add_argument('--comment-out', action='append', default=[], metavar='NAME',
                    help='comment out the "    driverLoader D=NAME" line of 0700_Devices (the bundle '
                    'stays); for -M mac99: --comment-out Floppy')
    ap.add_argument('--dec21143', action='store_true',
                    help='also install DEC21143Q.config, made from the image\'s own DEC21x4Ethernet table '
                    'with QEMU\'s tulip id added (as guest/install-dec21143.sh does), and its line')
    ap.add_argument('--list', action='store_true', help='list installed bundles and driverLoader lines')
    ap.add_argument('--undo', metavar='UNDOFILE', help='restore the blocks saved in UNDOFILE')
    ap.add_argument('--undo-file', metavar='PATH', help='where to save the undo file '
                    '(default: next to the image, IMAGE.rhap-add-drivers-DATE.undo)')
    ap.add_argument('--no-boot-line', action='store_true',
                    help='install the files only; do not touch 0700_Devices')
    ap.add_argument('--force', action='store_true', help='with --undo: restore even if the '
                    'regions were changed since')
    ap.add_argument('--version', action='version', version='%(prog)s ' + VERSION)
    a = ap.parse_args(argv)
    try:
        if a.undo:
            if a.bundles or a.remove or a.list or a.comment_out or a.dec21143:
                raise Refuse('--undo cannot be combined with bundles, --remove, --comment-out, '
                             '--dec21143 or --list')
            img = Image(a.image, write=True)
            do_undo(img, a.undo, a.force)
            return 0
        if a.list:
            if a.bundles or a.remove or a.write or a.comment_out or a.dec21143:
                raise Refuse('--list cannot be combined with other actions')
            do_list(FS(Image(a.image, write=False)))
            return 0
        if not a.bundles and not a.remove and not a.comment_out and not a.dec21143:
            raise Refuse('nothing to do: give bundle tar files, --remove NAME, --comment-out NAME, '
                         '--dec21143, --list or --undo')
        bundles = [Bundle(p) for p in a.bundles]
        names = [b.name for b in bundles] + (['DEC21143Q'] if a.dec21143 else [])
        if len(set(names)) != len(names):
            raise Refuse('the same bundle name is given twice')
        if set(names) & set(a.remove):
            raise Refuse('a bundle cannot be installed and removed in the same run')
        if a.no_boot_line and a.comment_out:
            raise Refuse('--comment-out changes 0700_Devices; it cannot be combined with --no-boot-line')
        for n in a.comment_out:
            if not re.fullmatch(r'[A-Za-z0-9_][A-Za-z0-9_.+-]*', n):
                raise Refuse('--comment-out: %r is not a driver name' % n)
        for n in a.remove:
            if not re.fullmatch(r'[A-Za-z0-9_][A-Za-z0-9_.+-]*', n):
                raise Refuse('--remove: %r is not a bundle name (give NAME, not NAME.config)' % n)
        img = Image(a.image, write=a.write)
        fs = FS(img)
        describe(fs)
        if a.dec21143:
            bundles.append(dec21143_bundle(fs))
        actions, changed = plan(fs, bundles, a.remove, not a.no_boot_line, a.comment_out)
        for x in actions:
            print(x)
        if not changed:
            print('nothing to change; the image was not written')
            return 0
        fs.finish()
        runs, early = fs.pending()
        nbytes = sum(len(n) for o, n, od, p in runs) + len(fs.sb)
        print('free after: %d blocks + %d fragments, %d inodes (before: %d + %d, %d)' % (
            fs.cstotal_new[1], fs.cstotal_new[3], fs.cstotal_new[2],
            fs.cstotal[1], fs.cstotal[3], fs.cstotal[2]))
        print('%d regions, %d bytes to write (%s)' % (len(runs) + 1, nbytes, ', '.join(
            '%s: %d' % (PHASE_NAMES[ph].split(' (')[0], sum(len(n) for o, n, od, p in runs if p == ph))
            for ph in sorted(PHASE_NAMES) if any(p == ph for o, n, od, p in runs))))
        if not a.write:
            print('dry run: nothing written. Run again with --write to apply.')
            return 0
        undo = a.undo_file or default_undo_path(a.image, img.isdev)
        write_undo(undo, fs, runs)
        print('undo file: %s' % undo)
        commit(fs, runs, early)
        print('written and read back. To restore the image: %s %s --undo %s'
              % (os.path.basename(sys.argv[0]), a.image, undo))
        return 0
    except Refuse as e:
        print('%s: refused: %s' % (os.path.basename(sys.argv[0]), e), file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
