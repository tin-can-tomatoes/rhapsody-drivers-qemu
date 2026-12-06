/*
 * QEMUVirtioNet.h - Ethernet driver for QEMU's virtio-net-pci (virtio 1.0
 * modern interface; transitional devices are driven through their modern
 * capabilities) for Rhapsody 5.6 / Mac OS X Server 1.2v3 on PowerPC.
 *
 * Polled: the device is told not to interrupt, and the driver services its
 * queues from IOEthernet's I/O thread every "Poll Interval" ms (and on every
 * transmit).  Packets are copied through wired bounce buffers, so no netbuf
 * ever has to be physically contiguous.  No offloads are negotiated.
 */

#import <sys/types.h>
#import <driverkit/IOEthernet.h>
#import <driverkit/IONetbufQueue.h>
#import <driverkit/IODeviceDescription.h>
#include "virtio_pci.h"

#define VN_VERSION "1.0"
#define VNP "QEMUVirtioNet: "

#define VN_QSIZE   64              /* entries per queue (<= device max) */
#define VN_BUFSZ   2048            /* bounce buffer per slot */
#define VN_HDRLEN  12              /* struct virtio_net_hdr with VERSION_1 */
#define VN_PAGES   (VN_QSIZE * VN_BUFSZ / 4096)

@interface QEMUVirtioNet : IOEthernet
{
@public
    vp_dev          dev;
    vp_queue        rxq, txq;
    vp_u32          rxVA[VN_PAGES], rxPA[VN_PAGES];
    vp_u32          txVA[VN_PAGES], txPA[VN_PAGES];
    int             txFreeList[VN_QSIZE];
    int             txFree;
    int             nrx, ntx;
    enet_addr_t     mac;
    IONetwork      *network;
    IONetbufQueue  *txQueue;
    unsigned        pollMs;
    int             debug;
    BOOL            ready;
    unsigned        rxCount, txCount, rxDrop, txQueued;
}

+ (IODeviceStyle)deviceStyle;
+ (BOOL)probe:(IODeviceDescription *)deviceDescription;
- initFromDeviceDescription:(IODeviceDescription *)deviceDescription;
- (BOOL)resetAndEnable:(BOOL)enable;
- (void)transmit:(netbuf_t)pkt;
- (void)timeoutOccurred;
- (void)pollReceive;
- (void)reclaimTx;
- (BOOL)sendOne:(netbuf_t)pkt;
- (void)serviceTxQueue;
- (netbuf_t)allocateNetbuf;
- (int)transmitQueueSize;
- (int)transmitQueueCount;
- (int)pendingTransmitCount;
- (BOOL)enablePromiscuousMode;
- (void)disablePromiscuousMode;
- (BOOL)enableMulticastMode;
- (void)disableMulticastMode;

@end
