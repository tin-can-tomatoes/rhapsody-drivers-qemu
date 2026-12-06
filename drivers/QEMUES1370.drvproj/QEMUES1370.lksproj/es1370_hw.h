/* SPDX-License-Identifier: MIT */
/*
 * es1370_hw.h - hardware layer of the QEMUES1370 sound driver (playback
 * through QEMU's emulated Ensoniq AudioPCI ES1370, "-device ES1370") for
 * Rhapsody 5.6 / Mac OS X Server 1.2v3 on PowerPC (QEMU g3beige).
 *
 * Copyright (c) 2026 tomatoes
 *
 * Plain C, so the probe can check and set up the device before any IOAudio
 * object exists.  Register offsets and bit positions are facts about the
 * device as QEMU 8.2 implements it (hw/audio/es1370.c); the names and all
 * code here are this driver's own.
 *
 * How it plays: the ES1370's DAC2 channel loops over one physically
 * contiguous ring in guest memory ("frame" address + size, in 32-bit
 * words) and exposes its current position in the frame-count register.
 * IOAudio's own channel buffer is big-endian 16-bit, possibly not
 * physically contiguous, and the ES1370 wants little-endian samples, so the
 * driver copies IOAudio's data into the ring a little ahead of the device,
 * swapping the byte order and applying the volume (QEMU does not emulate
 * the AK4531 mixer, so volume is done in software).  No interrupt is used:
 * a driver thread polls the position every few ms and keeps the ring
 * filled ahead of it, and IOAudio's I/O thread retires IOAudio's blocks
 * from its receive timeout.
 */

#ifndef ES1370_HW_H
#define ES1370_HW_H

#define ESP "QEMUES1370: "

extern int esDebug;
#define ESLOG(lvl, x)  do { if (esDebug >= (lvl)) IOLog x; } while (0)

#define ES_VENDOR       0x1274      /* Ensoniq */
#define ES_DEVICE       0x5000      /* AudioPCI ES1370 */
#define ES_QEMU_SUBSYS  0x4c4c4942  /* subsystem device<<16 | vendor, as QEMU sets it */

#define ES_RING_PAGES   8           /* 32 KB ring = 8192 frames = 185.8 ms */
#define ES_MAX_POOL     256         /* pages tried when looking for a contiguous run (1 MB) */

typedef struct {
    /* --- found by the probe --- */
    unsigned int    ioPort;         /* PCI I/O address of BAR0 */
    unsigned int    ioPhys;         /* CPU physical address of BAR0 */
    unsigned int    ioWinCpu;       /* host bridge I/O window: CPU address */
    unsigned int    ioWinPci;       /*   ... PCI I/O address it starts at */
    unsigned int    ioWinLen;
    unsigned int    regs;           /* kernel VA of BAR0 (uncached) */

    /* --- DMA ring --- */
    unsigned int    ringVA;
    unsigned int    ringPA;
    unsigned int    ringBytes;
    unsigned int    ringFrames;
    int             ringUncached;   /* mapped with pmap_map_bd: no flush needed */

    /* --- playback state (frames are 4 bytes: 16-bit stereo) --- */
    unsigned int    srcVA;          /* IOAudio channel buffer */
    unsigned int    srcFrames;
    unsigned int    blockFrames;    /* IOAudio block ("interrupt") size */
    unsigned int    lookFrames;     /* how far ahead of the device we copy */
    unsigned int    lastPos;        /* device position at the last poll */
    unsigned int    played;         /* frames played since start (wraps after ~27 h) */
    unsigned int    copied;         /* frames copied into the ring since start */
    unsigned int    blocksDone;     /* IOAudio blocks reported complete */
    unsigned int    depthBlocks;    /* blocks IOAudio keeps queued ahead */
    int             active;         /* IOAudio playback session open */
    int             dacOn;          /* DAC2 running (also while draining) */
    unsigned int    drainUntil;     /* frame at which a drain ends */
    int             keepAwake;      /* keep QEMUIdle from napping while DAC2 runs */
    int             keepAwakeAuto;  /* "Keep CPU Awake" = "Auto" */
    int             gainL, gainR;   /* Q15, 32768 = unity, 0 = mute */

    /* --- statistics --- */
    unsigned int    polls;
    unsigned int    stalls;         /* polls with no progress while running */
    unsigned int    underruns;      /* device caught up with the copy pointer */
    unsigned int    lateRetires;    /* copying held back because blocks were retired late */
    unsigned int    maxStep;        /* largest progress seen in one poll (frames) */
    unsigned int    maxGapUs;       /* longest time between two polls (microseconds) */
    unsigned int    lateGaps;       /* polls more than 30 ms after the previous one */
    unsigned long long lastPollNs, startNs;
    unsigned int    starts;
} ES1370HW;

extern ES1370HW esHW;

/* Register helpers (offsets inside BAR0). */
unsigned int es_rd(unsigned int off);
void         es_wr(unsigned int off, unsigned int v);

/* Map BAR0 (CPU physical address in esHW.ioPhys) into the kernel. */
int  es_map_regs(void);

/* Sanity-check the register file after reset.  Logs what it read. */
int  es_check_regs(int quiet);

/* Allocate the physically contiguous ring. */
int  es_ring_alloc(void);

/* Program the format/rate and the ring; leaves DAC2 stopped. */
void es_setup(void);

/* Playback: start DAC2 / end the session (DAC2 runs on silence for
 * drainFrames more, then stops).  es_service() runs on the driver's poll
 * thread (position, copying); es_completed_blocks()/es_block_retired() run
 * on IOAudio's I/O thread (retiring IOAudio's blocks). */
int  es_start(unsigned int srcVA, unsigned int srcBytes, unsigned int blockBytes,
              unsigned int lookFrames);
void es_stop(unsigned int drainFrames);
void es_service(void);
int  es_completed_blocks(void);
void es_block_retired(void);

/* Volume: IOAudio attenuation in dB (-84..0), mute flag. */
void es_set_gain(int leftDb, int rightDb, int mute);

void es_log_state(const char *why);

#endif /* ES1370_HW_H */
