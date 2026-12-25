// SPDX-License-Identifier: GPL-3.0-only
#import "BFPrefs.h"
#include <roothide.h>
#include <notify.h>
#include <math.h>

static NSString *PrefsPath(void) {
	return jbroot([NSString stringWithFormat:@"/var/mobile/Library/Preferences/%@.plist", BF_PREFS_DOMAIN]);
}

// The tweak was called AutoMixBackport (package com.qn.automixbackport) before 0.0.1 became BeatFade: what it kept under
// the old names moves over once, where nothing under the new name exists yet. Runs in both Music and Settings, each
// moving what it may write to. No BFLog here: the log asks for the settings, which come through this.
static void MoveOld(NSString *from, NSString *to) {
	NSFileManager *fm = [NSFileManager defaultManager];
	if (![fm fileExistsAtPath:from] || [fm fileExistsAtPath:to]) return;
	[fm createDirectoryAtPath:[to stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:NULL];
	NSError *e = nil;
	if ([fm moveItemAtPath:from toPath:to error:&e]) NSLog(@"[BeatFade] moved %@ to %@", from, to);
	else NSLog(@"[BeatFade] cannot move %@ to %@: %@", from, to, e.localizedDescription);
}

static void MigrateOldNames(void) {
	MoveOld(jbroot(@"/var/mobile/Library/Preferences/com.qn.automixbackport.plist"), PrefsPath());
	NSString *caches = jbroot(@"/var/mobile/Library/Caches/BeatFade");
	MoveOld(jbroot(@"/var/mobile/Library/Caches/AutoMixBackport"), caches);
	for (NSString *old in @[@"AutoMixBackport.log", @"AutoMixBackport.log.1"])   // the old log, now inside the moved folder
		unlink([caches stringByAppendingPathComponent:old].fileSystemRepresentation);
	if ([NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.Music"]) {   // Apple's analysis and local analyses
		NSString *base = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
		if (base) MoveOld([base stringByAppendingPathComponent:@"AutoMix"], [base stringByAppendingPathComponent:@"BeatFade"]);
	}
}

NSDictionary *BFPrefsLoad(void) {
	static dispatch_once_t once;
	dispatch_once(&once, ^{ MigrateOldNames(); });
	return [NSDictionary dictionaryWithContentsOfFile:PrefsPath()] ?: @{};
}

void BFPrefsSet(NSString *key, id value) {
	NSMutableDictionary *prefs = [BFPrefsLoad() mutableCopy];
	prefs[key] = value;
	NSString *path = PrefsPath();
	[[NSFileManager defaultManager] createDirectoryAtPath:[path stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:NULL];
	[prefs writeToFile:path atomically:YES];
	BFPrefsReload();
	notify_post(BF_NOTIFY_PREFS);
}

// switches store numbers, but accept strings too
BOOL BFPrefBool(NSDictionary *prefs, NSString *key, BOOL fallback) {
	id value = prefs[key];
	return [value isKindOfClass:[NSNumber class]] || [value isKindOfClass:[NSString class]] ? [value boolValue] : fallback;
}

static double PrefDouble(NSDictionary *prefs, NSString *key, double fallback) {
	id value = prefs[key];
	return [value isKindOfClass:[NSNumber class]] || [value isKindOfClass:[NSString class]] ? [value doubleValue] : fallback;
}

static volatile BOOL gEnabled = BF_DEFAULT_ENABLED, gDebug = BF_DEFAULT_DEBUG, gToast = BF_DEFAULT_TOAST, gShort = BF_DEFAULT_SHORT_UNMATCHED, gMixSame = BF_DEFAULT_MIX_SAME;
static volatile double gTempoLimit;

void BFPrefsReload(void) {
	NSDictionary *prefs = BFPrefsLoad();
	gEnabled = BFPrefBool(prefs, BF_KEY_ENABLED, BF_DEFAULT_ENABLED);
	gDebug = BFPrefBool(prefs, BF_KEY_DEBUG, BF_DEFAULT_DEBUG);
	gToast = BFPrefBool(prefs, BF_KEY_TOAST, BF_DEFAULT_TOAST);
	gShort = BFPrefBool(prefs, BF_KEY_SHORT_UNMATCHED, BF_DEFAULT_SHORT_UNMATCHED);
	gMixSame = BFPrefBool(prefs, BF_KEY_MIX_SAME, BF_DEFAULT_MIX_SAME);
	gTempoLimit = BFPrefBool(prefs, BF_KEY_SKIP_TEMPO, BF_DEFAULT_SKIP_TEMPO)
		? fmin(fmax(PrefDouble(prefs, BF_KEY_TEMPO_GAP, BF_DEFAULT_TEMPO_GAP), 1.0), BF_MAX_TEMPO_GAP) / 100.0 : 0;
}

static void Start(void) {
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		BFPrefsReload();
		int token;
		notify_register_dispatch(BF_NOTIFY_PREFS, &token, dispatch_get_main_queue(), ^(int t) { BFPrefsReload(); });
	});
}

BOOL BFEnabled(void) { Start(); return gEnabled; }
BOOL BFDebugEnabled(void) { Start(); return gDebug; }
BOOL BFToastEnabled(void) { Start(); return gToast; }
BOOL BFShortUnmatched(void) { Start(); return gShort; }
BOOL BFMixSameSong(void) { Start(); return gMixSame; }
double BFTempoSkipLimit(void) { Start(); return gTempoLimit; }

NSString *BFLibraryStatusPath(void) {
	return jbroot(@"/var/mobile/Library/Caches/BeatFade/library.plist");
}

BOOL BFTempoGapTooBig(double gap, double limit) {
	return limit > 0 && lround(gap * 100) > lround(limit * 100);
}

double BFTempoGap(double tempoA, double tempoB) {
	if (!(tempoA > 0) || !(tempoB > 0)) return 0;
	double r = tempoA / tempoB;
	while (r > M_SQRT2) r /= 2;
	while (r < M_SQRT1_2) r *= 2;
	return fmax(r, 1 / r) - 1;
}
