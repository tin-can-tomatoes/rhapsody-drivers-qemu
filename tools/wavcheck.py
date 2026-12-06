#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 tomatoes
"""wavcheck.py - analyse a WAV captured with QEMU's wav audio backend
(-audiodev wav,id=snd0,path=FILE.wav) while the guest plays qsndtest signals.

  wavcheck.py FILE.wav [--freq HZ] [--from S] [--to S] [--counter] [--thresh N]

Reports the sound segments (non-silent stretches) with duration, peak and
RMS per channel, frequency (FFT peak and zero crossings) per channel, and
counts discontinuities: for a pure tone, samples that the two-sample sine
recursion x[n] = 2cos(w)x[n-1] - x[n-2] does not predict (gaps, repeated or
dropped data, byte-order noise all show up there); with --counter, every
break in the right channel's +1-per-frame counter written by qsndtest -r.
Needs Python 3 and numpy.  The WAV header's size fields may still be 0 while
QEMU runs; the data is read up to the end of the file.
"""
import sys, argparse
import numpy as np

def load(path):
    d = open(path, 'rb').read()
    if d[:4] != b'RIFF' or d[8:12] != b'WAVE':
        sys.exit('not a WAV file')
    ch = int.from_bytes(d[22:24], 'little'); rate = int.from_bytes(d[24:28], 'little')
    bits = int.from_bytes(d[34:36], 'little')
    off = d.find(b'data', 12) + 8
    if bits != 16:
        sys.exit('only 16-bit PCM')
    n = (len(d) - off) // (2 * ch)
    x = np.frombuffer(d[off:off + n * 2 * ch], dtype='<i2').astype(np.int64).reshape(n, ch)
    return x, rate

def segments(x, thresh, rate, mingap=0.05):
    loud = np.abs(x).max(axis=1) > thresh
    idx = np.flatnonzero(loud)
    if idx.size == 0:
        return []
    segs = []; s = idx[0]; p = idx[0]; gap = int(mingap * rate)
    for i in idx[1:]:
        if i - p > gap:
            segs.append((s, p + 1)); s = i
        p = i
    segs.append((s, p + 1))
    return segs

def freq_fft(v, rate):
    v = v - v.mean()
    if len(v) < 64 or not np.any(v):
        return 0.0
    n = min(len(v), 1 << 18)
    w = np.hanning(n); f = np.abs(np.fft.rfft(v[:n] * w))
    k = int(np.argmax(f[1:])) + 1
    if 1 <= k < len(f) - 1:                 # parabolic interpolation
        a, b, c = np.log(f[k - 1] + 1e-9), np.log(f[k] + 1e-9), np.log(f[k + 1] + 1e-9)
        k = k + 0.5 * (a - c) / (a - 2 * b + c)
    return k * rate / n

def freq_zc(v, rate):
    s = np.signbit(v[np.abs(v) > 0])
    zc = np.count_nonzero(s[1:] != s[:-1])
    return zc / 2.0 / (len(v) / rate) if len(v) else 0.0

def tone_breaks(v, f, rate, peak, edge):
    """positions where the sine recursion fails by more than 2 % of the peak"""
    if f <= 0 or peak <= 0:
        return np.array([], dtype=int)
    c = 2 * np.cos(2 * np.pi * f / rate)
    r = v[2:] - c * v[1:-1] + v[:-2]
    bad = np.flatnonzero(np.abs(r) > max(0.02 * peak, 8)) + 2
    bad = bad[(bad > edge) & (bad < len(v) - edge)]
    # merge neighbours (one glitch touches up to 3 samples)
    if bad.size:
        keep = np.concatenate(([True], np.diff(bad) > 3)); bad = bad[keep]
    return bad

def counter_check(r):
    d = (np.diff(r) & 0xffff)
    brk = np.flatnonzero(d != 1)
    return brk, d

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('wav'); ap.add_argument('--freq', type=float, default=0)
    ap.add_argument('--from', dest='t0', type=float, default=0); ap.add_argument('--to', dest='t1', type=float, default=0)
    ap.add_argument('--counter', action='store_true'); ap.add_argument('--thresh', type=int, default=64)
    ap.add_argument('--maxlist', type=int, default=10)
    ap.add_argument('--timeline', type=float, default=0, help='print peak per channel every N seconds and exit')
    a = ap.parse_args()
    x, rate = load(a.wav)
    i0 = max(0, int(a.t0 * rate)); i1 = int(a.t1 * rate) if a.t1 else len(x)
    x = x[i0:i1]
    print('%s: %d Hz, %d frames = %.3f s (window %.3f..%.3f s)' % (a.wav, rate, len(x), len(x) / rate, i0 / rate, (i0 + len(x)) / rate))
    if a.timeline:
        step = int(a.timeline * rate)
        for s in range(0, len(x), step):
            w = x[s:s + step]
            pk = np.abs(w).max(axis=0)
            fl = freq_fft(w[:, 0].astype(float), rate) if pk[0] > a.thresh else 0
            fr = freq_fft(w[:, 1].astype(float), rate) if pk[-1] > a.thresh else 0
            print('%8.2f s  L peak %5d (%6.0f Hz)  R peak %5d (%6.0f Hz)' % ((i0 + s) / rate, pk[0], fl, pk[-1], fr))
        return
    if a.counter:
        segs = segments(x[:, :1], a.thresh, rate)    # the tone (left) marks the stretch
    else:
        segs = segments(x, a.thresh, rate)
    print('%d segment(s) above %d' % (len(segs), a.thresh))
    for (s, e) in segs:
        seg = x[s:e]; dur = (e - s) / rate
        print('segment %.3f..%.3f s (%.3f s, %d frames)' % ((i0 + s) / rate, (i0 + e) / rate, dur, e - s))
        for c, name in enumerate(['L', 'R'][:x.shape[1]]):
            v = seg[:, c].astype(float)
            pk = np.abs(v).max(); rms = np.sqrt(np.mean(v * v))
            if a.counter and c == 1:
                brk, d = counter_check(seg[:, 1])
                print('  R counter: %d frames, %d breaks' % (len(v), brk.size))
                for b in brk[:a.maxlist]:
                    print('    break at %.4f s: %d -> %d (step %d)' % ((i0 + s + b) / rate, seg[b, 1], seg[b + 1, 1], (d[b] if d[b] < 32768 else d[b] - 65536)))
                continue
            if pk < a.thresh:
                print('  %s: silent (peak %d)' % (name, pk)); continue
            ff = freq_fft(v, rate); fz = freq_zc(v, rate)
            fref = a.freq or ff
            brk = tone_breaks(v, fref, rate, pk, int(0.012 * rate))
            print('  %s: peak %5d rms %8.1f (%.2f dBFS peak)  freq fft %.3f Hz zc %.3f Hz  sine-recursion breaks %d'
                  % (name, pk, rms, 20 * np.log10(pk / 32768.0), ff, fz, brk.size))
            for b in brk[:a.maxlist]:
                print('    break at %.4f s' % ((i0 + s + b) / rate))
        if x.shape[1] == 2:
            l = seg[:, 0].astype(float); r = seg[:, 1].astype(float)
            if np.any(l) and np.any(r) and not a.counter:
                print('  L/R correlation %.4f, peak ratio R/L %.4f' % (np.corrcoef(l, r)[0, 1], np.abs(r).max() / max(np.abs(l).max(), 1)))

if __name__ == '__main__':
    main()
