/* SPDX-License-Identifier: MIT */
/*
 * QEMUPower.m - make "reboot" restart a Rhapsody 5.6 (Mac OS X Server
 * 1.2v3) guest under QEMU's g3beige machine.
 *
 * Copyright (c) 2026 tomatoes
 *
 * The problem.  On a Cuda machine the kernel's restart path ends in
 * cuda_restart(0) -> [AppleCuda sendMiscCommand:0xD0 ...], which AppleCuda
 * turns into the Cuda command RESET_SYSTEM (0x11).  QEMU honours it and
 * resets the machine, but QEMU 8.2's PowerPC CPU reset leaves the BAT
 * registers as the guest left them, and OpenBIOS never writes BATs.  The
 * kernel's BATs then redirect part of OpenBIOS's address space and OpenBIOS
 * dies a few instructions after the reset (the CPU ends up looping at
 * 0x4).  Power-off (halt) already works: the same method with 0x7E becomes
 * Cuda POWERDOWN (0x0A), and QEMU exits.
 *
 * What this module does.  It replaces the implementation of AppleCuda's
 * -sendMiscCommand::::::: through the Objective-C runtime (the original is
 * kept and called for everything else).  For the restart command it sends
 * RESET_SYSTEM itself: with interrupts off it switches to real mode, runs
 * a small routine copied into a wired page that clears all eight BAT
 * registers and then sends the two-byte Cuda packet by polling the VIA,
 * and waits there for QEMU to reset.  Optionally ("Power Off" = "Direct")
 * the same route is used for power-off.
 *
 * Safety: it engages only when the firmware is OpenBIOS (i.e. QEMU), unless
 * "Require OpenBIOS" = "No", only on the kernel whose Cuda code it checked
 * (kernel-190.1), and only when AppleCuda is the kernel's power controller.
 * "Probe Only" = "Yes" does every check and changes nothing.
 *
 * It also logs, once at load, the Cuda clock against the kernel clock and
 * whether the kernel carries the rtc-trust patch (see the README; the boot
 * clock itself cannot be repaired from a module).
 */

#import <driverkit/IODevice.h>
#import <driverkit/IODeviceDescription.h>
#import <driverkit/IOConfigTable.h>
#import <driverkit/generalFuncs.h>
#import <objc/objc-class.h>
#import <objc/objc-runtime.h>

#define QPP "QEMUPower: "
#define QP_VERSION "1.0"

/* device tree access (kernel) */
typedef struct OpaqueDTEntry *DTEntry;
#define kDTSuccess 1
extern int DTLookupEntry(DTEntry searchPoint, const char *path, DTEntry *found);
extern int DTGetProperty(DTEntry entry, const char *name, void **value, int *size);
typedef struct OpaqueDTEntryIterator *DTEntryIterator;
extern int DTCreateEntryIterator(DTEntry start, DTEntryIterator *iter);
extern int DTDisposeEntryIterator(DTEntryIterator iter);
extern int DTIterateEntries(DTEntryIterator iter, DTEntry *next);

/* kernel memory */
extern void *kernel_map;
extern unsigned int page_size;
extern int  kmem_alloc_wired(void *map, unsigned int *addr, unsigned int size);
extern int  kmem_alloc_pageable(void *map, unsigned int *addr, unsigned int size);
extern unsigned int pmap_map_bd(unsigned int va, unsigned int spa, unsigned int epa, unsigned int prot);
extern unsigned int kvtophys(unsigned int va);
extern void bcopy(const void *from, void *to, unsigned int n);

/* kernel clock and Cuda time (kernel-190.1) */
/* microtime() is declared in <sys/time.h> (through the driverkit headers) */
extern unsigned int get_unix_time_of_day(void);

/* objc runtime (kernel) */
extern void _objc_flush_caches(Class cls);

extern long strtol(const char *s, char **end, int base);
extern char *strstr(const char *s, const char *find);

#define VM_PROT_RW 3

/* VIA registers of the Cuda (register n at n * 0x200) */
#define VIA_B     0x0000
#define VIA_DIRB  0x0400
#define VIA_SR    0x1400
#define VIA_ACR   0x1600
#define VIA_IFR   0x1A00
#define CUDA_TREQ 0x08
#define CUDA_TACK 0x10
#define CUDA_TIP  0x20

/* Cuda commands (packet type 1); facts from the Cuda protocol */
#define CUDA_CMD_POWERDOWN 0x0A
#define CUDA_CMD_RESET     0x11

/* the kernel's PMU-style commands as cuda_restart() sends them */
#define KCMD_SHUTDOWN 126       /* 0x7E */
#define KCMD_RESTART  208       /* 0xD0 */

@interface QEMUPower : IODevice
+ (IODeviceStyle)deviceStyle;
+ (BOOL)probe:(IODeviceDescription *)deviceDescription;
@end

/*
 * kernel-190.1 words this module relies on (checked at probe time):
 *   AppleCuda -sendMiscCommand::::::: at 0x1552cc maps 126 -> Cuda 0x0A
 *   and 208 -> Cuda 0x11;  cuda_restart passes 126 / 208 and reads the
 *   power controller object from 0x2d19b8;  the rtc-trust site in
 *   _inittodr is read only to report it.
 */
#define K_SENDMISC_IMP 0x1552cc
#define K_PMU_OBJ      0x2d19b8
static const struct { unsigned addr, insn; } kCheck[] = {
    { 0x1552f0, 0x2C85007E },   /* cmpwi cr1,r5,126 */
    { 0x155300, 0x3800000A },   /* li    r0,10      (POWERDOWN) */
    { 0x155314, 0x2C8500D0 },   /* cmpwi cr1,r5,208 */
    { 0x155324, 0x38000011 },   /* li    r0,17      (RESET_SYSTEM) */
    { 0x152338, 0x38A0007E },   /* cuda_restart: li r5,126 */
    { 0x152360, 0x38A000D0 },   /* cuda_restart: li r5,208 */
    { 0x1522fc, 0x3D20002D },   /* lis r9,45 */
    { 0x152300, 0x806919B8 },   /* lwz r3,6584(r9)  power controller */
};
#define K_RTC_SITE   0xb5718
#define K_RTC_STOCK  0x41850010 /* bt cr1.gt,0xb5728 */
#define K_RTC_TRUST  0x41850084 /* bt cr1.gt,0xb579c */

static int kernel_matches(void)
{
    unsigned i;
    for (i = 0; i < sizeof(kCheck) / sizeof(kCheck[0]); i++)
        if (*(volatile unsigned *)kCheck[i].addr != kCheck[i].insn)
            return 0;
    return 1;
}

/*
 * The real-mode routine.  Position independent; copied into a wired page
 * and entered with rfi (MSR = ME only: no translation, no interrupts).
 * It reads its parameters from words 1 to 3 of itself, clears the BATs
 * (unless word 3 is 0, a diagnostic setting), and sends a Cuda packet
 * [1, cmd] by polling:
 *   - end any transfer in progress (TIP and TACK negated), short delay;
 *   - shift register to output, SR = 1, assert TIP (byte 0);
 *   - wait for the shift-register flag, SR = cmd, toggle TACK (byte 1);
 *   - wait, negate TIP (end of packet: QEMU acts on it now), SR to input;
 *   - spin until QEMU resets or exits.
 * Each wait gives up after a bounded number of polls, so a missing flag
 * cannot stop the packet from being completed.
 */
asm(
"	.text\n"
"	.align 2\n"
"	.globl _qp_rm_start\n"
"_qp_rm_start:\n"
"	b	Lqp_code\n"
"	.long	0\n"                    /* +4: VIA physical address */
"	.long	0\n"                    /* +8: Cuda command */
"	.long	0\n"                    /* +12: clear the BATs if not 0 */
"Lqp_code:\n"
"	bl	Lqp_here\n"
"Lqp_here:\n"
"	mflr	r5\n"                   /* r5 = start + 20 */
"	lwz	r3,-16(r5)\n"
"	lwz	r4,-12(r5)\n"
"	lwz	r6,-8(r5)\n"
"	cmpwi	r6,0\n"
"	beq	Lqp_nobat\n"
"	li	r0,0\n"
"	mtspr	528,r0\n"
"	mtspr	529,r0\n"
"	mtspr	530,r0\n"
"	mtspr	531,r0\n"
"	mtspr	532,r0\n"
"	mtspr	533,r0\n"
"	mtspr	534,r0\n"
"	mtspr	535,r0\n"
"	mtspr	536,r0\n"
"	mtspr	537,r0\n"
"	mtspr	538,r0\n"
"	mtspr	539,r0\n"
"	mtspr	540,r0\n"
"	mtspr	541,r0\n"
"	mtspr	542,r0\n"
"	mtspr	543,r0\n"
"	isync\n"
"Lqp_nobat:\n"
"	lbz	r6,0(r3)\n"
"	ori	r6,r6,0x30\n"
"	stb	r6,0(r3)\n"
"	eieio\n"
"	lis	r7,4\n"
"	mtctr	r7\n"
"Lqp_d1:\n"
"	lbz	r8,0x1A00(r3)\n"
"	bdnz	Lqp_d1\n"
"	lbz	r6,0x1400(r3)\n"
"	lbz	r6,0x1600(r3)\n"
"	ori	r6,r6,0x1C\n"
"	stb	r6,0x1600(r3)\n"
"	eieio\n"
"	li	r6,1\n"
"	stb	r6,0x1400(r3)\n"
"	eieio\n"
"	lbz	r6,0(r3)\n"
"	andi.	r6,r6,0xDF\n"
"	stb	r6,0(r3)\n"
"	eieio\n"
"	lis	r7,4\n"
"	mtctr	r7\n"
"Lqp_w1:\n"
"	lbz	r8,0x1A00(r3)\n"
"	andi.	r8,r8,4\n"
"	bne	Lqp_s1\n"
"	bdnz	Lqp_w1\n"
"Lqp_s1:\n"
"	stb	r4,0x1400(r3)\n"
"	eieio\n"
"	lbz	r6,0(r3)\n"
"	xori	r6,r6,0x10\n"
"	stb	r6,0(r3)\n"
"	eieio\n"
"	lis	r7,4\n"
"	mtctr	r7\n"
"Lqp_w2:\n"
"	lbz	r8,0x1A00(r3)\n"
"	andi.	r8,r8,4\n"
"	bne	Lqp_s2\n"
"	bdnz	Lqp_w2\n"
"Lqp_s2:\n"
"	lbz	r6,0(r3)\n"
"	ori	r6,r6,0x30\n"
"	stb	r6,0(r3)\n"
"	eieio\n"
"	lbz	r6,0x1600(r3)\n"
"	andi.	r6,r6,0xEF\n"
"	stb	r6,0x1600(r3)\n"
"	eieio\n"
"Lqp_spin:\n"
"	b	Lqp_spin\n"
"	.globl _qp_rm_end\n"
"_qp_rm_end:\n"
);
extern char qp_rm_start[], qp_rm_end[];

typedef id (*SendMiscIMP)(id, SEL, int, int, void *, void *, int, int, void *);

static int qpStarted = 0;
static int qpDebug = 1;
static int qpTakeRestart = 1;
static int qpTakePowerOff = 0;
static int qpClearBATs = 1;           /* "Clear BATs" = "No" only to show why it is needed */
static unsigned int qpViaPA = 0;        /* physical address of the Cuda VIA */
static unsigned int qpRoutineVA = 0, qpRoutinePA = 0, qpRoutineLen = 0;
static SendMiscIMP qpOrigSendMisc = 0;

/* Leave the kernel for good: real mode, BATs cleared, Cuda command sent. */
static void qp_direct(int cudaCmd)
{
    unsigned int msr;
    unsigned int *params = (unsigned int *)(qpRoutineVA + 4);

    params[0] = qpViaPA;
    params[1] = (unsigned int)cudaCmd;
    params[2] = (unsigned int)qpClearBATs;
    __asm__ __volatile__("dcbst 0,%0\n\tsync" : : "r"(params) : "memory");
    __asm__ __volatile__("mfmsr %0" : "=r"(msr));
    msr &= ~0x8000;                                 /* EE off */
    __asm__ __volatile__("mtmsr %0\n\tisync" : : "r"(msr) : "memory");
    __asm__ __volatile__(
        "mtsrr0 %0\n\t"
        "mtsrr1 %1\n\t"
        "sync\n\t"
        "rfi"
        : : "r"(qpRoutinePA), "r"(0x1000) : "memory");
    for (;;)
        ;
}

/* Replacement for -[AppleCuda sendMiscCommand:::::::] */
static id qp_sendMisc(id self, SEL _cmd, int cmd, int len, void *data,
                      void *reply, int a5, int a6, void *callback)
{
    unsigned int msr;

    /* the trap handler can also call powermac_reboot(), with interrupts
     * off; log only from the normal shutdown path */
    __asm__ __volatile__("mfmsr %0" : "=r"(msr));
    if (cmd == KCMD_RESTART && qpTakeRestart) {
        if (msr & 0x8000) {
            IOLog(QPP "restart: clearing the BATs and sending Cuda RESET_SYSTEM directly\n");
            IODelay(200000);    /* let the console catch up */
        }
        qp_direct(CUDA_CMD_RESET);
    }
    if (cmd == KCMD_SHUTDOWN && qpTakePowerOff) {
        if (msr & 0x8000) {
            IOLog(QPP "power off: sending Cuda POWERDOWN directly\n");
            IODelay(200000);
        }
        qp_direct(CUDA_CMD_POWERDOWN);
    }
    return qpOrigSendMisc(self, _cmd, cmd, len, data, reply, a5, a6, callback);
}

static const char *table_str(IOConfigTable *t, const char *key)
{
    return t ? [t valueForStringKey:key] : 0;
}

static int table_yes(IOConfigTable *t, const char *key, int def)
{
    const char *s = table_str(t, key);
    int r;
    if (s == 0) return def;
    r = (s[0] == 'Y' || s[0] == 'y') ? 1 : 0;
    [t freeString:s];
    return r;
}

static const char *dtstr(DTEntry e, const char *n)
{
    void *p; int sz;
    if (DTGetProperty(e, n, &p, &sz) != kDTSuccess || sz < 1 || ((char *)p)[sz - 1]) return "-";
    return (const char *)p;
}

static int name_is(DTEntry e, const char *want)
{
    const char *n = dtstr(e, "name");
    int i;
    for (i = 0; want[i]; i++)
        if (n[i] != want[i]) return 0;
    return n[i] == 0;
}

/* Is any node in the tree named "QEMU,..."?  (OpenBIOS names QEMU's
 * devices that way, e.g. "QEMU,VGA"; Apple firmware never does.) */
static int has_qemu_node(DTEntry e, int depth)
{
    DTEntryIterator it; DTEntry c; const char *n; int r = 0;
    n = dtstr(e, "name");
    if (n[0] == 'Q' && n[1] == 'E' && n[2] == 'M' && n[3] == 'U' && n[4] == ',')
        return 1;
    if (depth > 6 || DTCreateEntryIterator(e, &it) != kDTSuccess) return 0;
    while (!r && DTIterateEntries(it, &c) == kDTSuccess && c != 0)
        r = has_qemu_node(c, depth + 1);
    DTDisposeEntryIterator(it);
    return r;
}

static int firmware_is_openbios(char *model, int max)
{
    DTEntry e, root;
    void *p;
    int sz, i;

    model[0] = 0;
    if (DTLookupEntry(0, "/openprom", &e) == kDTSuccess &&
        DTGetProperty(e, "model", &p, &sz) == kDTSuccess && sz > 0) {
        for (i = 0; i < sz && i < max - 1 && ((char *)p)[i]; i++)
            model[i] = ((char *)p)[i];
        model[i] = 0;
        if (strstr(model, "OpenBIOS") != 0)
            return 1;
    }
    return DTLookupEntry(0, "/", &root) == kDTSuccess && has_qemu_node(root, 0);
}

/*
 * Find the Cuda's VIA: the "via-cuda" node's "reg" offset added to the
 * first 32-bit memory entry of its parent's "assigned-addresses" (the
 * mac-io cell's BAR).
 */
static int find_via(DTEntry e, DTEntry parent, int depth, unsigned int *pa)
{
    DTEntryIterator it; DTEntry c; int r = 0;

    if (parent && name_is(e, "via-cuda")) {
        unsigned int *reg, *aa;
        int rsz, asz, i;
        if (DTGetProperty(e, "reg", (void **)&reg, &rsz) != kDTSuccess || rsz < 8) {
            IOLog(QPP "via-cuda has no usable \"reg\"\n");
            return -1;
        }
        if (DTGetProperty(parent, "assigned-addresses", (void **)&aa, &asz) != kDTSuccess || asz < 20) {
            IOLog(QPP "the parent of via-cuda (%s) has no usable \"assigned-addresses\"\n", dtstr(parent, "name"));
            return -1;
        }
        for (i = 0; i + 5 <= asz / 4; i += 5) {
            if (((aa[i] >> 24) & 3) == 2) {             /* 32-bit memory space */
                if (reg[0] >= aa[i + 4]) {
                    IOLog(QPP "via-cuda reg %08x lies outside the parent's BAR (size %08x)\n", reg[0], aa[i + 4]);
                    return -1;
                }
                *pa = aa[i + 2] + reg[0];
                if (qpDebug >= 2)
                    IOLog(QPP "via-cuda: parent %s BAR %08x size %08x, reg %08x\n",
                          dtstr(parent, "name"), aa[i + 2], aa[i + 4], reg[0]);
                return 1;
            }
        }
        IOLog(QPP "the parent of via-cuda has no 32-bit memory BAR\n");
        return -1;
    }
    if (depth > 6 || DTCreateEntryIterator(e, &it) != kDTSuccess) return 0;
    while (r == 0 && DTIterateEntries(it, &c) == kDTSuccess && c != 0)
        r = find_via(c, e, depth + 1, pa);
    DTDisposeEntryIterator(it);
    return r;
}

/* Read-only look at the VIA through an uncached mapping: port B must have
 * TIP and TACK as outputs and TREQ as input, as the Cuda driver sets it. */
static int via_looks_right(unsigned int pa, unsigned int *dirb, unsigned int *b)
{
    unsigned int va = 0, page = pa & ~(page_size - 1);
    volatile unsigned char *via;

    if (kmem_alloc_pageable(kernel_map, &va, page_size) != 0 || va == 0)
        return 0;
    pmap_map_bd(va, page, page + page_size, VM_PROT_RW);
    via = (volatile unsigned char *)(va + (pa - page));
    *dirb = via[VIA_DIRB];
    *b = via[VIA_B];
    /* the mapping is left in place (pmap_map_bd mappings are permanent) */
    return (*dirb & (CUDA_TIP | CUDA_TACK | CUDA_TREQ)) == (CUDA_TIP | CUDA_TACK);
}

static int prepare_routine(void)
{
    unsigned int va = 0, len = (unsigned int)(qp_rm_end - qp_rm_start), i;

    if (len == 0 || len > 1024 || (len & 3)) {
        IOLog(QPP "real-mode routine has an odd size (%u)\n", len);
        return 0;
    }
    if (kmem_alloc_wired(kernel_map, &va, page_size) != 0 || va == 0) {
        IOLog(QPP "kmem_alloc_wired failed\n");
        return 0;
    }
    bcopy(qp_rm_start, (void *)va, len);
    for (i = 0; i < len; i += 32)
        __asm__ __volatile__("dcbst 0,%0" : : "r"(va + i) : "memory");
    __asm__ __volatile__("sync" : : : "memory");
    for (i = 0; i < len; i += 32)
        __asm__ __volatile__("icbi 0,%0" : : "r"(va + i) : "memory");
    __asm__ __volatile__("sync\n\tisync" : : : "memory");
    qpRoutineVA = va;
    qpRoutineLen = len;
    qpRoutinePA = kvtophys(va);
    if (qpRoutinePA == 0 || (qpRoutinePA & (page_size - 1))) {
        IOLog(QPP "no usable physical address for the routine page (va %08x pa %08x)\n", va, qpRoutinePA);
        return 0;
    }
    return 1;
}

/* Once, at load: Cuda clock against kernel clock (informational only). */
static void report_clock(void)
{
    struct timeval tv;
    unsigned int rtc;
    unsigned int site = *(volatile unsigned *)K_RTC_SITE;

    rtc = get_unix_time_of_day();
    microtime(&tv);
    IOLog(QPP "clock: Cuda (after time zone) %u, kernel %ld, difference %ld s; "
          "rtc-trust kernel patch: %s\n", rtc, (long)tv.tv_sec, (long)rtc - (long)tv.tv_sec,
          site == K_RTC_TRUST ? "present" : site == K_RTC_STOCK ? "absent" : "unknown kernel");
}

@implementation QEMUPower

+ (IODeviceStyle)deviceStyle
{
    return IO_PseudoDevice;
}

+ (BOOL)probe:(IODeviceDescription *)desc
{
    IOConfigTable *t = [desc configTable];
    QEMUPower *inst;
    char model[64];
    const char *s;
    int isQemu, probeOnly, r;
    Class cudaClass, pmuClass;
    Method m;
    id pmu;
    unsigned int dirb = 0, b = 0;

    if ((s = table_str(t, "Debug Level"))) {
        qpDebug = (int)strtol(s, 0, 10);
        [t freeString:s];
    }
    qpTakeRestart = table_yes(t, "Restart", 1);
    if ((s = table_str(t, "Power Off"))) {
        qpTakePowerOff = (s[0] == 'D' || s[0] == 'd');
        [t freeString:s];
    }
    probeOnly = table_yes(t, "Probe Only", 0);
    qpClearBATs = table_yes(t, "Clear BATs", 1);
    isQemu = firmware_is_openbios(model, sizeof(model));
    IOLog(QPP "probe: version " QP_VERSION ", firmware model '%s'%s\n", model,
          isQemu ? " (QEMU)" : "");
    if (qpStarted) {
        IOLog(QPP "already installed\n");
        return NO;
    }
    if (!isQemu && table_yes(t, "Require OpenBIOS", 1)) {
        IOLog(QPP "firmware is not OpenBIOS; declining (set \"Require OpenBIOS\" = \"No\" to override)\n");
        return NO;
    }
    if (!kernel_matches()) {
        IOLog(QPP "this is not the kernel-190.1 Cuda code this module was written for; declining\n");
        return NO;
    }
    if (qpDebug >= 1)
        report_clock();

    cudaClass = (Class)objc_getClass("AppleCuda");
    pmu = *(id *)K_PMU_OBJ;
    pmuClass = pmu ? *(Class *)pmu : 0;
    if (cudaClass == 0 || pmuClass != cudaClass) {
        IOLog(QPP "the kernel's power controller is not AppleCuda (class %s); declining\n",
              pmuClass ? pmuClass->name : "none");
        return NO;
    }
    m = class_getInstanceMethod(cudaClass, sel_getUid("sendMiscCommand:::::::"));
    if (m == 0 || (unsigned int)m->method_imp != K_SENDMISC_IMP) {
        IOLog(QPP "AppleCuda -sendMiscCommand::::::: is not the expected code (%08x); declining\n",
              m ? (unsigned int)m->method_imp : 0);
        return NO;
    }
    {
        DTEntry root;
        r = DTLookupEntry(0, "/", &root) == kDTSuccess ? find_via(root, 0, 0, &qpViaPA) : 0;
    }
    if (r <= 0) {
        IOLog(QPP "no via-cuda node with a usable address; declining\n");
        return NO;
    }
    if (!via_looks_right(qpViaPA, &dirb, &b)) {
        IOLog(QPP "VIA at %08x does not look like the Cuda's (DIRB %02x, B %02x); declining\n",
              qpViaPA, dirb, b);
        return NO;
    }
    IOLog(QPP "Cuda VIA at %08x (DIRB %02x, B %02x); restart: %s, power off: %s%s\n", qpViaPA,
          dirb, b, qpTakeRestart ? "direct" : "kernel", qpTakePowerOff ? "direct" : "kernel",
          qpClearBATs ? "" : " (diagnostic: BATs NOT cleared)");
    if (probeOnly) {
        IOLog(QPP "\"Probe Only\" = \"Yes\": nothing changed; declining\n");
        return NO;
    }
    if (!qpTakeRestart && !qpTakePowerOff) {
        IOLog(QPP "nothing to take over (\"Restart\" = \"No\", \"Power Off\" = \"Kernel\"); declining\n");
        return NO;
    }
    if (!prepare_routine())
        return NO;
    if (qpDebug >= 2)
        IOLog(QPP "real-mode routine: %u bytes at va %08x pa %08x\n", qpRoutineLen, qpRoutineVA, qpRoutinePA);

    qpOrigSendMisc = (SendMiscIMP)m->method_imp;
    m->method_imp = (IMP)qp_sendMisc;
    _objc_flush_caches(cudaClass);
    qpStarted = 1;

    inst = [self alloc];
    [inst initFromDeviceDescription:desc];
    [inst setName:"QEMUPower0"];
    [inst setDeviceKind:"Other"];
    [inst registerDevice];
    IOLog(QPP "installed: AppleCuda -sendMiscCommand::::::: now goes through this module\n");
    return YES;
}

@end
