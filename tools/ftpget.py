#!/usr/bin/env python3
# ftpget.py port user pass remotefile [upload_bytes]
# FTP throughput test against the guest through QEMU's user-mode network
# (slirp).  port is the host port forwarded to the guest's ftp (10021 with
# rhapsody-qemu.sh's defaults).  Downloads remotefile and prints MB/s; with
# upload_bytes it also uploads that many zero bytes to /tmp/up.bin in the
# guest.  Active mode: the guest dials back to 10.0.2.2, QEMU's address for
# the host, which slirp forwards to 127.0.0.1.  Use a normal user (the guest's
# ftpd refuses root).
import ftplib, socket, sys, time
port, user, pw, rf = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
f = ftplib.FTP(); f.connect('127.0.0.1', port, timeout=60); f.login(user, pw); f.sendcmd('TYPE I')
def data(cmd, payload=None):
    ls = socket.socket(); ls.bind(('127.0.0.1', 0)); ls.listen(1); p = ls.getsockname()[1]
    f.sendcmd('PORT 10,0,2,2,%d,%d' % (p >> 8, p & 255))
    f.putcmd(cmd); r = f.getresp()
    c, _ = ls.accept(); t0 = time.time(); n = 0
    if payload is None:
        while True:
            d = c.recv(65536)
            if not d: break
            n += len(d)
    else:
        c.sendall(payload); n = len(payload)
    c.close(); t = time.time() - t0; f.voidresp()
    return n, t
n, t = data('RETR ' + rf); print('download %d bytes in %.2f s = %.2f MB/s' % (n, t, n / t / 1e6))
if len(sys.argv) > 5:
    n, t = data('STOR /tmp/up.bin', b'\0' * int(sys.argv[5])); print('upload %d bytes in %.2f s = %.2f MB/s' % (n, t, n / t / 1e6))
f.quit()
