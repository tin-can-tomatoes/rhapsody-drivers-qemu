/* SPDX-License-Identifier: MIT */
/*
 * QEMUES1370.m - IOAudio glue for the QEMU ES1370 driver (see
 * QEMUES1370.h and es1370_hw.h).
 *
 * Copyright (c) 2026 tomatoes
 *
 * Probe order; nothing is written to the device before step 6:
 *   1. read the table keys
 *   2. check the PCI IDs (vendor 1274, device 5000) and, unless the table
 *      allows other hardware, QEMU's subsystem ID 4942:4c4c
 *   3. BAR0 must be an I/O BAR; find the host bridge's I/O window in the
 *      device tree ("ranges" of the parent node) to get its CPU address
 *   4. map the registers and check that they read back plausibly
 *   5. "Probe Only" = "Yes" stops here
 *   6. enable I/O decoding and bus mastering, allocate the ring, set the
 *      device up (DAC2 stopped), then create the IOAudio instance
 */

#import "QEMUES1370.h"
#import <driverkit/generalFuncs.h>
#import <driverkit/IODeviceDescription.h>
#import <driverkit/IOConfigTable.h>
#include "es1370_hw.h"

extern long strtol(const char *s, char **end, int base);

/* Private IOAudio methods present in the 1.2v3 kernel.  Declared only so
 * the compiler knows their types. */
@interface IOAudio (ESKernelPrivate)
- (void)_setTimeout:(unsigned int)milliseconds;
- (void)_interruptOccurred;
- (void)_setOutputAttenuationLeft:(int)attenuation;
- (void)_setOutputAttenuationRight:(int)attenuation;
@end

/* PCI configuration access of the kernel's PCI device description. */
@interface Object (ESPCIDevice)
- (int)configReadLong:(unsigned int)offset value:(unsigned int *)value;
- (int)configWriteLong:(unsigned int)offset value:(unsigned int)value;
@end

/* Device tree access exported by the kernel. */
typedef struct OpaqueDTEntry *DTEntry;
typedef struct OpaqueDTEntryIterator *DTEntryIterator;
#define kDTSuccess 1
extern int DTLookupEntry(DTEntry searchPoint, const char *path, DTEntry *found);
extern int DTGetProperty(DTEntry entry, const char *name, void **value, int *size);
extern int DTCreateEntryIterator(DTEntry start, DTEntryIterator *iter);
extern int DTDisposeEntryIterator(DTEntryIterator iter);
extern int DTIterateEntries(DTEntryIterator iter, DTEntry *next);

#define POLICY_FIXEDPRI 2               /* <mach/policy.h> */
#define ES_THREAD_PRIORITY 31           /* above IOAudio's I/O thread (30) */

static BOOL esAttached = NO;
static BOOL esGaveUp = NO;
static int  esPollMs = 10;
static int  esLookMs = 80;
static int  esInitialAtten = 0;
static int  esKeepAwakeMode = 2;     /* 0 No, 1 Yes, 2 Auto */
static int  esDrainMs = 500;

extern void thread_block(void (*continuation)(void));

static int table_int(IOConfigTable *t, const char *key, int def, int lo, int hi)
{
    const char *s;
    char *end;
    long v;
    int r = def;

    if (t == nil || (s = [t valueForStringKey:key]) == 0)
        return def;
    v = strtol(s, &end, 10);
    if (end != s && v >= lo && v <= hi)
        r = (int)v;
    else
        IOLog(ESP "table key \"%s\" = \"%s\" ignored (allowed %d..%d)\n", key, s, lo, hi);
    [t freeString:s];
    return r;
}

static int table_yes(IOConfigTable *t, const char *key, int def)
{
    const char *s;
    int r;

    if (t == nil || (s = [t valueForStringKey:key]) == 0)
        return def;
    r = (s[0] == 'Y' || s[0] == 'y');
    [t freeString:s];
    return r;
}

/* ---- device tree: find our node's parent and its I/O window ---- */

static unsigned int dt_u32(DTEntry e, const char *name, unsigned int def)
{
    void *p;
    int sz;

    if (DTGetProperty(e, name, &p, &sz) != kDTSuccess || sz < 4)
        return def;
    return *(unsigned int *)p;
}

static DTEntry foundParent;

static void dt_find(DTEntry e, DTEntry parent, int depth)
{
    DTEntryIterator it;
    DTEntry child;

    if (foundParent || depth > 8)
        return;
    if (parent && dt_u32(e, "vendor-id", 0) == ES_VENDOR && dt_u32(e, "device-id", 0) == ES_DEVICE) {
        foundParent = parent;
        return;
    }
    if (DTCreateEntryIterator(e, &it) != kDTSuccess)
        return;
    while (!foundParent && DTIterateEntries(it, &child) == kDTSuccess && child != 0)
        dt_find(child, e, depth + 1);
    DTDisposeEntryIterator(it);
}

/* "ranges" of a PCI host bridge: (pci.hi pci.mid pci.lo, cpu, size.hi
 * size.lo) per entry; space code 01 in pci.hi bits 24..25 is I/O. */
static int find_io_window(void)
{
    DTEntry root;
    unsigned int *r;
    void *p;
    int sz, n, i, cells, pcells;

    foundParent = 0;
    if (DTLookupEntry(0, "/", &root) != kDTSuccess) {
        IOLog(ESP "no device tree\n");
        return 0;
    }
    dt_find(root, 0, 0);
    if (foundParent == 0) {
        IOLog(ESP "no device tree node with vendor-id %x device-id %x\n", ES_VENDOR, ES_DEVICE);
        return 0;
    }
    if (DTGetProperty(foundParent, "ranges", &p, &sz) != kDTSuccess || sz < 24) {
        IOLog(ESP "the parent node has no usable \"ranges\" property\n");
        return 0;
    }
    pcells = 1;                         /* CPU side: one cell on these Macs */
    cells = 3 + pcells + 2;
    if (sz % (cells * 4)) {
        IOLog(ESP "\"ranges\" is %d bytes, not a multiple of %d\n", sz, cells * 4);
        return 0;
    }
    r = (unsigned int *)p;
    n = sz / (cells * 4);
    for (i = 0; i < n; i++, r += cells) {
        ESLOG(2, (ESP "  range %d: %08x %08x %08x -> %08x size %08x%08x\n",
                  i, r[0], r[1], r[2], r[3], r[4], r[5]));
        if (((r[0] >> 24) & 3) == 1 && r[4] == 0 && r[5] != 0) {
            esHW.ioWinPci = r[2];
            esHW.ioWinCpu = r[3];
            esHW.ioWinLen = r[5];
            return 1;
        }
    }
    IOLog(ESP "the parent's \"ranges\" (%d entries) has no I/O window\n", n);
    return 0;
}

/* The poll thread: every "Poll Interval" ms while playing (every 40 ms
 * otherwise; es_start copies 80 ms ahead before the device starts). */
static void es_thread(void *arg)
{
    for (;;) {
        IOSleep(esHW.dacOn ? esPollMs : 40);
        es_service();
    }
}

/*
 * "Keep CPU Awake": while sound plays, a thread at the lowest fixed
 * priority above QEMUIdle's nap thread stays runnable (it only yields), so
 * QEMUIdle sees runnable work and does not halt the virtual CPU.
 * Why: on the stock kernel under "-icount shift=auto", playback with the
 * CPU napping stalled this driver's poll thread for 0.1-0.36 s at a time
 * (131 underruns in 60 s); with the CPU kept busy it played cleanly.  On
 * the QEMU-patched kernel without icount it played cleanly with naps
 * (12 % of a host core instead of 100 % while playing).  So:
 *   "Yes"  always while playing; "No" never;
 *   "Auto" (default): on, unless the running kernel carries the
 *          timebase-of patch (rhapsody-drivers-qemu, rhap-qemu-kernel.py:
 *          "bl _derive_from_of" at 0x226ed8 in kernel-190.1), which is
 *          used without -icount; and switched on for the rest of the boot
 *          if a poll arrives more than 100 ms late during playback.
 * It costs nothing when QEMUIdle is not loaded (the kernel's own idle loop
 * spins anyway).
 */
#define K_TBOF_SITE     0x226ed8
#define K_TBOF_STOCK    0x480000C1      /* bl _do_clock_test */
#define K_TBOF_PATCHED  0x48000379      /* bl _derive_from_of */

static const char *awake_mode_name(void)
{
    return esKeepAwakeMode == 1 ? "Yes" : esKeepAwakeMode == 0 ? "No" : "Auto";
}

static void es_awake_thread(void *arg)
{
    for (;;) {
        if (esHW.dacOn && esHW.keepAwake)
            thread_block(0);            /* yield, stay runnable */
        else
            IOSleep(20);
    }
}

@implementation QEMUES1370

+ (IODeviceStyle)deviceStyle
{
    return IO_DirectDevice;
}

+ (BOOL)probe:(IODeviceDescription *)desc
{
    QEMUES1370 *inst;
    IOConfigTable *t = [desc configTable];
    unsigned int pciId = 0, sub = 0, bar = 0, cmd = 0;
    char path[160];
    int probeOnly, allowOther;

    esDebug = table_int(t, "Debug Level", 1, 0, 3);
    esPollMs = table_int(t, "Poll Interval", 10, 1, 50);
    esLookMs = table_int(t, "Lookahead", 80, 20, 90);
    esInitialAtten = table_int(t, "Initial Attenuation", 0, -84, 0);
    probeOnly = table_yes(t, "Probe Only", 0);
    allowOther = table_yes(t, "Allow Other Hardware", 0);
    {
        const char *v = t ? [t valueForStringKey:"Keep CPU Awake"] : 0;
        esKeepAwakeMode = 2;
        if (v) {
            if (v[0] == 'Y' || v[0] == 'y') esKeepAwakeMode = 1;
            else if (v[0] == 'N' || v[0] == 'n') esKeepAwakeMode = 0;
            [t freeString:v];
        }
    }
    esDrainMs = table_int(t, "Drain Time", 500, 0, 2000);

    IOLog(ESP "probe: version " ES_VERSION " built " __DATE__ " " __TIME__
          ", poll %d ms, lookahead %d ms%s\n", esPollMs, esLookMs, probeOnly ? ", PROBE ONLY" : "");
    if (esAttached) {
        IOLog(ESP "only one device is supported; declining\n");
        return NO;
    }
    if (esGaveUp) {
        IOLog(ESP "set-up already failed in this boot; not retrying\n");
        return NO;
    }
    if (![desc respondsTo:@selector(configReadLong:value:)]) {
        IOLog(ESP "not a PCI device description; declining\n");
        return NO;
    }
    path[0] = 0;
    if ([desc respondsTo:@selector(getDevicePath:maxLength:useAlias:)])
        [desc getDevicePath:path maxLength:sizeof(path) useAlias:NO];

    [(id)desc configReadLong:0x00 value:&pciId];
    [(id)desc configReadLong:0x04 value:&cmd];
    [(id)desc configReadLong:0x10 value:&bar];
    [(id)desc configReadLong:0x2c value:&sub];
    IOLog(ESP "device '%s': id %08x subsystem %08x command %04x BAR0 %08x\n",
          path[0] ? path : "?", pciId, sub, cmd & 0xffff, bar);
    if (pciId != ((ES_DEVICE << 16) | ES_VENDOR)) {
        IOLog(ESP "not an ES1370; declining\n");
        return NO;
    }
    if (sub != ES_QEMU_SUBSYS && !allowOther) {
        IOLog(ESP "subsystem %08x is not QEMU's (%08x); real cards are untested and their "
              "mixer is not programmed; declining (table key \"Allow Other Hardware\")\n",
              sub, ES_QEMU_SUBSYS);
        return NO;
    }
    if (!(bar & 1) || (bar & ~3) == 0) {
        IOLog(ESP "BAR0 %08x is not an assigned I/O BAR; declining\n", bar);
        return NO;
    }
    esHW.ioPort = bar & ~3;
    if (!find_io_window())
        return NO;
    if (esHW.ioPort < esHW.ioWinPci || esHW.ioPort + 0x40 > esHW.ioWinPci + esHW.ioWinLen) {
        IOLog(ESP "I/O port %x is outside the bridge's window %x+%x; declining\n",
              esHW.ioPort, esHW.ioWinPci, esHW.ioWinLen);
        return NO;
    }
    esHW.ioPhys = esHW.ioWinCpu + (esHW.ioPort - esHW.ioWinPci);
    IOLog(ESP "I/O window: PCI %x -> CPU %08x (%x bytes); registers at port %x = %08x\n",
          esHW.ioWinPci, esHW.ioWinCpu, esHW.ioWinLen, esHW.ioPort, esHW.ioPhys);

    if (!(cmd & 1)) {
        if (probeOnly) {
            IOLog(ESP "Probe Only: I/O decoding is off (command %04x); not enabling it; declining\n",
                  cmd & 0xffff);
            return NO;
        }
    }
    if (!es_map_regs())
        return NO;
    if (cmd & 1) {
        if (!es_check_regs(0)) {
            IOLog(ESP "declining: registers do not look like an ES1370\n");
            return NO;
        }
    }
    if (probeOnly) {
        IOLog(ESP "Probe Only = Yes: all checks passed, nothing written; declining\n");
        return NO;
    }

    /* I/O space and bus master on; leave the status half alone */
    [(id)desc configWriteLong:0x04 value:(cmd & 0xffff) | 0x0001 | 0x0004];
    [(id)desc configReadLong:0x04 value:&cmd];
    if ((cmd & 5) != 5 || !es_check_regs(1)) {
        IOLog(ESP "declining: command %04x after enabling I/O and bus master\n", cmd & 0xffff);
        esGaveUp = YES;
        return NO;
    }
    if (!es_ring_alloc()) {
        esGaveUp = YES;
        return NO;
    }
    es_set_gain(esInitialAtten, esInitialAtten, 0);
    es_setup();
    if (esKeepAwakeMode == 2) {
        unsigned int w = *(volatile unsigned int *)K_TBOF_SITE;
        esHW.keepAwake = (w != K_TBOF_PATCHED);
        esHW.keepAwakeAuto = 1;
        ESLOG(1, (ESP "kernel word at %x is %08x (%s): keep CPU awake %s\n", K_TBOF_SITE, w,
                  w == K_TBOF_PATCHED ? "timebase-of patch" : w == K_TBOF_STOCK ? "stock kernel" : "unknown",
                  esHW.keepAwake ? "on" : "off, unless polls run late"));
    } else
        esHW.keepAwake = esKeepAwakeMode;

    inst = [self alloc];
    if ([inst initFromDeviceDescription:desc] == nil) {
        esGaveUp = YES;
        IOLog(ESP "declining: IOAudio initFromDeviceDescription failed\n");
        return NO;
    }
    esAttached = YES;
    {
        IOThread th = IOForkThread((IOThreadFunc)es_thread, 0);
        int e1 = IOSetThreadPolicy(th, POLICY_FIXEDPRI), e2 = IOSetThreadPriority(th, ES_THREAD_PRIORITY);
        if (e1 || e2)
            IOLog(ESP "poll thread: policy %d priority %d (errors)\n", e1, e2);
        th = IOForkThread((IOThreadFunc)es_awake_thread, 0);
        e1 = IOSetThreadPolicy(th, POLICY_FIXEDPRI);
        e2 = IOSetThreadPriority(th, 1);
        if (e1 || e2)
            IOLog(ESP "keep-awake thread: policy %d priority %d (errors)\n", e1, e2);
    }
    /* IOAudio starts with left -42 dB, right 0 dB; use one value for both. */
    [inst _setOutputAttenuationLeft:esInitialAtten];
    [inst _setOutputAttenuationRight:esInitialAtten];
    es_set_gain([inst outputAttenuationLeft], [inst outputAttenuationRight], [inst isOutputMuted]);
    IOLog(ESP "attached: 44100 Hz 16-bit stereo output, polled every %d ms, ring %u frames, "
          "keep CPU awake while playing: %s (%s)\n", esPollMs, esHW.ringFrames,
          esHW.keepAwake ? "yes" : "no", awake_mode_name());
    return YES;
}

- (BOOL)reset
{
    [self setName:"QEMUES13700"];
    [self setDeviceKind:"Audio"];
    [self setUnit:0];
    return YES;
}

- (void)applyVolume
{
    es_set_gain([self outputAttenuationLeft], [self outputAttenuationRight], [self isOutputMuted]);
}

- (BOOL)startDMAForChannel:(unsigned int)localChannel
                      read:(BOOL)isRead
                    buffer:(IODMABuffer)buffer
   bufferSizeForInterrupts:(unsigned int)bufferSize
{
    vm_address_t addr = 0;
    unsigned int size = 0;

    if (isRead) {
        ESLOG(1, (ESP "recording requested; not supported\n"));
        return NO;
    }
    if ([self sampleRate] != 44100 || [self dataEncoding] != NX_SoundStreamDataEncoding_Linear16 ||
        [self channelCount] != 2) {
        IOLog(ESP "start refused: %d Hz, encoding %d, %d channels\n",
              [self sampleRate], [self dataEncoding], [self channelCount]);
        return NO;
    }
    [self getOutputChannelBuffer:&addr size:&size];
    [self applyVolume];
    if (!es_start((unsigned int)addr, size, bufferSize, (unsigned int)esLookMs * 441 / 10))
        return NO;
    [self _setTimeout:esPollMs];
    return YES;
}

- (void)stopDMAForChannel:(unsigned int)localChannel read:(BOOL)isRead
{
    if (!isRead)
        es_stop((unsigned int)esDrainMs * 441 / 10);
}

- (void)interruptOccurredForInput:(BOOL *)serviceInput forOutput:(BOOL *)serviceOutput
{
    *serviceInput = NO;
    *serviceOutput = retirePending;
    retirePending = NO;
}

/* IOAudio's I/O thread calls this when its message wait times out while a
 * channel is active (every "Poll Interval" ms unless messages keep
 * arriving): retire the blocks the device has finished, so IOAudio refills
 * them.  The time-critical work (following the device and copying ahead)
 * is done by the poll thread below, which messages cannot hold up. */
- (void)timeoutOccurred
{
    int n = es_completed_blocks();

    while (n-- > 0 && esHW.active) {
        retirePending = YES;
        [self _interruptOccurred];      /* IOAudio: retire one block, queue the next */
        es_block_retired();
    }
    retirePending = NO;
}

- (void)updateOutputMute                { [self applyVolume]; }
- (void)updateOutputAttenuationLeft     { [self applyVolume]; }
- (void)updateOutputAttenuationRight    { [self applyVolume]; }
- (void)updateInputGainLeft             { }
- (void)updateInputGainRight            { }
- (void)updateLoudnessEnhanced          { }

- (unsigned int)channelCount            { return 2; }
- (unsigned int)channelCountLimit       { return 2; }
- (BOOL)acceptsContinuousSamplingRates  { return NO; }

- (void)getSamplingRatesLow:(int *)lowRate high:(int *)highRate
{
    *lowRate = 44100;
    *highRate = 44100;
}

- (void)getSamplingRates:(int *)rates count:(unsigned int *)numRates
{
    if (rates)
        rates[0] = 44100;
    *numRates = 1;
}

- (void)getDataEncodings:(NXSoundParameterTag *)encodings count:(unsigned int *)numEncodings
{
    if (encodings)
        encodings[0] = NX_SoundStreamDataEncoding_Linear16;
    *numEncodings = 1;
}

@end
