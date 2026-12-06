/*
 * QEMUIdle.m - stop an idle Rhapsody 5.6 (Mac OS X Server 1.2v3) guest from
 * spinning a host CPU under QEMU.
 *
 * The kernel's idle loop (_idle_thread_continue) busy-polls; its power hook
 * PMSetCpuState() is an empty stub.  This module starts one kernel thread at
 * the lowest scheduling priority.  When it gets the CPU it applies the idle
 * loop's own "is anything runnable?" test (with interrupts off); if nothing
 * is, it sets HID0[NAP] and, in the same mtmsr that re-enables interrupts,
 * MSR[POW]: QEMU's 7xx model then halts the virtual CPU until the next
 * interrupt (decrementer tick, disk, ...).  Then it calls thread_block() so
 * a thread made runnable by that interrupt runs first.  This is the
 * nap-in-idle technique Linux uses on 6xx/7xx (ppc6xx_idle).
 *
 * Safety: it engages only when the firmware is OpenBIOS (i.e. QEMU), unless
 * the table says "Require OpenBIOS" = "No", and only on the kernel whose idle
 * loop it checked (kernel-190.1).  Nothing else is touched.
 * Side effect: the nap thread is "running" while the CPU sleeps, so tools
 * that show per-thread CPU time attribute idle time to it.
 */

#import <driverkit/IODevice.h>
#import <driverkit/IODeviceDescription.h>
#import <driverkit/IOConfigTable.h>
#import <driverkit/generalFuncs.h>

#define QIP "QEMUIdle: "
#define QI_VERSION "1.0"

typedef struct OpaqueDTEntry *DTEntry;
#define kDTSuccess 1
extern int DTLookupEntry(DTEntry searchPoint, const char *path, DTEntry *found);
extern int DTGetProperty(DTEntry entry, const char *name, void **value, int *size);
typedef struct OpaqueDTEntryIterator *DTEntryIterator;
typedef struct OpaqueDTPropertyIterator *DTPropertyIterator;
extern int DTCreateEntryIterator(DTEntry start, DTEntryIterator *iter);
extern int DTDisposeEntryIterator(DTEntryIterator iter);
extern int DTIterateEntries(DTEntryIterator iter, DTEntry *next);
extern int DTCreatePropertyIterator(DTEntry entry, DTPropertyIterator *iter);
extern int DTIterateProperties(DTPropertyIterator iter, char **name);
extern int DTDisposePropertyIterator(DTPropertyIterator iter);
extern void thread_block(void (*continuation)(void));
extern long strtol(const char *s, char **end, int base);
extern char *strstr(const char *s, const char *find);

@interface QEMUIdle : IODevice
+ (IODeviceStyle)deviceStyle;
+ (BOOL)probe:(IODeviceDescription *)deviceDescription;
@end

static int qiStarted = 0;
static int qiDebug = 1;
static volatile unsigned int qiNaps = 0, qiYields = 0;

/*
 * The idle loop of this kernel (kernel-190.1, _idle_thread_continue at
 * 0xebcec) leaves its spin when any of these is non-zero:
 *     processor->next_thread   (processor + 292)
 *     processor->runq.count    (processor + 276)
 *     *(int *)0x2a05e4         (the processor set's run-queue count)
 * where processor = *(void **)0x2a07fc.  We apply the same test before
 * napping, so the nap thread never sleeps while another thread could run.
 * The instructions that encode those addresses are checked at probe time;
 * on any other kernel the module declines.
 */
#define K_PROC_PTR   0x2a07fc
#define K_PSET_COUNT 0x2a05e4
#define K_OFF_RUNQ   276
#define K_OFF_NEXT   292
static const struct { unsigned addr, insn; } kCheck[] = {
    { 0xebd2c, 0x3D20002A },    /* lis   r9,42            */
    { 0xebd30, 0x83A907FC },    /* lwz   r29,2044(r9)     processor */
    { 0xebd44, 0x3B9D0124 },    /* addi  r28,r29,292      next_thread */
    { 0xebd48, 0x3B3D0114 },    /* addi  r25,r29,276      runq.count */
    { 0xebd60, 0x801605E4 },    /* lwz   r0,1508(r22)     pset runq.count */
    { 0xebda0, 0x80190000 },    /* lwz   r0,0(r25) */
};

static int kernel_matches(void)
{
    unsigned i;
    for (i = 0; i < sizeof(kCheck) / sizeof(kCheck[0]); i++)
        if (*(volatile unsigned *)kCheck[i].addr != kCheck[i].insn)
            return 0;
    return 1;
}

static __inline__ int nothing_runnable(void)
{
    char *proc = *(char **)K_PROC_PTR;
    if (proc == 0) return 0;
    return *(volatile int *)K_PSET_COUNT == 0 &&
           *(volatile int *)(proc + K_OFF_RUNQ) == 0 &&
           *(volatile int *)(proc + K_OFF_NEXT) == 0;
}

static void nap_if_idle(void)
{
    unsigned int hid0, msr;

    __asm__ __volatile__("mfspr %0,1008" : "=r"(hid0));
    if ((hid0 & 0x00E00000) != 0x00400000) {
        hid0 = (hid0 & ~0x00E00000) | 0x00400000;      /* NAP, not DOZE/SLEEP */
        __asm__ __volatile__("sync\n\tmtspr 1008,%0\n\tisync" : : "r"(hid0) : "memory");
    }
    __asm__ __volatile__("mfmsr %0" : "=r"(msr));
    if (!(msr & 0x8000))                /* never sleep with interrupts off */
        return;
    /* test with interrupts off; then enable them and nap in one mtmsr, so a
     * wakeup that arrives in between is not lost (QEMU does not halt when an
     * interrupt is already pending) */
    __asm__ __volatile__("mtmsr %0\n\tisync" : : "r"(msr & ~0x8000) : "memory");
    if (nothing_runnable()) {
        __asm__ __volatile__("sync\n\tmtmsr %0\n\tisync" : : "r"(msr | 0x00040000) : "memory");
        qiNaps++;
    } else {
        __asm__ __volatile__("mtmsr %0\n\tisync" : : "r"(msr) : "memory");
        qiYields++;
    }
}

static void nap_thread(void *arg)
{
    for (;;) {
        nap_if_idle();          /* halts until the next interrupt if idle */
        thread_block(0);        /* let anything runnable go first */
    }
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

static const char *dtstr(DTEntry e, const char *n)
{
    void *p; int sz;
    if (DTGetProperty(e, n, &p, &sz) != kDTSuccess || sz < 1 || ((char *)p)[sz - 1]) return "-";
    return (const char *)p;
}

/* Is any node in the tree named "QEMU,..."?  (OpenBIOS names QEMU's
 * devices that way, e.g. "QEMU,VGA"; Apple firmware never does.) */
static int has_qemu_node(DTEntry e, int depth, char *found, int max)
{
    DTEntryIterator it; DTEntry c; const char *n; int i, r = 0;
    n = dtstr(e, "name");
    if (n[0] == 'Q' && n[1] == 'E' && n[2] == 'M' && n[3] == 'U' && n[4] == ',') {
        for (i = 0; i < max - 1 && n[i]; i++) found[i] = n[i];
        found[i] = 0;
        return 1;
    }
    if (depth > 6 || DTCreateEntryIterator(e, &it) != kDTSuccess) return 0;
    while (!r && DTIterateEntries(it, &c) == kDTSuccess && c != 0)
        r = has_qemu_node(c, depth + 1, found, max);
    DTDisposeEntryIterator(it);
    return r;
}

static int firmware_is_openbios(char *model, int max)
{
    DTEntry e;
    void *p;
    int sz, i;

    model[0] = 0;
    if (DTLookupEntry(0, "/openprom", &e) != kDTSuccess)
        return 0;
    if (DTGetProperty(e, "model", &p, &sz) != kDTSuccess || sz < 1)
        return 0;
    for (i = 0; i < sz && i < max - 1 && ((char *)p)[i]; i++)
        model[i] = ((char *)p)[i];
    model[i] = 0;
    if (strstr(model, "OpenBIOS") != 0)
        return 1;
    {
        DTEntry root; char q[32];
        if (DTLookupEntry(0, "/", &root) == kDTSuccess && has_qemu_node(root, 0, q, sizeof(q))) {
            IOLog(QIP "found device node '%s': taking this as QEMU/OpenBIOS\n", q);
            return 1;
        }
    }
    return 0;
}

@implementation QEMUIdle

+ (IODeviceStyle)deviceStyle
{
    return IO_PseudoDevice;
}

+ (BOOL)probe:(IODeviceDescription *)desc
{
    IOConfigTable *t = [desc configTable];
    IOThread th;
    QEMUIdle *inst;
    char model[64];
    int isQemu;
    const char *s;

    if (t && (s = [t valueForStringKey:"Debug Level"])) {
        qiDebug = (int)strtol(s, 0, 10);
        [t freeString:s];
    }
    isQemu = firmware_is_openbios(model, sizeof(model));
    IOLog(QIP "probe: version " QI_VERSION ", firmware model '%s'\n", model);
    if (qiStarted) {
        IOLog(QIP "already running (%u naps, %u yields so far)\n", qiNaps, qiYields);
        return NO;
    }
    if (!isQemu && table_yes(t, "Require OpenBIOS", 1)) {
        IOLog(QIP "firmware is not OpenBIOS; declining (set \"Require OpenBIOS\" = \"No\" to override)\n");
        return NO;
    }
    if (!kernel_matches()) {
        IOLog(QIP "this is not the kernel-190.1 idle loop this module was written for; declining\n");
        return NO;
    }
    th = IOForkThread((IOThreadFunc)nap_thread, 0);
    IOSetThreadPriority(th, 0);
    qiStarted = 1;

    inst = [self alloc];
    [inst initFromDeviceDescription:desc];
    [inst setName:"QEMUIdle0"];
    [inst setDeviceKind:"Other"];
    [inst registerDevice];
    IOLog(QIP "nap thread started at priority 0\n");
    return YES;
}

@end
