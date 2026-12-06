/* SPDX-License-Identifier: MIT */
/*
 * QEMUES1370.h - DriverKit IOAudio driver for QEMU's emulated Ensoniq
 * AudioPCI ES1370 ("-device ES1370"), for Rhapsody 5.6 (Mac OS X Server
 * 1.2v3) on PowerPC under QEMU's g3beige machine.
 *
 * Copyright (c) 2026 tomatoes
 *
 * Playback only: 44.1 kHz, 16-bit, stereo, through the system's normal
 * sound path (IOAudio, the "sound" port, SoundKit).  The device is polled
 * (a driver thread follows its position; IOAudio's receive timeout calls
 * -timeoutOccurred to retire blocks), so the driver works on the stock
 * kernel, where PCI interrupts do not reach drivers on g3beige.  See
 * es1370_hw.h for how the data moves.
 */

#import <driverkit/IOAudio.h>

#define ES_VERSION "1.0"

@interface QEMUES1370 : IOAudio
{
    BOOL    retirePending;      /* tells -interruptOccurred... to retire a block */
}

+ (IODeviceStyle)deviceStyle;
+ (BOOL)probe:(IODeviceDescription *)deviceDescription;

- (BOOL)reset;

- (BOOL)startDMAForChannel:(unsigned int)localChannel
                      read:(BOOL)isRead
                    buffer:(IODMABuffer)buffer
   bufferSizeForInterrupts:(unsigned int)bufferSize;
- (void)stopDMAForChannel:(unsigned int)localChannel read:(BOOL)isRead;
- (void)interruptOccurredForInput:(BOOL *)serviceInput forOutput:(BOOL *)serviceOutput;
- (void)timeoutOccurred;

- (void)updateOutputMute;
- (void)updateOutputAttenuationLeft;
- (void)updateOutputAttenuationRight;
- (void)updateInputGainLeft;
- (void)updateInputGainRight;
- (void)updateLoudnessEnhanced;

- (unsigned int)channelCount;
- (unsigned int)channelCountLimit;
- (BOOL)acceptsContinuousSamplingRates;
- (void)getSamplingRatesLow:(int *)lowRate high:(int *)highRate;
- (void)getSamplingRates:(int *)rates count:(unsigned int *)numRates;
- (void)getDataEncodings:(NXSoundParameterTag *)encodings count:(unsigned int *)numEncodings;

@end
