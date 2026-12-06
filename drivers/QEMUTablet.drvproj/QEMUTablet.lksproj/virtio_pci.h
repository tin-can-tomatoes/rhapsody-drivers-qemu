/*
 * virtio_pci.h - minimal virtio 1.0 ("modern") PCI transport for
 * Rhapsody 5.6 / Mac OS X Server 1.2v3 DriverKit drivers on PowerPC.
 *
 * Reusable: nothing in here knows about a particular device type.  The
 * caller supplies PCI configuration-space accessors (normally wrappers
 * around -[IOPCIDevice configReadLong:value:] / configWriteLong:value:)
 * so this file stays plain C.
 *
 * Spec: "Virtual I/O Device (VIRTIO) Version 1.0", OASIS, 2016:
 *   4.1.4  PCI device layout (capabilities)      2.4  virtqueues (split ring)
 *   4.1.4.3 common configuration structure       3.1  device initialization
 *   4.1.4.4 notification structure               6    reserved feature bits
 * All transport and ring fields are little-endian (spec 1.4); this guest is
 * big-endian, so every access goes through the byte-reversing helpers.
 *
 * Interrupts are not used: the device is told not to interrupt
 * (VIRTQ_AVAIL_F_NO_INTERRUPT, and INTx is disabled in the PCI command
 * register) and the driver polls the used ring.  See VIRTIO-NOTES.md for
 * why (PCI INTx lines on QEMU's Heathrow/OpenPIC models are not delivered
 * correctly to this kernel).
 */
#ifndef VIRTIO_PCI_H
#define VIRTIO_PCI_H

typedef unsigned int  vp_u32;
typedef unsigned short vp_u16;
typedef unsigned char vp_u8;

typedef int  (*vp_cfg_read_fn)(void *ctx, vp_u32 off, vp_u32 *val);
typedef int  (*vp_cfg_write_fn)(void *ctx, vp_u32 off, vp_u32 val);
typedef void (*vp_log_fn)(const char *fmt, ...);

/* device status bits (spec 2.1) */
#define VP_S_ACKNOWLEDGE  1
#define VP_S_DRIVER       2
#define VP_S_DRIVER_OK    4
#define VP_S_FEATURES_OK  8
#define VP_S_NEEDS_RESET  64
#define VP_S_FAILED       128

/* descriptor flags (spec 2.4.5) */
#define VQ_DESC_F_NEXT    1
#define VQ_DESC_F_WRITE   2
#define VQ_AVAIL_F_NO_INTERRUPT 1
#define VQ_USED_F_NO_NOTIFY     1

#define VP_MAX_QSIZE 256

typedef struct vp_dev {
    void           *ctx;          /* passed to the cfg accessors */
    vp_cfg_read_fn  cfgRead;
    vp_cfg_write_fn cfgWrite;
    vp_log_fn       log;
    const char     *prefix;       /* log prefix, e.g. "QEMUTablet: " */
    vp_u32          vendor, device;
    vp_u32          type;         /* virtio device type: 1 net, 2 block, 18 input ... */
    vp_u32          barPhys[6];   /* 0 if unused / unusable */
    vp_u32          barLen[6];
    vp_u32          barVirt[6];   /* kernel mapping, 0 if not mapped */
    vp_u32          common, isr, devcfg, notify;   /* kernel virtual addresses */
    vp_u32          devcfgLen;
    vp_u32          notifyMult;
} vp_dev;

typedef struct vp_queue {
    vp_dev  *dev;
    int      index;
    int      size;                /* entries, power of 2 */
    vp_u32   va, pa;              /* one wired page holding desc+avail+used */
    vp_u32   desc, avail, used;   /* virtual addresses inside that page */
    vp_u32   notifyAddr;
    vp_u16   availIdx;            /* next free slot index (free running) */
    vp_u16   lastUsed;            /* last used index consumed (free running) */
} vp_queue;

/* --- little-endian access helpers (MMIO and shared memory alike) --- */
static __inline__ vp_u32 vp_rd32(vp_u32 a)
{ vp_u32 v; __asm__ __volatile__("lwbrx %0,0,%1\n\teieio" : "=r"(v) : "r"(a) : "memory"); return v; }
static __inline__ void vp_wr32(vp_u32 a, vp_u32 v)
{ __asm__ __volatile__("stwbrx %0,0,%1\n\teieio" : : "r"(v), "r"(a) : "memory"); }
static __inline__ vp_u32 vp_rd16(vp_u32 a)
{ vp_u32 v; __asm__ __volatile__("lhbrx %0,0,%1\n\teieio" : "=r"(v) : "r"(a) : "memory"); return v; }
static __inline__ void vp_wr16(vp_u32 a, vp_u32 v)
{ __asm__ __volatile__("sthbrx %0,0,%1\n\teieio" : : "r"(v), "r"(a) : "memory"); }
static __inline__ vp_u32 vp_rd8(vp_u32 a)
{ vp_u32 v = *(volatile vp_u8 *)a; __asm__ __volatile__("eieio" : : : "memory"); return v; }
static __inline__ void vp_wr8(vp_u32 a, vp_u32 v)
{ *(volatile vp_u8 *)a = (vp_u8)v; __asm__ __volatile__("eieio" : : : "memory"); }
static __inline__ void vp_sync(void)
{ __asm__ __volatile__("sync" : : : "memory"); }

/* Locate the virtio capabilities, map the BAR(s) they live in, enable
 * memory decoding + bus mastering and disable INTx.  Returns 1 on success. */
int  vp_attach(vp_dev *d);

void vp_set_status(vp_dev *d, vp_u32 s);
vp_u32 vp_get_status(vp_dev *d);
void vp_reset(vp_dev *d);              /* writes 0 and waits for 0 */

/* Feature negotiation: offers 'wantLow' (bits 0..31) and requires
 * VIRTIO_F_VERSION_1 (bit 32).  Returns 1 if FEATURES_OK stuck. */
int  vp_negotiate(vp_dev *d, vp_u32 wantLow, vp_u32 *gotLow);

/* Device-specific configuration space (byte access; caller handles LE). */
vp_u32 vp_cfg8(vp_dev *d, vp_u32 off);
void   vp_cfg8w(vp_dev *d, vp_u32 off, vp_u32 v);
vp_u32 vp_cfg32(vp_dev *d, vp_u32 off);

/* Virtqueue: allocates one wired page; queue size is min(device max, want). */
int  vq_setup(vp_dev *d, vp_queue *q, int index, int want);
/* Post one buffer (single descriptor 'slot' == descriptor index). */
void vq_post(vp_queue *q, int slot, vp_u32 pa, vp_u32 len, int deviceWrites);
/* Make posted buffers visible and notify the device. */
void vq_kick(vp_queue *q);
/* Fetch one completed buffer: returns descriptor index or -1, *len = bytes written. */
int  vq_get(vp_queue *q, vp_u32 *len);

/* Wired page + its physical address (helper shared with device code). */
int  vp_alloc_page(vp_u32 *va, vp_u32 *pa);

#endif
