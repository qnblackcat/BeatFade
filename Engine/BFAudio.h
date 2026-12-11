// SPDX-License-Identifier: GPL-3.0-only
#import <Foundation/Foundation.h>
#import <CoreMedia/CoreMedia.h>

// Decodes [start, start + duration) of a local audio file to interleaved float32 at the given rate and channel count
// (in this process, with ExtAudioFile). duration <= 0 means to the end. nil on failure (e.g. protected content).
NSData *BFDecode(NSURL *url, double sampleRate, int channels, double start, double duration, NSError **error);

// Writes interleaved float32 frames as a WAV file (format 3, IEEE float). Returns NO on failure.
BOOL BFWriteWAV(NSURL *url, NSData *pcm, double sampleRate, int channels);
