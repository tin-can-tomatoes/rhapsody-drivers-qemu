#!/usr/bin/env python3
# tn.py port user pass cmd
# Minimal scriptable telnet client: logs in to the guest, runs one shell
# command, prints the whole session and exits.  It refuses every telnet
# option.  port is the host port forwarded to the guest's telnet (10023 with
# rhapsody-qemu.sh's defaults).  Use a normal user (root cannot log in over
# telnet).  Handy for driving the guest from host scripts.
import socket, sys, time
port, user, pw, cmd = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
s = socket.create_connection(('127.0.0.1', port), timeout=20)
buf = b''
def pump(t):
    global buf
    end = time.time() + t
    s.settimeout(0.5)
    while time.time() < end:
        try: d = s.recv(4096)
        except socket.timeout: continue
        if not d: break
        out = b''; i = 0
        while i < len(d):
            if d[i] == 255 and i + 2 < len(d):
                c, o = d[i+1], d[i+2]
                if c in (251, 252): s.send(bytes([255, 254, o]))   # WILL/WONT -> DONT
                elif c in (253, 254): s.send(bytes([255, 252, o])) # DO/DONT -> WONT
                i += 3
            else: out += d[i:i+1]; i += 1
        buf += out
pump(4); s.send(user.encode() + b'\r\n'); pump(3); s.send(pw.encode() + b'\r\n'); pump(6)
s.send(cmd.encode() + b'\r\n'); pump(8); s.send(b'exit\r\n'); pump(2)
print(buf.decode('latin-1'))
