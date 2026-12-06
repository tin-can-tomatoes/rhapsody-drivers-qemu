/* SPDX-License-Identifier: MIT */
/*
 * qsndtest - test signals for the QEMUES1370 sound driver, played through
 * the system's normal sound path (SoundKit -> "sound" port -> IOAudio).
 *
 * Copyright (c) 2026 tomatoes
 *
 *   qsndtest                      1 kHz tone, 3 s, both channels, peak 8192
 *   qsndtest -f 440 -t 5 -a 16000 frequency (Hz), length (s, up to 300), peak (1..32767)
 *   qsndtest -c 1                 left channel only (2 = right only, 3 = both)
 *   qsndtest -r                   left: the tone; right: a sample counter that goes up
 *                                 by one every frame (for gap/repeat/byte-order checks;
 *                                 meaningful only at 0 dB attenuation)
 *   qsndtest -v L R               SNDSetVolume(L, R) before playing (and print the volume)
 *   qsndtest -V                   only print SNDGetVolume / SNDGetMute
 *   qsndtest -n                   do not play (useful with -v / -V)
 *   qsndtest FILE.snd             play a sound file
 *
 * Build in Rhapsody (developer tools installed):
 *   cc -O -o qsndtest qsndtest.c -F/System/Library/PrivateFrameworks -framework SoundKit
 *
 * Rhapsody ships no SoundKit headers; the declarations below follow the
 * NeXTSTEP 3 SoundKit C API that the framework exports.
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>

typedef struct {
    int  magic;
    int  dataLocation;
    int  dataSize;
    int  dataFormat;
    int  samplingRate;
    int  channelCount;
    char info[4];
} SNDSoundStruct;

#define SND_MAGIC            0x2e736e64     /* ".snd" */
#define SND_FORMAT_LINEAR_16 3

typedef int (*SNDNotificationFun)(SNDSoundStruct *s, int tag, int err);
extern int SNDReadSoundfile(const char *path, SNDSoundStruct **s);
extern int SNDStartPlaying(SNDSoundStruct *s, int tag, int priority, int preempt,
                           SNDNotificationFun beginFun, SNDNotificationFun endFun);
extern int SNDWait(int tag);
extern int SNDSetVolume(int left, int right);
extern int SNDGetVolume(int *left, int *right);
extern int SNDGetMute(int *speakerOn);

static SNDSoundStruct *signal_make(double secs, double freq, int amp, int mask, int counter)
{
    int frames = (int)(secs * 44100.0), i, fade = counter ? 0 : 441;
    SNDSoundStruct *s;
    short *p;
    double w = 2.0 * 3.14159265358979323846 * freq / 44100.0;

    s = (SNDSoundStruct *)malloc(sizeof(SNDSoundStruct) + frames * 4);
    if (s == NULL)
        return NULL;
    memset(s, 0, sizeof(*s));
    s->magic = SND_MAGIC;
    s->dataLocation = sizeof(SNDSoundStruct);
    s->dataSize = frames * 4;
    s->dataFormat = SND_FORMAT_LINEAR_16;
    s->samplingRate = 44100;
    s->channelCount = 2;
    p = (short *)((char *)s + s->dataLocation);
    for (i = 0; i < frames; i++) {
        double v = amp * sin(w * i);
        if (fade && i < fade) v = v * i / fade;
        if (fade && frames - i < fade) v = v * (frames - i) / fade;
        p[2 * i] = (mask & 1) ? (short)v : 0;
        if (counter)
            p[2 * i + 1] = (short)(i & 0xffff);
        else
            p[2 * i + 1] = (mask & 2) ? (short)v : 0;
    }
    return s;
}

static void show_volume(const char *when)
{
    int l = -1, r = -1, on = -1;
    int e1 = SNDGetVolume(&l, &r), e2 = SNDGetMute(&on);
    printf("qsndtest: volume %s: left %d right %d (err %d), speaker-on %d (err %d)\n",
           when, l, r, e1, on, e2);
}

static int play(SNDSoundStruct *s, const char *what)
{
    int err;

    printf("qsndtest: playing %s: %d Hz, %d channel(s), format %d, %d bytes\n", what,
           s->samplingRate, s->channelCount, s->dataFormat, s->dataSize);
    fflush(stdout);
    err = SNDStartPlaying(s, 1, 5, 0, NULL, NULL);
    if (err != 0) {
        printf("qsndtest: SNDStartPlaying failed, error %d\n", err);
        return 1;
    }
    err = SNDWait(1);
    printf("qsndtest: done (SNDWait returned %d)\n", err);
    return 0;
}

int main(int argc, char **argv)
{
    double secs = 3.0, freq = 1000.0;
    int amp = 8192, mask = 3, counter = 0, setvol = 0, vl = 0, vr = 0, noplay = 0, i, err;
    SNDSoundStruct *s;
    const char *file = NULL;
    char what[80];

    for (i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "-t") && i + 1 < argc) secs = atof(argv[++i]);
        else if (!strcmp(argv[i], "-f") && i + 1 < argc) freq = atof(argv[++i]);
        else if (!strcmp(argv[i], "-a") && i + 1 < argc) amp = atoi(argv[++i]);
        else if (!strcmp(argv[i], "-c") && i + 1 < argc) mask = atoi(argv[++i]) & 3;
        else if (!strcmp(argv[i], "-r")) counter = 1;
        else if (!strcmp(argv[i], "-v") && i + 2 < argc) { setvol = 1; vl = atoi(argv[++i]); vr = atoi(argv[++i]); }
        else if (!strcmp(argv[i], "-V")) noplay = 2;
        else if (!strcmp(argv[i], "-n")) noplay = 1;
        else if (argv[i][0] == '-') {
            fprintf(stderr, "usage: qsndtest [-t s] [-f Hz] [-a peak] [-c 1|2|3] [-r] [-v L R] [-V] [-n] [file.snd]\n");
            return 2;
        } else
            file = argv[i];
    }
    if (setvol || noplay == 2)
        show_volume("before");
    if (setvol) {
        err = SNDSetVolume(vl, vr);
        printf("qsndtest: SNDSetVolume(%d, %d) returned %d\n", vl, vr, err);
        show_volume("after");
    }
    if (noplay)
        return 0;
    if (file) {
        err = SNDReadSoundfile(file, &s);
        if (err != 0) {
            printf("qsndtest: cannot read %s (error %d)\n", file, err);
            return 1;
        }
        return play(s, file);
    }
    if (amp < 1) amp = 1;
    if (amp > 32767) amp = 32767;
    if (secs < 0.1) secs = 0.1;
    if (secs > 300) secs = 300;
    s = signal_make(secs, freq, amp, mask, counter);
    if (s == NULL) {
        printf("qsndtest: out of memory\n");
        return 1;
    }
    sprintf(what, "%.0f Hz tone, %.1f s, peak %d, channels %d%s", freq, secs, amp, mask,
            counter ? ", counter in right" : "");
    return play(s, what);
}
