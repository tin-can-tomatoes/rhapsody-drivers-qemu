/*
 * QEMUTablet.h - absolute pointer driver for QEMU's virtio-tablet-pci
 * (virtio-input, virtio 1.0 modern PCI) for Rhapsody 5.6 /
 * Mac OS X Server 1.2v3 on PowerPC.
 *
 * The driver is an IOEventSource: it registers with the kernel's event
 * driver like the ADB mouse does, and posts
 *   -absolutePointerEvent:at:inProximity:
 * with positions scaled from the tablet's 0..32767 range to the current
 * workspace bounds (read from the event driver on every report, so a
 * resolution change in Monitors is followed automatically).
 * The device is polled from a kernel thread; no interrupt is used.
 */

#import <driverkit/IOEventSource.h>
#import <driverkit/IODeviceDescription.h>
#include "virtio_pci.h"

#define QT_VERSION "1.0"
#define QTP "QEMUTablet: "

@interface QEMUTablet : IOEventSource
{
@public
    vp_dev      dev;
    vp_queue    evq;
    vp_u32      bufVA, bufPA;      /* 8-byte virtio_input_event buffers */
    int         nbuf;
    int         absMinX, absMaxX, absMinY, absMaxY;
    int         rawX, rawY;        /* last absolute values from the device */
    int         buttons;           /* EV_LB / EV_RB */
    int         lastButtons;
    int         lastX, lastY;      /* last screen position posted */
    int         dirty;
    int         wheel;             /* accumulated wheel clicks (logged only) */
    unsigned    pollMs;
    int         debug;
    int         middleIsRight;
    unsigned    reports, posted;
    int         bMinX, bMaxX, bMinY, bMaxY;   /* last workspace bounds seen */
    unsigned    retryTick, reattached;
}

+ (IODeviceStyle)deviceStyle;
+ (BOOL)probe:(IODeviceDescription *)deviceDescription;
- (void)pollDevice;

@end
