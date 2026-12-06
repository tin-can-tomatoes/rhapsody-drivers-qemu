/*
 * QEMUVirtioNet.m - see QEMUVirtioNet.h.
 *
 * Queues (virtio 1.0 spec 5.1.2): 0 = receiveq, 1 = transmitq.
 * Features: only VIRTIO_NET_F_MAC (5) besides VIRTIO_F_VERSION_1; no
 * checksum/GSO offloads, no mergeable rx buffers, no control queue, so every
 * received buffer holds one whole frame behind a 12-byte virtio_net_hdr
 * (spec 5.1.6: num_buffers is present when VERSION_1 is negotiated).
 */

#import "QEMUVirtioNet.h"
#import <driverkit/generalFuncs.h>
#import <driverkit/IOConfigTable.h>
#import <net/netbuf.h>
#import <net/etherdefs.h>

extern long strtol(const char *s, char **end, int base);
extern void bzero(void *p, unsigned int n);
extern void bcopy(const void *src, void *dst, unsigned int n);

@interface Object (VNPCIDevice)
- (int)configReadLong:(unsigned int)offset value:(unsigned int *)value;
- (int)configWriteLong:(unsigned int)offset value:(unsigned int)value;
@end

#define VIRTIO_NET_F_MAC 5

static int vnAttached = 0;
static int vnPromisc = 0;

static int pciRead(void *ctx, vp_u32 off, vp_u32 *v) { return [(id)ctx configReadLong:off value:v]; }
static int pciWrite(void *ctx, vp_u32 off, vp_u32 v) { return [(id)ctx configWriteLong:off value:v]; }

static int table_int(IOConfigTable *t, const char *key, int def, int lo, int hi)
{
    const char *s; char *end; long v; int r = def;
    if (t == nil) return def;
    s = [t valueForStringKey:key];
    if (s == 0) return def;
    v = strtol(s, &end, 10);
    if (end != s && v >= lo && v <= hi) r = (int)v;
    [t freeString:s];
    return r;
}

static __inline__ vp_u32 slotVA(vp_u32 *va, int slot) { return va[slot / 2] + (slot & 1) * VN_BUFSZ; }

@implementation QEMUVirtioNet

+ (IODeviceStyle)deviceStyle
{
    return IO_DirectDevice;
}

+ (BOOL)probe:(IODeviceDescription *)desc
{
    QEMUVirtioNet *n;

    IOLog(VNP "probe: version " VN_VERSION " built " __DATE__ " " __TIME__ "\n");
    if (vnAttached) {
        IOLog(VNP "only one adapter is supported; declining\n");
        return NO;
    }
    if (![desc respondsTo:@selector(configReadLong:value:)]) {
        IOLog(VNP "not a PCI device description; declining\n");
        return NO;
    }
    n = [self alloc];
    if ([n initFromDeviceDescription:desc] == nil)
        return NO;
    vnAttached = 1;
    return YES;
}

- initFromDeviceDescription:(IODeviceDescription *)desc
{
    IOConfigTable *t = [desc configTable];
    vp_u32 got = 0;
    int i, ok;

    pollMs = table_int(t, "Poll Interval", 5, 1, 100);
    debug = table_int(t, "Debug Level", 1, 0, 3);

    bzero(&dev, sizeof(dev));
    dev.ctx = desc; dev.cfgRead = pciRead; dev.cfgWrite = pciWrite;
    dev.log = (vp_log_fn)IOLog; dev.prefix = VNP;
    if (!vp_attach(&dev))
        return nil;                     /* nothing allocated yet */
    if (dev.type != 1) {
        IOLog(VNP "virtio device type %d is not a network device; declining\n", dev.type);
        return nil;
    }

    if ([super initFromDeviceDescription:desc] == nil)
        return nil;

    vp_reset(&dev);
    vp_set_status(&dev, VP_S_ACKNOWLEDGE);
    vp_set_status(&dev, VP_S_ACKNOWLEDGE | VP_S_DRIVER);
    ok = vp_negotiate(&dev, 1 << VIRTIO_NET_F_MAC, &got)
      && vq_setup(&dev, &rxq, 0, VN_QSIZE)
      && vq_setup(&dev, &txq, 1, VN_QSIZE);
    for (i = 0; ok && i < VN_PAGES; i++)
        ok = vp_alloc_page(&rxVA[i], &rxPA[i]) && vp_alloc_page(&txVA[i], &txPA[i]);
    if (!ok) {
        vp_set_status(&dev, VP_S_FAILED);
        IOLog(VNP "virtio setup failed; declining (device left FAILED)\n");
        return nil;                     /* partial object leaked on purpose */
    }
    nrx = rxq.size; ntx = txq.size;

    if ((got & (1 << VIRTIO_NET_F_MAC)) && dev.devcfg)
        for (i = 0; i < 6; i++) mac.ea_byte[i] = vp_cfg8(&dev, i);
    else {
        static const unsigned char def[6] = { 0x52, 0x54, 0x00, 0x12, 0x34, 0x99 };
        for (i = 0; i < 6; i++) mac.ea_byte[i] = def[i];
    }

    for (i = 0; i < nrx; i++)
        vq_post(&rxq, i, (rxPA[i / 2] + (i & 1) * VN_BUFSZ), VN_BUFSZ, 1);
    txFree = 0;
    for (i = ntx - 1; i >= 0; i--) txFreeList[txFree++] = i;

    vp_set_status(&dev, vp_get_status(&dev) | VP_S_DRIVER_OK);
    vq_kick(&rxq);

    txQueue = [[IONetbufQueue alloc] initWithMaxCount:256];
    IOLog(VNP "MAC %02x:%02x:%02x:%02x:%02x:%02x, rx %d / tx %d buffers, polled every %u ms, status %02x\n",
          mac.ea_byte[0], mac.ea_byte[1], mac.ea_byte[2], mac.ea_byte[3], mac.ea_byte[4],
          mac.ea_byte[5], nrx, ntx, pollMs, vp_get_status(&dev));

    ready = YES;
    [self resetAndEnable:NO];
    network = [super attachToNetworkWithAddress:mac];
    return self;
}

- (BOOL)resetAndEnable:(BOOL)enable
{
    [self clearTimeout];
    [self setRunning:enable];
    if (enable && ready)
        [self setRelativeTimeout:pollMs];
    return YES;
}

/* ---- transmit ---- */

- (void)reclaimTx
{
    int slot;
    vp_u32 len;
    while ((slot = vq_get(&txq, &len)) >= 0)
        if (txFree < VN_QSIZE)
            txFreeList[txFree++] = slot;
}

- (BOOL)sendOne:(netbuf_t)pkt
{
    int slot;
    unsigned len;
    vp_u32 va, pa;

    if (txFree == 0)
        return NO;
    len = nb_size(pkt);
    if (len > VN_BUFSZ - VN_HDRLEN)
        len = VN_BUFSZ - VN_HDRLEN;
    slot = txFreeList[--txFree];
    va = slotVA(txVA, slot);
    pa = txPA[slot / 2] + (slot & 1) * VN_BUFSZ;
    bzero((void *)va, VN_HDRLEN);           /* flags 0, GSO_NONE */
    bcopy(nb_map(pkt), (void *)(va + VN_HDRLEN), len);
    vq_post(&txq, slot, pa, VN_HDRLEN + len, 0);
    nb_free(pkt);
    txCount++;
    if (network) [network incrementOutputPackets];
    return YES;
}

- (void)serviceTxQueue
{
    netbuf_t p;
    int sent = 0;
    [self reclaimTx];
    while (txFree > 0 && [txQueue count] > 0 && (p = [txQueue dequeue]) != 0) {
        [self sendOne:p];
        sent++;
    }
    if (sent) vq_kick(&txq);
}

- (void)transmit:(netbuf_t)pkt
{
    if (pkt == 0) return;
    if (![self isRunning]) { nb_free(pkt); return; }
    [self serviceTxQueue];
    if ([txQueue count] > 0 || ![self sendOne:pkt]) {
        if ([txQueue count] < [txQueue maxCount]) { [txQueue enqueue:pkt]; txQueued++; }
        else { nb_free(pkt); if (network) [network incrementOutputErrors]; }
    } else
        vq_kick(&txq);
    [self pollReceive];                     /* cheap: answers often arrive quickly */
}

/* ---- receive ---- */

- (void)pollReceive
{
    int slot, got = 0;
    vp_u32 len, va;
    unsigned flen;
    netbuf_t nb;
    ether_header_t *eh;

    while ((slot = vq_get(&rxq, &len)) >= 0) {
        got++;
        va = slotVA(rxVA, slot);
        if (len > VN_HDRLEN + 14 && len <= VN_BUFSZ) {
            flen = len - VN_HDRLEN;
            if (flen > ETHERMAXPACKET) flen = ETHERMAXPACKET;
            eh = (ether_header_t *)(va + VN_HDRLEN);
            if (!vnPromisc && (eh->ether_dhost[0] & 1) &&
                [super isUnwantedMulticastPacket:eh]) {
                rxDrop++;
            } else if ((nb = [self allocateNetbuf]) != 0) {
                bcopy((void *)(va + VN_HDRLEN), nb_map(nb), flen);
                nb_shrink_bot(nb, nb_size(nb) - flen);
                rxCount++;
                [network handleInputPacket:nb extra:0];
            } else {
                rxDrop++;
                if (network) [network incrementInputErrors];
            }
        } else if (network)
            [network incrementInputErrors];
        vq_post(&rxq, slot, rxPA[slot / 2] + (slot & 1) * VN_BUFSZ, VN_BUFSZ, 1);
    }
    if (got) vq_kick(&rxq);
}

- (void)timeoutOccurred
{
    if (![self isRunning]) return;
    [self pollReceive];
    [self serviceTxQueue];
    [self setRelativeTimeout:pollMs];
}

- (netbuf_t)allocateNetbuf
{
    netbuf_t p = nb_alloc(ETHERMAXPACKET + 32);
    unsigned a;
    if (p) {
        a = (unsigned)nb_map(p) & 31;
        if (a) nb_shrink_top(p, 32 - a);
        nb_shrink_bot(p, nb_size(p) - ETHERMAXPACKET);
    }
    return p;
}

- (int)transmitQueueSize { return 256; }
- (int)transmitQueueCount { return [txQueue count]; }
- (int)pendingTransmitCount { return [txQueue count] + (ntx - txFree); }

- (BOOL)enablePromiscuousMode { vnPromisc = 1; return YES; }
- (void)disablePromiscuousMode { vnPromisc = 0; }
- (BOOL)enableMulticastMode { return YES; }
- (void)disableMulticastMode { }

@end
