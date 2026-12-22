// SPDX-License-Identifier: GPL-3.0-only
// A toast at the top of Music (Settings → BeatFade → Toast Notifications), see BFToast.m.
#import <Foundation/Foundation.h>

#ifdef __cplusplus
extern "C" {
#endif

// Shows `title` over `subtitle` until the toast is tapped, replacing a toast still up. Does nothing when the switch is off or
// Music is not on screen. `pair` names the songs it is about ("idA -> idB"): the same toast for the same pair within 10 s
// shows once. Any thread (the toast itself is made on the main thread).
void BFToastShow(NSString *pair, NSString *title, NSString *subtitle);

// While `busy` returns YES (asked on the main thread), a new toast waits and shows once it returns NO; of the toasts that
// waited, only the last one shows. BFLive sets it: a mix playing holds the toasts of the pair after it.
void BFToastHoldWhile(BOOL (^busy)(void));

// One toast per outcome of a pair (short second lines). The toast for a pair set to be mixed: "BeatFade · DRM → Local" (DRM: an Apple Music song, Local: a local file) over
// "Mix starts at 3:12", the outgoing song's time where the mix begins.
void BFToastPair(NSString *pair, BOOL outgoingLocal, BOOL incomingLocal, double mixStart);
// The same toast for a pair planned while its outgoing song was still waiting in the queue, once that song plays: shown
// even within the 10 s (the toast on screen is then another pair's), unless this pair's toast is the one up
void BFToastPairAgain(NSString *pair, BOOL outgoingLocal, BOOL incomingLocal, double mixStart);
// A toast for a job with a percentage ("Scanning library" over "42% · 120 of 285"): the first call shows it, the next ones
// change its text in place. BFToastProgressDone changes it a last time and hides it after 3 s. Any thread.
// Tapped away, it stays away until the job is done; while a mix plays it is not shown.
void BFToastProgress(NSString *title, NSString *subtitle);
void BFToastProgressDone(NSString *title, NSString *subtitle);
// Hides the toast on screen (and drops one waiting) when it is about `pair`: that pair no longer happens
void BFToastHideIfAbout(NSString *pair);
// A pair left to Music's own crossfade: "Crossfade · DRM → DRM" over a short reason ("No beats", "Too late"...)
void BFToastFallback(NSString *pair, BOOL outgoingLocal, BOOL incomingLocal, NSString *why);
// A pair that was set to be mixed and then dropped: "BeatFade cancelled" over a short reason
void BFToastCancelled(NSString *pair, NSString *why);

#ifdef __cplusplus
}
#endif
