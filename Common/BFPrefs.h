// SPDX-License-Identifier: GPL-3.0-only
// Settings shared by the tweak (in Music) and the preference bundle (Settings → BeatFade). They live in jbroot's
// /var/mobile/Library/Preferences/com.qn.beatfade.plist, written by the bundle, which posts BF_NOTIFY_PREFS
// after every write. The tweak keeps the values cached and refreshes them on that notification and whenever Music comes
// to the foreground. The research keys (crossfadeSeconds, e1*, x2*...) stay in the config.plist next to the log.
#import <Foundation/Foundation.h>

#define BF_PREFS_DOMAIN @"com.qn.beatfade"

#define BF_KEY_ENABLED @"enabled"
#define BF_DEFAULT_ENABLED YES

// skip BeatFade (Music's own crossfade instead) when the tempos are further apart than BF_KEY_TEMPO_GAP percent
#define BF_KEY_SKIP_TEMPO @"skipTempo"
#define BF_DEFAULT_SKIP_TEMPO NO
#define BF_KEY_TEMPO_GAP @"tempoGap"
#define BF_DEFAULT_TEMPO_GAP 15.0
#define BF_MAX_TEMPO_GAP 18.0   // the largest choice: a value saved by an older version (20, 25, 30, 40) counts as this

// a short overlap (BF_SHORT_SEAM_S from B's entry to A's stop) for a pair whose tempos are more than BF_SHORT_FROM_GAP
// apart: their beats are not stretched together, so they drift apart over a long overlap
#define BF_KEY_SHORT_UNMATCHED @"shortUnmatched"
#define BF_DEFAULT_SHORT_UNMATCHED NO
#define BF_SHORT_SEAM_S 8.0
#define BF_SHORT_FROM_GAP 0.05

// move the mix earlier in the outgoing song when both songs would sing over each other (bf_plan_vocals)
#define BF_KEY_VOCALS @"avoidVocals"
#define BF_DEFAULT_VOCALS YES

#define BF_KEY_DEBUG @"debug"
#define BF_DEFAULT_DEBUG NO

// a toast in Music for each pair of songs: mixed, left to Music's crossfade (and why) or cancelled (BFToast.h)
#define BF_KEY_TOAST @"toast"
#define BF_DEFAULT_TOAST NO

// when Settings asked for a rescan (seconds since 2001); Music compares it with the last one it did
#define BF_KEY_RESCAN_AT @"rescanAt"
// the same for Update (fetch only the songs without a record)
#define BF_KEY_UPDATE_AT @"updateAt"

#define BF_NOTIFY_PREFS "com.qn.beatfade/ReloadPrefs"
#define BF_NOTIFY_RESCAN "com.qn.beatfade/Rescan"
#define BF_NOTIFY_UPDATE "com.qn.beatfade/Update"
// Music rewrote the library status (BFLibraryStatusPath)
#define BF_NOTIFY_STATUS "com.qn.beatfade/LibraryStatus"

// Library status, written by Music (BFCatalog) and shown in Settings → BeatFade → Library
#define BF_STATUS_STATE @"state"             // BF_STATE_*
#define BF_STATE_WAITING @"waiting"          // a scan is due when Music makes its first catalog request
#define BF_STATE_SCANNING @"scanning"
#define BF_STATE_DONE @"done"
#define BF_STATUS_LAST_SCAN @"lastScan"      // NSDate: the last scan that finished
#define BF_STATUS_LIBRARY @"library"         // Apple Music songs in the library
#define BF_STATUS_WITH_BEATS @"withBeats"    // ... with Apple's beat analysis (BeatFade can mix them)
#define BF_STATUS_NO_BEATS @"noBeats"        // ... Apple has no beats for (Music's crossfade)
#define BF_STATUS_NOT_FETCHED @"notFetched"  // ... without a record yet
#define BF_STATUS_LOCAL_TOTAL @"localTotal"  // local (synced) files in the library
#define BF_STATUS_LOCAL @"local"             // ... analysed (Beat This!)
#define BF_STATUS_LOCAL_FAILED @"localFailed"
#define BF_STATUS_LOCAL_PENDING @"localPending"   // ... still to analyse (only while Music is on screen)
#define BF_STATUS_ERROR @"lastError"         // the last failed request, cleared by a scan that finishes

#ifdef __cplusplus
extern "C" {
#endif

NSDictionary *BFPrefsLoad(void);
void BFPrefsSet(NSString *key, id value);   // writes and posts BF_NOTIFY_PREFS
BOOL BFPrefBool(NSDictionary *prefs, NSString *key, BOOL fallback);

// Cached (any thread). The first call starts listening for BF_NOTIFY_PREFS.
BOOL BFEnabled(void);
BOOL BFDebugEnabled(void);
BOOL BFToastEnabled(void);
BOOL BFAvoidVocals(void);
BOOL BFShortUnmatched(void);
double BFTempoSkipLimit(void);   // 0 when the switch is off, else the largest gap allowed (0.15 for 15 %)
void BFPrefsReload(void);

// jbroot's /var/mobile/Library/Caches/BeatFade/library.plist
NSString *BFLibraryStatusPath(void);

// How far apart two tempos are once folded to the same metrical level: 0.25 for 100 vs 125 (or vs 62.5 or 250).
double BFTempoGap(double tempoA, double tempoB);
// YES when `gap` (BFTempoGap) is over `limit` (BFTempoSkipLimit, > 0), both taken in whole percent as the toast shows
// them: 10.4 % passes a 10 % limit, 10.5 % does not
BOOL BFTempoGapTooBig(double gap, double limit);

#ifdef __cplusplus
}
#endif
