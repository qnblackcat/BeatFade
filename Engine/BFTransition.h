// SPDX-License-Identifier: GPL-3.0-only
#import <AVFoundation/AVFoundation.h>
@class BFSeamFile;

// Plays one rendered seam in place of Music, one transition at a time (main thread only):
//   armed     a second AVPlayer holds the seam file, prerolled; Music's outgoing item gets a mix that fades it out over
//             10 ms at seam.start, the incoming item a silent mix
//   playing   the second player started at the host time Music's outgoing item reaches seam.start (both timebases, so
//             sample-aligned); Music plays on underneath, muted
//   handoff   once the seam is the incoming song alone: Music is moved on to the incoming item if it has not got there
//             itself (the outgoing item is sought to its end), the incoming item is sought to where the seam is, checked
//             against the seam's clock (and sought again until within 10 ms), then a 150 ms crossfade hands over
// Anything unexpected (pause, skip, seek, a different song) drops the transition and gives Music its own sound back.

// Installs `mix` on `item` without going through the setAudioMix hook (Hooks/HookPlayer.x).
void BFSetMix(AVPlayerItem *item, AVAudioMix *mix);
AVPlayer *BFMusicPlayer(void);   // the queue player Music plays through, or nil
extern BOOL BFInternalSeek;      // set while this code seeks one of Music's items

@interface BFTransition : NSObject
+ (void)armWithSeam:(BFSeamFile *)seam outgoing:(AVPlayerItem *)outgoing incoming:(AVPlayerItem *)incoming;
+ (void)tick;                                         // about every 100 ms
+ (BOOL)isOwnPlayer:(AVPlayer *)player;
+ (BOOL)holdsItem:(AVPlayerItem *)item;               // Music's mixes for this item are ignored for now
+ (BOOL)isPlayingSeam;                                // a seam is audible (from its start to the end of the handoff)
+ (void)musicSeekedItem:(AVPlayerItem *)item to:(CMTime)time;   // Music (the user) moved an item
@end
