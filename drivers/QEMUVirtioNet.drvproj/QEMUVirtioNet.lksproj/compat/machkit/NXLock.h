/*
 * Stand-in for <machkit/NXLock.h>, which <driverkit/IOEventSource.h>
 * includes but the Mac OS X Server 1.0 developer tools do not ship.
 * Only the type name is needed (IOEventSource keeps an NXLock * ivar);
 * this driver never messages the lock.
 */
#ifndef __QT_NXLOCK__
#define __QT_NXLOCK__ 1
#import <objc/Object.h>
@interface NXLock : Object
- lock;
- unlock;
@end
#endif
