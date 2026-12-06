/*
 * QEMUTablet.m - see QEMUTablet.h.
 *
 * Probe sequence (declines with a "QEMUTablet:" log line at any failure,
 * before touching anything it has not identified):
 *   1. the device description must be a PCI device (configReadLong:value:)
 *   2. config word 0 must be 1af4:1052 (virtio-input, modern)
 *   3. the virtio capabilities must be present; their BAR is mapped
 *   4. device reset, ACKNOWLEDGE|DRIVER, and the device must report EV_ABS
 *      axes X and Y (i.e. it is a tablet, not virtio-mouse/keyboard)
 *   5. features: VERSION_1 only; event queue set up; DRIVER_OK
 *   6. instance registered as event source "QEMUTablet0"; poll thread started
 */

#import "QEMUTablet.h"
#include "dt_dump.h"
#import <driverkit/generalFuncs.h>
#import <driverkit/IOConfigTable.h>
#import <bsd/dev/ev_types.h>
#import <objc/objc-runtime.h>

extern void bzero(void *p, unsigned int n);

extern long strtol(const char *s, char **end, int base);
extern int strcmp(const char *a, const char *b);

/* -[IOPCIDevice configReadLong:value:] etc. exist in the 1.2v3 kernel but
 * the 1.0 developer headers do not ship IOPCIDevice.h. */
@interface Object (QTPCIDevice)
- (int)configReadLong:(unsigned int)offset value:(unsigned int *)value;
- (int)configWriteLong:(unsigned int)offset value:(unsigned int)value;
@end

/* IOTreeDevice (kernel class; no header in the 1.0 developer tools) */
@interface Object (QTTreeDevice)
+ findForIndex:(unsigned int)index;
- (const char *)nodeName;
- parent;
@end

static void list_tree_devices(void)
{
    id cls = objc_getClass("IOTreeDevice"), dev;
    unsigned i;
    if (cls == nil) { IOLog(QTP "no IOTreeDevice class\n"); return; }
    for (i = 0; i < 200 && (dev = [cls findForIndex:i]) != nil; i++)
        IOLog(QTP "tree device %u: '%s' class %s parent %s\n", i, [dev nodeName],
              [[dev class] name], [dev parent] ? [[[dev parent] class] name] : "-");
}

/* EventDriver (the owner we get) answers -workspaceBounds (kernel-private). */
@interface Object (QTEventDriver)
- (Bounds *)workspaceBounds;
@end

static int qtAttached = 0;

/* evdev codes used by virtio-input (spec 5.8, Linux input-event-codes.h) */
#define EV_SYN 0
#define EV_KEY 1
#define EV_REL 2
#define EV_ABS 3
#define SYN_REPORT 0
#define BTN_LEFT   0x110
#define BTN_RIGHT  0x111
#define BTN_MIDDLE 0x112
#define REL_WHEEL  8
#define ABS_X 0
#define ABS_Y 1
/* virtio-input config selects */
#define VI_ID_NAME  0x01
#define VI_EV_BITS  0x11
#define VI_ABS_INFO 0x12

#define NBUF 64

static int pciRead(void *ctx, vp_u32 off, vp_u32 *v)
{
    return [(id)ctx configReadLong:off value:v];
}

static int pciWrite(void *ctx, vp_u32 off, vp_u32 v)
{
    return [(id)ctx configWriteLong:off value:v];
}

static int table_int(IOConfigTable *t, const char *key, int def, int lo, int hi)
{
    const char *s;
    char *end;
    long v;
    int r = def;

    if (t == nil) return def;
    s = [t valueForStringKey:key];
    if (s == 0) return def;
    v = strtol(s, &end, 10);
    if (end != s && v >= lo && v <= hi) r = (int)v;
    else IOLog(QTP "table key \"%s\" = \"%s\" ignored (allowed %d..%d)\n", key, s, lo, hi);
    [t freeString:s];
    return r;
}

static int table_yes(IOConfigTable *t, const char *key, int def)
{
    const char *s;
    int r = def;
    if (t == nil) return def;
    s = [t valueForStringKey:key];
    if (s == 0) return def;
    r = (s[0] == 'Y' || s[0] == 'y') ? 1 : 0;
    [t freeString:s];
    return r;
}

/* select/subsel then return the size byte (spec 5.8.4) */
static int vi_select(vp_dev *d, int sel, int sub)
{
    vp_cfg8w(d, 0, sel);
    vp_cfg8w(d, 1, sub);
    return vp_cfg8(d, 2);
}

/*
 * Union of the screen rectangles the WindowServer gave the event driver
 * (EVIOSETSCREEN -> -evSetScreen:).  Offsets verified against the 1.2v3
 * kernel-190.1 disassembly of -[EventDriver evSetScreen:] /
 * -registerScreen:bounds:shmem:size: : ivar 380 = evScreenSize (bytes),
 * 384 = evScreen (array of 20-byte EvScreen), bounds at +12 (4 shorts).
 * Guarded so that a different kernel layout yields "no bounds", not a fault.
 */
#define ED_EVSCREENSIZE 380
#define ED_EVSCREEN     384
#define ED_SCREENENTRY  20
#define ED_BOUNDS       12
static int screen_union(id owner, Bounds *out)
{
    char *base = (char *)owner, *arr;
    unsigned size, n, i;
    int found = 0;
    Bounds *sb;

    if (strcmp([[owner class] name], "EventDriver") != 0)
        return 0;
    size = *(unsigned *)(base + ED_EVSCREENSIZE);
    arr = *(char **)(base + ED_EVSCREEN);
    if (arr == 0 || size == 0 || (size % ED_SCREENENTRY) != 0 || size > 16 * ED_SCREENENTRY)
        return 0;
    if ((unsigned)arr < 0x1000)
        return 0;
    n = size / ED_SCREENENTRY;
    for (i = 0; i < n; i++) {
        sb = (Bounds *)(arr + i * ED_SCREENENTRY + ED_BOUNDS);
        if (sb->maxx <= sb->minx || sb->maxy <= sb->miny)
            continue;
        if (!found) { *out = *sb; found = 1; continue; }
        if (sb->minx < out->minx) out->minx = sb->minx;
        if (sb->miny < out->miny) out->miny = sb->miny;
        if (sb->maxx > out->maxx) out->maxx = sb->maxx;
        if (sb->maxy > out->maxy) out->maxy = sb->maxy;
    }
    return found;
}

static void poll_thread(void *arg)
{
    QEMUTablet *t = (QEMUTablet *)arg;
    for (;;) {
        [t pollDevice];
        IOSleep(t->pollMs);
    }
}

@implementation QEMUTablet

/* Must be "direct": the kernel's StartDriver() only hands the matched
 * IOPCIDevice to +probe: for IO_DirectDevice classes; for the default
 * (indirect) style it builds a plain IODeviceDescription from the table. */
+ (IODeviceStyle)deviceStyle
{
    return IO_DirectDevice;
}

+ (BOOL)probe:(IODeviceDescription *)desc
{
    QEMUTablet *t;
    vp_dev d;
    IOConfigTable *tab;
    char name[64];
    int i, n, sz, ok;
    vp_u32 bits;
    unsigned pms;
    int dbg, mir;

    tab = [desc configTable];
    pms = table_int(tab, "Poll Interval", 10, 2, 100);
    dbg = table_int(tab, "Debug Level", 1, 0, 3);
    mir = table_yes(tab, "Middle Button Is Right", 1);
    IOLog(QTP "probe: version " QT_VERSION " built " __DATE__ " " __TIME__ ", poll %u ms\n", pms);

    if (qtAttached) {
        IOLog(QTP "already attached; declining another instance\n");
        return NO;
    }
    if (![desc respondsTo:@selector(configReadLong:value:)] ||
        ![desc respondsTo:@selector(configWriteLong:value:)]) {
        IOLog(QTP "device description is not a PCI device (%s); declining\n",
              [[desc class] name]);
        if (table_yes(tab, "Dump Device Tree", 0))
            dt_dump_pci(QTP);
        if (table_yes(tab, "Dump Device Tree", 0))
            list_tree_devices();
        return NO;
    }

    bzero(&d, sizeof(d));
    d.ctx = desc; d.cfgRead = pciRead; d.cfgWrite = pciWrite;
    d.log = (vp_log_fn)IOLog; d.prefix = QTP;
    if (!vp_attach(&d))
        return NO;
    if (d.device != 0x1052) {
        IOLog(QTP "virtio device %04x is not virtio-input (1052); declining\n", d.device);
        return NO;
    }
    if (d.devcfg == 0 || d.devcfgLen < 8 + 20) {
        IOLog(QTP "no device configuration window; declining\n");
        return NO;
    }

    vp_reset(&d);
    vp_set_status(&d, VP_S_ACKNOWLEDGE);
    vp_set_status(&d, VP_S_ACKNOWLEDGE | VP_S_DRIVER);

    if (dbg >= 3) {
        vp_u32 k;
        IOLog(QTP "status %02x numq %d feat0 %08x\n", vp_get_status(&d), vp_rd16(d.common + 0x12),
              vp_rd32(d.common + 4));
        IOLog(QTP "bytes numq %02x %02x  feat %02x %02x %02x %02x  w32(0x10) %08x  plain16 %04x plain32 %08x\n",
              vp_rd8(d.common + 0x12), vp_rd8(d.common + 0x13), vp_rd8(d.common + 4), vp_rd8(d.common + 5),
              vp_rd8(d.common + 6), vp_rd8(d.common + 7), vp_rd32(d.common + 0x10),
              *(volatile unsigned short *)(d.common + 0x12), *(volatile unsigned int *)(d.common + 4));
        vi_select(&d, VI_ID_NAME, 0);
        IOLog(QTP "after select: w32 devcfg %08x\n", vp_rd32(d.devcfg));
        for (k = 0; k < 16; k += 4)
            IOLog(QTP "devcfg+%02x: %02x %02x %02x %02x\n", k, vp_cfg8(&d, k), vp_cfg8(&d, k + 1),
                  vp_cfg8(&d, k + 2), vp_cfg8(&d, k + 3));
    }
    name[0] = 0;
    n = vi_select(&d, VI_ID_NAME, 0);
    for (i = 0; i < n && i < (int)sizeof(name) - 1; i++)
        name[i] = vp_cfg8(&d, 8 + i);
    name[i] = 0;

    sz = vi_select(&d, VI_EV_BITS, EV_ABS);
    bits = sz ? vp_cfg8(&d, 8) : 0;
    if ((bits & 3) != 3) {
        IOLog(QTP "'%s' has no absolute X/Y axes (EV_ABS bits %02x): not a tablet; declining\n",
              name, bits);
        vp_reset(&d);
        return NO;
    }

    t = [self alloc];
    t->dev = d;
    t->pollMs = pms; t->debug = dbg; t->middleIsRight = mir;
    t->absMinX = 0; t->absMaxX = 32767; t->absMinY = 0; t->absMaxY = 32767;
    if (vi_select(&t->dev, VI_ABS_INFO, ABS_X) >= 8) {
        t->absMinX = vp_cfg32(&t->dev, 8); t->absMaxX = vp_cfg32(&t->dev, 12);
    }
    if (vi_select(&t->dev, VI_ABS_INFO, ABS_Y) >= 8) {
        t->absMinY = vp_cfg32(&t->dev, 8); t->absMaxY = vp_cfg32(&t->dev, 12);
    }
    if (t->absMaxX <= t->absMinX) { t->absMinX = 0; t->absMaxX = 32767; }
    if (t->absMaxY <= t->absMinY) { t->absMinY = 0; t->absMaxY = 32767; }
    sz = vi_select(&t->dev, VI_EV_BITS, EV_REL);
    bits = sz > 1 ? vp_cfg8(&t->dev, 9) : 0;      /* REL_WHEEL is bit 8 */
    IOLog(QTP "'%s': X %d..%d, Y %d..%d%s\n", name, t->absMinX, t->absMaxX,
          t->absMinY, t->absMaxY, (bits & 1) ? ", wheel" : "");

    ok = vp_negotiate(&t->dev, 0, 0)
      && vq_setup(&t->dev, &t->evq, 0, NBUF)
      && vp_alloc_page(&t->bufVA, &t->bufPA);
    if (!ok) {
        vp_set_status(&t->dev, VP_S_FAILED);
        IOLog(QTP "virtio setup failed; declining (device left in FAILED state)\n");
        return NO;          /* the half-built object is leaked on purpose */
    }
    t->nbuf = t->evq.size;
    for (i = 0; i < t->nbuf; i++)
        vq_post(&t->evq, i, t->bufPA + 8 * i, 8, 1);
    vp_set_status(&t->dev, vp_get_status(&t->dev) | VP_S_DRIVER_OK);
    vq_kick(&t->evq);
    IOLog(QTP "event queue: %d buffers, ring at pa %08x; status %02x\n",
          t->nbuf, t->evq.pa, vp_get_status(&t->dev));

    [t init];
    [t setDeviceDescription:desc];
    [t setName:"QEMUTablet0"];
    [t setDeviceKind:"EventSrc"];
    [t setUnit:0];
    t->lastX = t->lastY = -1;
    t->lastButtons = 0;
    if ([t registerDevice] == nil)
        IOLog(QTP "registerDevice failed (continuing)\n");
    if ([IOEventSource registerEventSource:t] == nil) {
        IOLog(QTP "event driver refused us as an event source; device stays idle\n");
        vp_reset(&t->dev);
        return NO;
    }
    qtAttached = 1;
    IOForkThread((IOThreadFunc)poll_thread, t);
    IOLog(QTP "attached as event source; polling every %u ms\n", pms);
    return YES;
}

- (void)post
{
    id owner = [self owner];
    Bounds *b, ws;
    Point pt;
    int w, h, x, y;

    if (owner == nil) {
        /* The event driver detaches every event source when the WindowServer
         * closes it (log out, resolution change) and on reopen re-attaches
         * only its built-in sources.  Ask to be attached again; this is
         * cheap when it fails, so it is tried on every report. */
        if ([IOEventSource registerEventSource:self] != nil) {
            owner = [self owner];
            reattached++;
            if (debug >= 1)
                IOLog(QTP "re-attached to the event driver (%u)\n", reattached);
        } else if (debug >= 2 && (++retryTick % 100) == 1)
            IOLog(QTP "event driver refused re-attach (%u tries)\n", retryTick);
    }
    if (owner == nil || ![owner respondsTo:@selector(workspaceBounds)]) {
        if (debug >= 2) IOLog(QTP "no usable owner (%s)\n", owner ? [[owner class] name] : "nil");
        return;
    }
    b = [owner workspaceBounds];
    if (b == 0) return;
    if (b->maxx <= b->minx || b->maxy <= b->miny) {
        /* -[EventDriver evSetScreen:] in this kernel (and in Darwin 0.3's
         * EventDriver.m) only ever lowers maxx/maxy ("<" where ">" was
         * meant), so for screens at the origin workspaceBounds stays empty.
         * Rebuild the union from the event driver's per-screen table. */
        if (screen_union(owner, &ws))
            b = &ws;
    }
    w = b->maxx - b->minx;
    h = b->maxy - b->miny;
    if (w <= 0 || h <= 0) {             /* WindowServer not up yet */
        if (debug >= 2) IOLog(QTP "workspace bounds empty (%d..%d x %d..%d)\n",
                              b->minx, b->maxx, b->miny, b->maxy);
        return;
    }
    if (b->minx != bMinX || b->maxx != bMaxX || b->miny != bMinY || b->maxy != bMaxY) {
        bMinX = b->minx; bMaxX = b->maxx; bMinY = b->miny; bMaxY = b->maxy;
        if (debug >= 1) IOLog(QTP "workspace is %d..%d x %d..%d (owner %s)\n",
                              bMinX, bMaxX, bMinY, bMaxY, [[owner class] name]);
    }
    x = b->minx + (int)(((long long)(rawX - absMinX) * w) / (absMaxX - absMinX + 1));
    y = b->miny + (int)(((long long)(rawY - absMinY) * h) / (absMaxY - absMinY + 1));
    if (x < b->minx) x = b->minx;
    if (x >= b->maxx) x = b->maxx - 1;
    if (y < b->miny) y = b->miny;
    if (y >= b->maxy) y = b->maxy - 1;
    if (x == lastX && y == lastY && buttons == lastButtons)
        return;
    pt.x = x; pt.y = y;
    [owner absolutePointerEvent:buttons at:&pt inProximity:YES];
    if (debug >= 2)
        IOLog(QTP "post %d,%d buttons %x (raw %d,%d; bounds %d..%d x %d..%d)\n",
              x, y, buttons, rawX, rawY, b->minx, b->maxx, b->miny, b->maxy);
    lastX = x; lastY = y; lastButtons = buttons;
    posted++;
}

- (void)pollDevice
{
    int slot, got = 0;
    vp_u32 len, e;
    unsigned type, code;
    int value;

    while ((slot = vq_get(&evq, &len)) >= 0) {
        e = bufVA + 8 * slot;
        type = vp_rd16(e); code = vp_rd16(e + 2); value = (int)vp_rd32(e + 4);
        switch (type) {
        case EV_ABS:
            if (code == ABS_X) { rawX = value; dirty = 1; }
            else if (code == ABS_Y) { rawY = value; dirty = 1; }
            break;
        case EV_KEY: {
            int bit = 0;
            if (code == BTN_LEFT) bit = EV_LB;
            else if (code == BTN_RIGHT) bit = EV_RB;
            else if (code == BTN_MIDDLE && middleIsRight) bit = EV_RB;
            if (bit) {
                if (value) buttons |= bit; else buttons &= ~bit;
                dirty = 1;
            }
            break;
        }
        case EV_REL:
            if (code == REL_WHEEL) {
                wheel += value;
                if (debug >= 2) IOLog(QTP "wheel %d (total %d): this OS has no wheel events\n", value, wheel);
            }
            break;
        case EV_SYN:
            if (code == SYN_REPORT && dirty) {
                reports++;
                [self post];
                dirty = 0;
            }
            break;
        }
        vq_post(&evq, slot, bufPA + 8 * slot, 8, 1);
        got++;
    }
    if (got)
        vq_kick(&evq);
}

/* Event-source ownership: keep the default IOEventSource behaviour. */

@end
