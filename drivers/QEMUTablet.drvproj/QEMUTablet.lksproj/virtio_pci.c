/*
 * virtio_pci.c - minimal virtio 1.0 modern PCI transport (see virtio_pci.h).
 * Plain C; no device-type knowledge.  Polled operation only.
 */
#include "virtio_pci.h"

/* kernel exports (declared by hand: the 1.0 developer headers either lack
 * them or declare them in Objective-C-only headers) */
extern int  kmem_alloc_pageable(void *map, unsigned int *addr, unsigned int size);
extern unsigned int pmap_map_bd(unsigned int va, unsigned int spa, unsigned int epa, unsigned int prot);
#define VM_PROT_RW 3
extern void *IOVmTaskSelf(void);
extern int  IOPhysicalFromVirtual(void *task, unsigned int va, unsigned int *pa);
extern void *kernel_map;
extern int  kmem_alloc_wired(void *map, unsigned int *addr, unsigned int size);
extern unsigned int page_size;
extern void bzero(void *p, unsigned int n);
extern void IOSleep(unsigned ms);

#define PCI_CAP_VNDR      0x09
#define VP_CAP_COMMON     1
#define VP_CAP_NOTIFY     2
#define VP_CAP_ISR        3
#define VP_CAP_DEVICE     4

#define C_DFSEL   0x00
#define C_DF      0x04
#define C_GFSEL   0x08
#define C_GF      0x0c
#define C_NUMQ    0x12
#define C_STATUS  0x14
#define C_QSEL    0x16
#define C_QSIZE   0x18
#define C_QENABLE 0x1c
#define C_QNOFF   0x1e
#define C_QDESC   0x20
#define C_QAVAIL  0x28
#define C_QUSED   0x30

#define LOG(x) do { if (d->log) d->log x; } while (0)

int vp_alloc_page(vp_u32 *va, vp_u32 *pa)
{
    unsigned int v = 0, p = 0;
    if (kmem_alloc_wired(kernel_map, &v, page_size) != 0 || v == 0)
        return 0;
    if (IOPhysicalFromVirtual(IOVmTaskSelf(), v, &p) != 0 || p == 0)
        return 0;
    bzero((void *)v, page_size);
    *va = v; *pa = p;
    return 1;
}

static vp_u32 cfg(vp_dev *d, vp_u32 off)
{
    vp_u32 v = 0xffffffff;
    d->cfgRead(d->ctx, off, &v);
    return v;
}

int vp_attach(vp_dev *d)
{
    vp_u32 id, cmd, p, dw0, dw1, off, len, i, guard;
    vp_u32 capBar[5], capOff[5], capLen[5], need[6];
    int have[5];

    for (i = 0; i < 5; i++) have[i] = 0;
    for (i = 0; i < 6; i++) { need[i] = 0; d->barPhys[i] = 0; d->barVirt[i] = 0; d->barLen[i] = 0; }

    id = cfg(d, 0x00);
    d->vendor = id & 0xffff; d->device = id >> 16;
    if (d->vendor != 0x1af4) {
        LOG(("%sconfig word 0 = %08x: not a virtio vendor id; declining\n", d->prefix, id));
        return 0;
    }
    /* virtio device type (spec 4.1.2): modern ids are 0x1040 + type;
     * transitional ids 0x1000..0x103f are mapped by table.  Transitional
     * devices also carry the modern capabilities, which is all we use. */
    if (d->device >= 0x1040 && d->device <= 0x107f)
        d->type = d->device - 0x1040;
    else switch (d->device) {
        case 0x1000: d->type = 1; break;        /* network */
        case 0x1001: d->type = 2; break;        /* block */
        case 0x1002: d->type = 5; break;        /* balloon */
        case 0x1003: d->type = 3; break;        /* console */
        case 0x1004: d->type = 8; break;        /* SCSI */
        case 0x1005: d->type = 4; break;        /* entropy */
        case 0x1009: d->type = 9; break;        /* 9P */
        default:
            LOG(("%sdevice id %04x is not a virtio device id\n", d->prefix, d->device));
            return 0;
    }
    cmd = cfg(d, 0x04);
    if (!(cmd & (0x10 << 16))) {
        LOG(("%sno PCI capability list (status %04x)\n", d->prefix, cmd >> 16));
        return 0;
    }

    /* BARs (memory only; a 64-bit BAR must sit below 4 GB) */
    for (i = 0; i < 6; i++) {
        vp_u32 b = cfg(d, 0x10 + 4 * i);
        if (b & 1) continue;                    /* I/O BAR */
        if (((b >> 1) & 3) == 2) {              /* 64-bit */
            vp_u32 hi = (i < 5) ? cfg(d, 0x10 + 4 * (i + 1)) : 1;
            if (hi == 0) d->barPhys[i] = b & ~0xf;
            i++;
            continue;
        }
        d->barPhys[i] = b & ~0xf;
    }

    /* capability walk (spec 4.1.4) */
    p = cfg(d, 0x34) & 0xfc;
    for (guard = 0; p && guard < 48; guard++) {
        dw0 = cfg(d, p);
        if ((dw0 & 0xff) == PCI_CAP_VNDR) {
            vp_u32 type = (dw0 >> 24) & 0xff;
            dw1 = cfg(d, p + 4);
            off = cfg(d, p + 8);
            len = cfg(d, p + 12);
            if (type >= 1 && type <= 4 && !have[type] && (dw1 & 0xff) < 6) {
                have[type] = 1;
                capBar[type] = dw1 & 0xff; capOff[type] = off; capLen[type] = len;
                if (type == VP_CAP_NOTIFY)
                    d->notifyMult = cfg(d, p + 16);
                if (off + len > need[dw1 & 0xff]) need[dw1 & 0xff] = off + len;
            }
        }
        p = (dw0 >> 8) & 0xfc;
    }
    if (!have[VP_CAP_COMMON] || !have[VP_CAP_NOTIFY] || !have[VP_CAP_ISR]) {
        LOG(("%smissing virtio capabilities (common %d notify %d isr %d device %d)\n",
             d->prefix, have[1], have[2], have[3], have[4]));
        return 0;
    }

    /* map what the capabilities need, page granular */
    for (i = 0; i < 6; i++) {
        unsigned va = 0;
        vp_u32 l;
        if (need[i] == 0) continue;
        if (d->barPhys[i] == 0) {
            LOG(("%sBAR%d needed by a capability is unassigned or above 4 GB\n", d->prefix, i));
            return 0;
        }
        l = (need[i] + page_size - 1) & ~(page_size - 1);
        /* NB: IOMapPhysicalIntoIOTask() is no good here: it maps into the
         * IOTask's map, and a probe running in the kernel map then sees
         * zero-filled anonymous memory (verified: registers "read back"
         * whatever was written and nothing else).  Reserve kernel VA and
         * enter cache-inhibited translations like the kernel's own device
         * probes do. */
        if (kmem_alloc_pageable(kernel_map, &va, l) != 0 || va == 0) {
            LOG(("%scannot map BAR%d (%08x, %x bytes)\n", d->prefix, i, d->barPhys[i], l));
            return 0;
        }
        pmap_map_bd(va, d->barPhys[i], d->barPhys[i] + l, VM_PROT_RW);
        d->barVirt[i] = va; d->barLen[i] = l;
    }
    d->common = d->barVirt[capBar[1]] + capOff[1];
    d->notify = d->barVirt[capBar[2]] + capOff[2];
    d->isr    = d->barVirt[capBar[3]] + capOff[3];
    if (have[VP_CAP_DEVICE]) {
        d->devcfg = d->barVirt[capBar[4]] + capOff[4];
        d->devcfgLen = capLen[4];
    } else { d->devcfg = 0; d->devcfgLen = 0; }

    /* memory space + bus master on, INTx off (bit 10) */
    cmd = (cmd & 0xffff) | 0x0002 | 0x0004 | 0x0400;
    d->cfgWrite(d->ctx, 0x04, cmd);

    LOG(("%svirtio %04x:%04x common@%08x notify@%08x (x%d) isr@%08x dev@%08x (%d bytes)\n",
         d->prefix, d->vendor, d->device, d->barPhys[capBar[1]] + capOff[1],
         d->barPhys[capBar[2]] + capOff[2], d->notifyMult,
         d->barPhys[capBar[3]] + capOff[3],
         have[4] ? d->barPhys[capBar[4]] + capOff[4] : 0, d->devcfgLen));
    return 1;
}

void vp_set_status(vp_dev *d, vp_u32 s) { vp_wr8(d->common + C_STATUS, s); }
vp_u32 vp_get_status(vp_dev *d) { return vp_rd8(d->common + C_STATUS); }

void vp_reset(vp_dev *d)
{
    int i;
    vp_set_status(d, 0);
    for (i = 0; i < 100 && vp_get_status(d) != 0; i++)
        IOSleep(1);
}

int vp_negotiate(vp_dev *d, vp_u32 wantLow, vp_u32 *gotLow)
{
    vp_u32 lo, hi;
    vp_wr32(d->common + C_DFSEL, 0); lo = vp_rd32(d->common + C_DF);
    vp_wr32(d->common + C_DFSEL, 1); hi = vp_rd32(d->common + C_DF);
    if (!(hi & 1)) {
        LOG(("%sdevice does not offer VIRTIO_F_VERSION_1 (features %08x:%08x)\n", d->prefix, hi, lo));
        return 0;
    }
    vp_wr32(d->common + C_GFSEL, 0); vp_wr32(d->common + C_GF, lo & wantLow);
    vp_wr32(d->common + C_GFSEL, 1); vp_wr32(d->common + C_GF, 1);
    vp_set_status(d, vp_get_status(d) | VP_S_FEATURES_OK);
    if (!(vp_get_status(d) & VP_S_FEATURES_OK)) {
        LOG(("%sdevice refused our feature set\n", d->prefix));
        return 0;
    }
    if (gotLow) *gotLow = lo & wantLow;
    return 1;
}

vp_u32 vp_cfg8(vp_dev *d, vp_u32 off) { return vp_rd8(d->devcfg + off); }
void   vp_cfg8w(vp_dev *d, vp_u32 off, vp_u32 v) { vp_wr8(d->devcfg + off, v); }
vp_u32 vp_cfg32(vp_dev *d, vp_u32 off) { return vp_rd32(d->devcfg + off); }

int vq_setup(vp_dev *d, vp_queue *q, int index, int want)
{
    vp_u32 max, size, availOff, usedOff, noff;

    q->dev = d; q->index = index;
    vp_wr16(d->common + C_QSEL, index);
    max = vp_rd16(d->common + C_QSIZE);
    if (max == 0) {
        LOG(("%squeue %d does not exist\n", d->prefix, index));
        return 0;
    }
    size = want;
    if (size > 128) size = 128;                 /* everything must fit in one page */
    while (size > max) size >>= 1;
    if (size < 2) return 0;
    availOff = 16 * size;
    usedOff = (availOff + 6 + 2 * size + 3) & ~3;
    if (usedOff + 6 + 8 * size > page_size) return 0;
    if (!vp_alloc_page(&q->va, &q->pa)) {
        LOG(("%sno wired page for queue %d\n", d->prefix, index));
        return 0;
    }
    q->size = size;
    q->desc = q->va; q->avail = q->va + availOff; q->used = q->va + usedOff;
    q->availIdx = 0; q->lastUsed = 0;
    vp_wr16(q->avail, VQ_AVAIL_F_NO_INTERRUPT);  /* polled */

    vp_wr16(d->common + C_QSIZE, size);
    vp_wr32(d->common + C_QDESC, q->pa);              vp_wr32(d->common + C_QDESC + 4, 0);
    vp_wr32(d->common + C_QAVAIL, q->pa + availOff);  vp_wr32(d->common + C_QAVAIL + 4, 0);
    vp_wr32(d->common + C_QUSED, q->pa + usedOff);    vp_wr32(d->common + C_QUSED + 4, 0);
    noff = vp_rd16(d->common + C_QNOFF);
    q->notifyAddr = d->notify + noff * d->notifyMult;
    vp_wr16(d->common + C_QENABLE, 1);
    return 1;
}

void vq_post(vp_queue *q, int slot, vp_u32 pa, vp_u32 len, int deviceWrites)
{
    vp_u32 dsc = q->desc + 16 * slot;
    vp_wr32(dsc + 0, pa);
    vp_wr32(dsc + 4, 0);
    vp_wr32(dsc + 8, len);
    vp_wr16(dsc + 12, deviceWrites ? VQ_DESC_F_WRITE : 0);
    vp_wr16(dsc + 14, 0);
    vp_wr16(q->avail + 4 + 2 * (q->availIdx % q->size), slot);
    q->availIdx++;
}

void vq_kick(vp_queue *q)
{
    vp_sync();
    vp_wr16(q->avail + 2, q->availIdx);
    vp_sync();
    if (!(vp_rd16(q->used) & VQ_USED_F_NO_NOTIFY))
        vp_wr16(q->notifyAddr, q->index);
}

int vq_get(vp_queue *q, vp_u32 *len)
{
    vp_u32 e, id;
    vp_sync();
    if ((vp_u16)vp_rd16(q->used + 2) == q->lastUsed)
        return -1;
    e = q->used + 4 + 8 * (q->lastUsed % q->size);
    id = vp_rd32(e);
    if (len) *len = vp_rd32(e + 4);
    q->lastUsed++;
    return (id < (vp_u32)q->size) ? (int)id : -1;
}
