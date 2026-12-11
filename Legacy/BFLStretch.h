// SPDX-License-Identifier: GPL-3.0-only
#import <AVFoundation/AVFoundation.h>
#include "core/bfl_planner.h"

// Tempo matching for one transition at a time, in the way Mochy's Crossmix does it (tempo set once before the incoming song
// starts, eased back afterwards, never moved while both play). The incoming song is played by a second AVPlayer at the
// planned rate while Music's own item for it is muted; once the tempo is back to normal, Music's item takes over at the
// same position and the second player goes away.

// Installs `mix` on `item` without going through the setAudioMix hook (defined in Tweak.x).
void BFLSetMixBypassingHook(AVPlayerItem *item, AVAudioMix *mix);
AVPlayer *BFLCurrentMusicPlayer(void);   // the queue player Music is playing through, or nil
extern BOOL BFLStretchInternalSeek;      // set while this code seeks Music's item itself

@interface BFLStretch : NSObject

// Called when a pair has a plan with `stretch` set: creates and prerolls the second player (local files only).
+ (void)prepareOutgoing:(AVPlayerItem *)outgoing incoming:(AVPlayerItem *)incoming plan:(const bfl_plan *)plan;

+ (BOOL)holdsIncoming:(AVPlayerItem *)item;            // a session exists for this incoming item (its Music-side audio is muted)
+ (AVAudioMix *)mutedMix;                              // what Music's own incoming item gets while the second player plays
+ (BOOL)isOwnPlayer:(AVPlayer *)player;
+ (void)incomingBecameCurrent:(AVPlayerItem *)incoming; // the overlap has begun: start the second player
+ (BOOL)deferMix:(AVAudioMix *)mix forItem:(AVPlayerItem *)item; // YES when a running session keeps the mix for later
+ (void)abortIfSeeked:(AVPlayerItem *)item;

@end
