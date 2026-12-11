// SPDX-License-Identifier: GPL-3.0-only
#import <AVFoundation/AVFoundation.h>
#include "core/bfl_planner.h"

// Glue between Music's queue and the C core: decodes queued items off the main thread, analyses them (beats, bars,
// sections, energy) and plans transitions for pairs of items whose analyses are both ready.
@interface BFLEngine : NSObject

+ (instancetype)shared;

// Called from the queue hooks. Both are cheap and safe from any thread.
- (void)noteItem:(AVPlayerItem *)item;                         // schedule analysis (once per song)
- (void)linkItem:(AVPlayerItem *)item after:(AVPlayerItem *)previous;  // `item` plays after `previous`

// The plan for `outgoing` -> its successor, or NO when either analysis is missing or the pair is not linked.
- (BOOL)planForOutgoing:(AVPlayerItem *)outgoing plan:(bfl_plan *)plan;
- (AVPlayerItem *)successorOf:(AVPlayerItem *)item;
- (AVPlayerItem *)predecessorOf:(AVPlayerItem *)item;

// Called when an analysis finishes, with the outgoing item of a pair that now has a plan.
@property (nonatomic, copy) void (^onPairReady)(AVPlayerItem *outgoing, AVPlayerItem *incoming, bfl_plan plan);

@end
