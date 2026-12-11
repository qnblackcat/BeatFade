// SPDX-License-Identifier: GPL-3.0-only
#import <AVFoundation/AVFoundation.h>

// Live transitions for catalog (Apple Music, FairPlay) songs, played by Music's own crossfade (RESEARCH.md sections 12
// and 15): nothing is decoded or rendered. For a pair outgoing A -> incoming B with Apple beats on both sides, the C
// planner (ring-out, no tempo change, then Apple's planner rules: bf_plan_apple_rules) gives the bar lines; then
//   - A's advanceTimeForOverlappedPlayback is set so that B's first beat starts at plan.t_in (B plays from its start)
//   - Music's crossfade mixes are replaced by ours: A recedes 1 -> 0.35 over [t_in, t_last] and fades out over the next
//     bar (t_stop); B comes in from silence, rises evenly in dB (-30 dB after its first sixth) to 0.7 by t_last and to 1 over the next two beats
//   - optionally (config liveSweepCut / liveSweepOpen, the sweep filter's value that cuts the bass and the one that
//     leaves the sound alone) B is bass-cut until t_last and opened over the next two beats
// Pairs without beats keep Music's own crossfade. Needs Crossfade on in Music's settings. Main thread unless noted.
@interface BFLive : NSObject

// From -[MPAVItem shouldPerformCrossFadeTransitionWith:] (any thread): Music will cross-fade `outgoing` into `incoming`.
+ (void)noteOutgoing:(id)outgoing incoming:(id)incoming;

// Music's crossfade duration for this MPAVItem, or nil to keep Music's (any thread).
+ (NSNumber *)crossfadeSecondsFor:(id)mpavItem;

// The advance time to use for `item` instead of the one Music sets, or kCMTimeInvalid to keep Music's (any thread).
+ (CMTime)advanceTimeFor:(AVPlayerItem *)item proposed:(CMTime)proposed;

+ (void)reapply:(AVPlayerItem *)item;          // the engine is done with `item`: our mix for it, if a pair uses it (main)
+ (BOOL)holdsItem:(AVPlayerItem *)item;       // Music's mixes for this item are ignored (any thread)
+ (void)musicSeekedItem:(AVPlayerItem *)item to:(CMTime)time;   // any thread
+ (void)tick;                                 // about every 100 ms
+ (void)musicRemovedItems:(NSArray<AVPlayerItem *> *)items;   // left Music's queue (removeItem/removeAllItems); any thread

@end
