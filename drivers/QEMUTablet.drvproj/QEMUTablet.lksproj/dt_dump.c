/*
 * dt_dump.c - log the PCI function nodes of the kernel's copy of the Open
 * Firmware device tree (name, compatible, ids, reg/assigned-addresses,
 * interrupts).  Read-only.  Used when a probe gets a description that is
 * not a PCI device, to show what the "Matching" key could bind to.
 */
#include <driverkit/generalFuncs.h>
#include "dt_dump.h"

typedef struct OpaqueDTEntry *DTEntry;
typedef struct OpaqueDTEntryIterator *DTEntryIterator;
#define kDTSuccess 1
extern int DTLookupEntry(DTEntry searchPoint, const char *path, DTEntry *found);
extern int DTGetProperty(DTEntry entry, const char *name, void **value, int *size);
extern int DTCreateEntryIterator(DTEntry start, DTEntryIterator *iter);
extern int DTDisposeEntryIterator(DTEntryIterator iter);
extern int DTIterateEntries(DTEntryIterator iter, DTEntry *next);

static const char *pfx;

static const char *str(DTEntry e, const char *n)
{
    void *p; int sz;
    if (DTGetProperty(e, n, &p, &sz) != kDTSuccess || sz < 1 || ((char *)p)[sz - 1] != 0)
        return "-";
    return (const char *)p;
}

static void words(DTEntry e, const char *n, int max)
{
    void *p; int sz, i;
    char buf[200]; int o = 0;
    if (DTGetProperty(e, n, &p, &sz) != kDTSuccess || sz < 4) return;
    for (i = 0; i < sz / 4 && i < max && o < 180; i++) {
        unsigned v = ((unsigned *)p)[i], k;
        static const char hx[] = "0123456789abcdef";
        for (k = 0; k < 8; k++) buf[o++] = hx[(v >> (28 - 4 * k)) & 15];
        buf[o++] = ' ';
    }
    buf[o] = 0;
    IOLog("%s  %s: %s\n", pfx, n, buf);
}

static void walk(DTEntry e, int depth)
{
    DTEntryIterator it; DTEntry c; void *p, *q; int sz;
    if (DTGetProperty(e, "vendor-id", &p, &sz) == kDTSuccess) {
        unsigned ven = *(unsigned *)p, dev = 0xffff;
        if (DTGetProperty(e, "device-id", &q, &sz) == kDTSuccess) dev = *(unsigned *)q;
        IOLog("%sDT node '%s' compatible '%s' vendor %04x device %04x\n", pfx,
              str(e, "name"), str(e, "compatible"), ven, dev);
        words(e, "reg", 15);
        words(e, "assigned-addresses", 15);
        words(e, "interrupts", 4);
        words(e, "AAPL,interrupts", 4);
    }
    if (depth > 6 || DTCreateEntryIterator(e, &it) != kDTSuccess) return;
    while (DTIterateEntries(it, &c) == kDTSuccess && c != 0) walk(c, depth + 1);
    DTDisposeEntryIterator(it);
}

void dt_dump_pci(const char *prefix)
{
    DTEntry root;
    pfx = prefix;
    if (DTLookupEntry(0, "/", &root) != kDTSuccess) { IOLog("%sno device tree\n", pfx); return; }
    walk(root, 0);
}
