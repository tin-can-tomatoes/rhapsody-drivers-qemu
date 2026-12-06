/* SPDX-License-Identifier: MIT */
/*
 * es1370_hw.c - hardware layer of the QEMUES1370 sound driver (see
 * es1370_hw.h).
 *
 * Copyright (c) 2026 tomatoes
 *
 * Register facts used (offsets in the 64-byte I/O BAR; all registers are
 * 32-bit little-endian), taken from the behaviour of QEMU 8.2's ES1370 model
 * (hw/audio/es1370.c, MIT licence):
 *   0x00 control:  bit 5 = DAC2 enable; bits 16..28 = DAC2/ADC clock divider,
 *                  rate = 1411200 / (divider + 2), so 30 gives 44100 Hz.
 *   0x04 status (read only here)
 *   0x0c memory page select (low 4 bits) for the window at 0x30..0x3f
 *   0x20 serial control: bits 2..3 = DAC2 format (bit 3 16-bit, bit 2
 *                  stereo); bit 14 = DAC2 stop-at-end (0 = loop);
 *                  bit 12 = DAC2 pause; bit 9 = DAC2 interrupt enable.
 *   0x28 DAC2 sample count: samples per "interrupt" minus 1 (low 16 bits).
 *        QEMU moves at most this many samples per transfer, so it is set to
 *        a whole IOAudio block rather than left at 0.
 *   page 0x0c: 0x38 DAC2 frame (ring) physical address,
 *              0x3c DAC2 frame count: low 16 bits = ring size in 32-bit
 *              words minus 1, high 16 bits = current word index.
 * In 16-bit stereo one 32-bit word is one frame (left sample first, each
 * sample little-endian).
 */

#include <driverkit/generalFuncs.h>
#include "es1370_hw.h"

/* ---- kernel symbols with no usable header in the 1.0 developer tools ---- */
extern void *kernel_map;
extern unsigned int page_size;
extern int  kmem_alloc_wired(void *map, unsigned int *addr, unsigned int size);
extern int  kmem_alloc_pageable(void *map, unsigned int *addr, unsigned int size);
extern void kmem_free(void *map, unsigned int addr, unsigned int size);
extern unsigned int pmap_map_bd(unsigned int va, unsigned int spa, unsigned int epa, unsigned int prot);
extern void *IOVmTaskSelf(void);
extern int  IOPhysicalFromVirtual(void *task, unsigned int va, unsigned int *pa);
extern void flush_cache_v(unsigned int va, unsigned int length);
extern void bzero(void *p, unsigned int n);
#define VM_PROT_RW 3

/* ---- registers ---- */
#define R_CONTROL       0x00
#define R_STATUS        0x04
#define R_MEMPAGE       0x0c
#define R_SERIAL        0x20
#define R_DAC2_COUNT    0x28
#define R_DAC2_FRAME    0x38        /* page 0x0c */
#define R_DAC2_SIZE     0x3c        /* page 0x0c */
#define PAGE_DAC        0x0c

#define CTL_DAC2_ON     0x00000020
#define CTL_DAC1_ON     0x00000040
#define CTL_ADC_ON      0x00000010
#define CTL_DIV_SHIFT   16
#define CTL_DIV_MASK    (0x1fff << CTL_DIV_SHIFT)
#define DIV_44100       30          /* 1411200 / (30 + 2) = 44100 */

#define SER_DAC2_16BIT  0x00000008
#define SER_DAC2_STEREO 0x00000004
#define SER_DAC2_STOP   0x00004000
#define SER_DAC2_PAUSE  0x00001000
#define SER_DAC2_IRQ    0x00000200
#define SER_DAC2_MASK   (0x0000000c | SER_DAC2_STOP | SER_DAC2_PAUSE | SER_DAC2_IRQ | 0x00380000)

int esDebug = 1;
ES1370HW esHW;

static __inline__ unsigned int ld_le32(unsigned int a)
{
    unsigned int v;
    __asm__ __volatile__ ("lwbrx %0,0,%1\n\teieio" : "=r" (v) : "r" (a) : "memory");
    return v;
}

static __inline__ void st_le32(unsigned int a, unsigned int v)
{
    __asm__ __volatile__ ("stwbrx %0,0,%1\n\teieio" : : "r" (v), "r" (a) : "memory");
}

unsigned int es_rd(unsigned int off) { return ld_le32(esHW.regs + off); }
void es_wr(unsigned int off, unsigned int v) { st_le32(esHW.regs + off, v); }

int es_map_regs(void)
{
    unsigned int va = 0, base = esHW.ioPhys & ~(page_size - 1);

    if (kmem_alloc_pageable(kernel_map, &va, page_size) != 0 || va == 0) {
        IOLog(ESP "cannot reserve kernel address space for the registers\n");
        return 0;
    }
    pmap_map_bd(va, base, base + page_size, VM_PROT_RW);
    esHW.regs = va + (esHW.ioPhys - base);
    return 1;
}

int es_check_regs(int quiet)
{
    unsigned int ctl, st, ser, pg;

    ctl = es_rd(R_CONTROL);
    st = es_rd(R_STATUS);
    ser = es_rd(R_SERIAL);
    pg = es_rd(R_MEMPAGE);
    if (!quiet)
        IOLog(ESP "registers: control %08x status %08x serial %08x page %x\n", ctl, st, ser, pg);
    if (ctl == 0xffffffff && st == 0xffffffff) {
        IOLog(ESP "registers read all ones: the I/O window does not reach the device\n");
        return 0;
    }
    if (st & 0x7ffff800) {
        IOLog(ESP "status %08x has bits set that this device never sets\n", st);
        return 0;
    }
    return 1;
}

/* ---- the ring ---- */

static int page_pa(unsigned int va, unsigned int *pa)
{
    unsigned int p = 0, mask = page_size - 1;

    if (IOPhysicalFromVirtual(IOVmTaskSelf(), va, &p) != 0 || p == 0)
        return 0;
    *pa = (p & ~mask) | (va & mask);
    return 1;
}

/*
 * The ring must be physically contiguous.  The kernel has no general
 * allocator for that (IOAllocatePhysicallyContiguousMemory stops at one
 * page), so: allocate wired memory in ring-sized chunks; use the first
 * chunk that happens to be physically contiguous; otherwise look for a
 * physically consecutive run among all pages collected so far (in any VA
 * order) and map that run once, cache-inhibited, at a new kernel address.
 * Pages not used are freed again.
 */
static unsigned int poolVA[ES_MAX_POOL], poolPA[ES_MAX_POOL];
static unsigned char poolKeep[ES_MAX_POOL];
static int poolIdx[ES_MAX_POOL];

static void pool_release(int n)
{
    int i, freed = 0;

    for (i = 0; i < n; i++)
        if (!poolKeep[i]) {
            kmem_free(kernel_map, poolVA[i], page_size);
            freed++;
        }
    ESLOG(2, (ESP "ring: %d spare pages freed\n", freed));
}

/* Index of the first of `need` physically consecutive pages, or -1. */
static int find_run(int n, int need)
{
    int i, j, t, run;

    for (i = 0; i < n; i++)
        poolIdx[i] = i;
    for (i = 1; i < n; i++)             /* insertion sort by physical address */
        for (j = i; j > 0 && poolPA[poolIdx[j - 1]] > poolPA[poolIdx[j]]; j--) {
            t = poolIdx[j]; poolIdx[j] = poolIdx[j - 1]; poolIdx[j - 1] = t;
        }
    for (i = 0, run = 1; i + 1 < n; i++) {
        if (poolPA[poolIdx[i + 1]] == poolPA[poolIdx[i]] + page_size) {
            if (++run == need)
                return i + 2 - need;
        } else
            run = 1;
    }
    return need == 1 && n > 0 ? 0 : -1;
}

int es_ring_alloc(void)
{
    unsigned int need = ES_RING_PAGES, bytes = ES_RING_PAGES * page_size, va;
    int n = 0, chunk, i, contig, start;

    if (esHW.ringVA)
        return 1;
    for (chunk = 0; n + (int)need <= ES_MAX_POOL; chunk++) {
        va = 0;
        if (kmem_alloc_wired(kernel_map, &va, bytes) != 0 || va == 0) {
            IOLog(ESP "kmem_alloc_wired(%u) failed\n", bytes);
            break;
        }
        contig = 1;
        for (i = 0; i < (int)need; i++) {
            poolVA[n + i] = va + i * page_size;
            poolKeep[n + i] = 0;
            if (!page_pa(poolVA[n + i], &poolPA[n + i])) {
                IOLog(ESP "no physical address for page %08x\n", poolVA[n + i]);
                pool_release(n + i);
                return 0;
            }
            if (i > 0 && poolPA[n + i] != poolPA[n + i - 1] + page_size)
                contig = 0;
        }
        if (contig) {
            for (i = 0; i < (int)need; i++)
                poolKeep[n + i] = 1;
            esHW.ringVA = va;
            esHW.ringPA = poolPA[n];
            esHW.ringUncached = 0;
            pool_release(n + need);
            ESLOG(1, (ESP "ring: %u bytes at va %08x pa %08x (chunk %d)\n",
                      bytes, va, esHW.ringPA, chunk + 1));
            goto done;
        }
        ESLOG(2, (ESP "ring chunk %d at %08x: pa %08x %08x %08x %08x ...\n", chunk + 1, va,
                  poolPA[n], poolPA[n + 1], poolPA[n + 2], poolPA[n + 3]));
        n += need;
        if ((start = find_run(n, need)) >= 0) {
            va = 0;
            if (kmem_alloc_pageable(kernel_map, &va, bytes) != 0 || va == 0) {
                IOLog(ESP "cannot reserve address space for the ring\n");
                break;
            }
            for (i = 0; i < (int)need; i++) {
                poolKeep[poolIdx[start + i]] = 1;
                /* never touched through the cached alias again */
                flush_cache_v(poolVA[poolIdx[start + i]], page_size);
            }
            esHW.ringPA = poolPA[poolIdx[start]];
            pmap_map_bd(va, esHW.ringPA, esHW.ringPA + bytes, VM_PROT_RW);
            esHW.ringVA = va;
            esHW.ringUncached = 1;
            pool_release(n);
            IOLog(ESP "ring: %u bytes at pa %08x, assembled from %d wired pages, mapped uncached at %08x\n",
                  bytes, esHW.ringPA, n, va);
            goto done;
        }
    }
    IOLog(ESP "could not find %u physically contiguous pages for the ring (%d pages tried)\n", need, n);
    pool_release(n);
    return 0;

done:
    esHW.ringBytes = bytes;
    esHW.ringFrames = bytes / 4;
    bzero((void *)esHW.ringVA, bytes);
    if (!esHW.ringUncached)
        flush_cache_v(esHW.ringVA, bytes);
    return 1;
}

/* ---- set-up ---- */

static void program_ring(void)
{
    es_wr(R_MEMPAGE, PAGE_DAC);
    es_wr(R_DAC2_FRAME, esHW.ringPA);
    es_wr(R_DAC2_SIZE, esHW.ringFrames - 1);    /* also resets the position */
}

void es_setup(void)
{
    unsigned int ctl, ser;

    ctl = es_rd(R_CONTROL);
    ctl &= ~(CTL_DAC2_ON | CTL_DAC1_ON | CTL_ADC_ON | CTL_DIV_MASK);
    ctl |= DIV_44100 << CTL_DIV_SHIFT;
    es_wr(R_CONTROL, ctl);

    ser = es_rd(R_SERIAL);
    ser &= ~SER_DAC2_MASK;              /* loop mode, no pause, no interrupt */
    ser |= SER_DAC2_16BIT | SER_DAC2_STEREO;
    es_wr(R_SERIAL, ser);

    program_ring();
    es_wr(R_DAC2_COUNT, 1023);
    ESLOG(1, (ESP "set up: control %08x serial %08x ring pa %08x, %u frames\n",
              es_rd(R_CONTROL), es_rd(R_SERIAL), esHW.ringPA, esHW.ringFrames));
}

/* ---- volume ---- */

/* 32768 * 10^(-dB/20) for dB = 0..84 */
static const unsigned short dbGain[85] = {
    32768, 29205, 26029, 23198, 20675, 18427, 16423, 14637, 13045, 11627,
    10362,  9235,  8231,  7336,  6538,  5827,  5193,  4629,  4125,  3677,
     3277,  2920,  2603,  2320,  2068,  1843,  1642,  1464,  1305,  1163,
     1036,   924,   823,   734,   654,   583,   519,   463,   413,   368,
      328,   292,   260,   232,   207,   184,   164,   146,   130,   116,
      104,    92,    82,    73,    65,    58,    52,    46,    41,    37,
       33,    29,    26,    23,    21,    18,    16,    15,    13,    12,
       10,     9,     8,     7,     7,     6,     5,     5,     4,     4,
        3,     3,     3,     2,     2,
};

static int gain_of(int db)
{
    if (db > 0) db = 0;
    if (db <= -84) return 0;            /* IOAudio's bottom = silence */
    return dbGain[-db];
}

void es_set_gain(int leftDb, int rightDb, int mute)
{
    esHW.gainL = mute ? 0 : gain_of(leftDb);
    esHW.gainR = mute ? 0 : gain_of(rightDb);
    ESLOG(2, (ESP "volume: left %d dB right %d dB%s -> gain %d/%d (of 32768)\n",
              leftDb, rightDb, mute ? " (muted)" : "", esHW.gainL, esHW.gainR));
}

/* ---- copying ---- */

/* n frames: big-endian 16-bit stereo in, little-endian out, with gain. */
static void convert(const unsigned int *src, unsigned int *dst, unsigned int n)
{
    int gl = esHW.gainL, gr = esHW.gainR, l, r;
    unsigned int w;

    if (gl == 32768 && gr == 32768) {
        while (n--) {
            w = *src++;                 /* bytes L.hi L.lo R.hi R.lo */
            *dst++ = ((w & 0x00ff00ff) << 8) | ((w >> 8) & 0x00ff00ff);
        }
        return;
    }
    while (n--) {
        w = *src++;
        l = ((int)(short)(w >> 16) * gl) >> 15;
        r = ((int)(short)(w & 0xffff) * gr) >> 15;
        *dst++ = ((l & 0xff) << 24) | ((l & 0xff00) << 8) | ((r & 0xff) << 8) | ((r >> 8) & 0xff);
    }
}

/* Copy the frames [from, from + count) (absolute frame numbers since the
 * start) from IOAudio's buffer into the ring; silence once IOAudio has
 * stopped (its buffer is being reset then). */
static void copy_frames(unsigned int from, unsigned int count)
{
    unsigned int so, ro, n;

    while (count > 0) {
        so = from % esHW.srcFrames;
        ro = from % esHW.ringFrames;
        n = count;
        if (n > esHW.srcFrames - so) n = esHW.srcFrames - so;
        if (n > esHW.ringFrames - ro) n = esHW.ringFrames - ro;
        if (esHW.active)
            convert((const unsigned int *)(esHW.srcVA + so * 4), (unsigned int *)(esHW.ringVA + ro * 4), n);
        else
            bzero((void *)(esHW.ringVA + ro * 4), n * 4);
        if (!esHW.ringUncached)
            flush_cache_v(esHW.ringVA + ro * 4, n * 4);
        from += n;
        count -= n;
    }
}

static unsigned int position(void)
{
    unsigned int p;

    es_wr(R_MEMPAGE, PAGE_DAC);
    p = es_rd(R_DAC2_SIZE) >> 16;
    if (p >= esHW.ringFrames)
        p = 0;
    return p;
}

/* ---- playback ---- */

/*
 * State, and who writes it (one CPU; the poll thread runs at a higher fixed
 * priority than IOAudio's I/O thread, so it is never interrupted by it):
 *   active   IOAudio has a playback session (I/O thread: es_start/es_stop)
 *   dacOn    DAC2 is running (es_start sets it last and clears it first;
 *            the poll thread clears it when a drain ends)
 * After IOAudio stops, DAC2 keeps running on silence for the drain time:
 * QEMU takes samples from the ring before it has sent them to its audio
 * backend, and stopping DAC2 at once lost the last ~0.3 s of every sound
 * (measured with the wav backend).
 */
static unsigned int es_elapsed_ms(void)
{
    unsigned long long now;

    IOGetTimestamp(&now);
    return (unsigned int)((now - esHW.startNs) / 1000000);
}

static void dac_off(const char *why)
{
    esHW.dacOn = 0;
    es_wr(R_CONTROL, es_rd(R_CONTROL) & ~CTL_DAC2_ON);
    if (esHW.starts <= 3 || esDebug >= 2 || esHW.underruns || esHW.lateRetires ||
        esHW.played >= 10 * 44100)
        IOLog(ESP "%s #%u: %u frames played in %u ms, %u blocks, %u polls (longest gap %u us, "
              "%u over 30 ms), %u underruns, %u late retires, largest step %u frames\n",
              why, esHW.starts, esHW.played, es_elapsed_ms(), esHW.blocksDone, esHW.polls,
              esHW.maxGapUs, esHW.lateGaps, esHW.underruns, esHW.lateRetires, esHW.maxStep);
}

int es_start(unsigned int srcVA, unsigned int srcBytes, unsigned int blockBytes,
             unsigned int lookFrames)
{
    if (esHW.ringVA == 0 || srcVA == 0 || blockBytes == 0 || (blockBytes & 3) ||
        (srcBytes % blockBytes) != 0 || srcBytes < 2 * blockBytes) {
        IOLog(ESP "start refused: buffer %08x size %u block %u\n", srcVA, srcBytes, blockBytes);
        return 0;
    }
    esHW.active = 0;
    if (esHW.dacOn)                     /* still draining the previous sound */
        dac_off("drain cut short");
    esHW.srcVA = srcVA;
    esHW.srcFrames = srcBytes / 4;
    esHW.blockFrames = blockBytes / 4;
    if (lookFrames > esHW.ringFrames / 2)
        lookFrames = esHW.ringFrames / 2;
    esHW.lookFrames = lookFrames;
    esHW.played = esHW.copied = esHW.blocksDone = 0;
    esHW.depthBlocks = esHW.srcFrames / esHW.blockFrames / 2;   /* IOAudio queues half its blocks */
    esHW.lateRetires = 0;
    esHW.lastPos = 0;
    esHW.polls = esHW.stalls = esHW.underruns = esHW.maxStep = 0;
    esHW.maxGapUs = esHW.lateGaps = 0;
    IOGetTimestamp(&esHW.startNs);
    esHW.lastPollNs = esHW.startNs;
    esHW.starts++;

    esHW.active = 1;
    bzero((void *)esHW.ringVA, esHW.ringBytes);
    copy_frames(0, lookFrames);
    esHW.copied = lookFrames;
    if (!esHW.ringUncached)
        flush_cache_v(esHW.ringVA, esHW.ringBytes);

    program_ring();                     /* position back to 0 */
    es_wr(R_DAC2_COUNT, esHW.blockFrames - 1);
    __asm__ __volatile__ ("sync" : : : "memory");
    es_wr(R_CONTROL, es_rd(R_CONTROL) | CTL_DAC2_ON);
    esHW.dacOn = 1;
    if (esHW.starts <= 3 || esDebug >= 2)
        IOLog(ESP "start #%u: %u-frame buffer, %u-frame blocks, %u frames ahead, gain %d/%d\n",
              esHW.starts, esHW.srcFrames, esHW.blockFrames, lookFrames, esHW.gainL, esHW.gainR);
    return 1;
}

void es_stop(unsigned int drainFrames)
{
    if (!esHW.active)
        return;
    esHW.active = 0;
    esHW.drainUntil = esHW.played + drainFrames;
    if (drainFrames == 0 && esHW.dacOn)
        dac_off("stop");
}

/*
 * The driver's own poll thread calls this every "Poll Interval" ms while
 * DAC2 runs: follow the device position and keep the ring filled
 * "Lookahead" ms ahead of it.  Only this thread reads the position and
 * writes the ring, `played` and `copied`; IOAudio's I/O thread only reads
 * `played` (one aligned word) to retire blocks and writes `blocksDone`.
 */
void es_service(void)
{
    unsigned int pos, step, target, limit;
    unsigned long long now;
    unsigned int gap;

    if (!esHW.dacOn)
        return;
    esHW.polls++;
    IOGetTimestamp(&now);
    gap = (unsigned int)((now - esHW.lastPollNs) / 1000);
    esHW.lastPollNs = now;
    if (gap > esHW.maxGapUs)
        esHW.maxGapUs = gap;
    if (gap > 30000)
        esHW.lateGaps++;
    if (gap > 100000 && esHW.active && esHW.keepAwakeAuto && !esHW.keepAwake) {
        esHW.keepAwake = 1;             /* "Auto": the CPU naps cost us polls */
        IOLog(ESP "a poll came %u ms late: keeping the CPU awake while playing from now on\n",
              gap / 1000);
    }

    pos = position();
    step = (pos + esHW.ringFrames - esHW.lastPos) % esHW.ringFrames;
    esHW.lastPos = pos;
    esHW.played += step;
    if (step > esHW.maxStep)
        esHW.maxStep = step;
    if (step == 0) {
        esHW.stalls++;
        if (esHW.stalls == 100 || (esHW.stalls % 1000) == 0)
            es_log_state("no progress");
    } else
        esHW.stalls = 0;

    if (!esHW.active) {                 /* draining */
        if ((int)(esHW.played - esHW.drainUntil) >= 0) {
            dac_off("stop");
            return;
        }
        if ((int)(esHW.copied - esHW.played) < 0)
            esHW.copied = esHW.played;
        target = esHW.played + esHW.lookFrames;
        if ((int)(target - esHW.copied) > 0) {
            copy_frames(esHW.copied, target - esHW.copied);     /* silence */
            esHW.copied = target;
        }
        return;
    }

    if ((int)(esHW.copied - esHW.played) < 0) {
        /* The device has read past what we wrote: it played stale data. */
        esHW.underruns++;
        if (esHW.underruns <= 5 || esDebug >= 2)
            IOLog(ESP "underrun %u: device at frame %u, data copied only to %u (poll %u, gap %u us, %u ms after start)\n",
                  esHW.underruns, esHW.played, esHW.copied, esHW.polls, gap, es_elapsed_ms());
        esHW.copied = esHW.played;
    }
    target = esHW.played + esHW.lookFrames;
    /* IOAudio refills a block only when an earlier one is retired: never
     * copy further than the blocks it can have filled by now. */
    limit = (esHW.blocksDone + esHW.depthBlocks) * esHW.blockFrames;
    if ((int)(target - limit) > 0) {
        esHW.lateRetires++;
        target = limit;
    }
    if ((int)(target - esHW.copied) > 0) {
        copy_frames(esHW.copied, target - esHW.copied);
        esHW.copied = target;
    }
    if (esDebug >= 3)
        IOLog(ESP "poll %u: gap %u us pos %u step %u played %u copied %u\n",
              esHW.polls, gap, pos, step, esHW.played, esHW.copied);
}

/* IOAudio I/O thread: how many more blocks the device has finished. */
int es_completed_blocks(void)
{
    unsigned int total;
    int n;

    if (!esHW.active)
        return 0;
    total = esHW.played / esHW.blockFrames;
    n = (int)(total - esHW.blocksDone);
    return n > 0 ? n : 0;
}

void es_block_retired(void)
{
    esHW.blocksDone++;
}

void es_log_state(const char *why)
{
    if (esHW.regs == 0)
        return;
    es_wr(R_MEMPAGE, PAGE_DAC);
    IOLog(ESP "%s: control %08x status %08x serial %08x frame %08x size/pos %08x count %08x; "
          "played %u copied %u polls %u underruns %u\n", why,
          es_rd(R_CONTROL), es_rd(R_STATUS), es_rd(R_SERIAL), es_rd(R_DAC2_FRAME),
          es_rd(R_DAC2_SIZE), es_rd(R_DAC2_COUNT), esHW.played, esHW.copied, esHW.polls,
          esHW.underruns);
}
