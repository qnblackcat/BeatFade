// SPDX-License-Identifier: GPL-3.0-only
#import <AVFoundation/AVFoundation.h>
#include "core/bf_plan.h"
#include "core/bf_seam.h"

// A rendered seam, ready to play: a float WAV whose first frame is the outgoing song at seam.start.
@interface BFSeamFile : NSObject
@property (nonatomic, readonly) NSURL *url;
@property (nonatomic, readonly) bf_plan plan;
@property (nonatomic, readonly) bf_seam seam;
@property (nonatomic, readonly) double outgoingDuration;   // seconds, from the analysis
@end

// Glue between Music's queue and the C core. Songs are analysed once (Beat This! on Core ML) and cached in Music's
// Library/Application Support/BeatFade; when the playing song and the one queued after it both have an analysis, the
// transition is planned and its seam rendered to a file, off the main thread. Local, unprotected files only.
@interface BFEngine : NSObject

+ (instancetype)shared;

// From the queue hooks; cheap, any thread.
- (void)noteItem:(AVPlayerItem *)item;                                  // analyse this song (once)
- (void)linkItem:(AVPlayerItem *)item after:(AVPlayerItem *)previous;   // `item` plays after `previous`
- (AVPlayerItem *)successorOf:(AVPlayerItem *)item;

// Main thread, about every 100 ms: the item Music is playing. A new one starts the seam for it -> its successor.
- (void)musicCurrentItem:(AVPlayerItem *)item;
// A local file of the item that can be analysed (not a protected .m4p), or nil. Any thread.
- (NSString *)localPathOf:(AVPlayerItem *)item;
// The analysis of a local file (memory or cache), copied into `song` (free with bf_song_free). NO when there is none
// yet: the file is then analysed next. Any thread.
- (BOOL)copySongAtPath:(NSString *)path into:(bf_song *)song;
// Settings → Update / Rescan: looks for local files without an analysis again and analyses them (while Music is on
// screen). Any thread.
- (void)scanLibraryAgain;
// Main thread: local files in the library, analysed, failed, still to analyse (after a scan and after each analysis).
@property (nonatomic, copy) void (^onLibraryProgress)(NSUInteger total, NSUInteger analysed, NSUInteger failed, NSUInteger pending);

// Settings → Rescan: forgets every analysis and deletes the cache (songs are analysed again when they play).
- (void)forgetAnalyses;
// The transition finished or was dropped: the seam file can go.
- (void)finishedWithSeam:(BFSeamFile *)seam;
- (void)seamEnded;   // main thread: analyses and renders held back while a seam played start again

// Main thread: a seam for outgoing -> incoming is ready.
@property (nonatomic, copy) void (^onSeamReady)(AVPlayerItem *outgoing, AVPlayerItem *incoming, BFSeamFile *seam);

@end
