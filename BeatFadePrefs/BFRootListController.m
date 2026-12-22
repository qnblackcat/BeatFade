// SPDX-License-Identifier: GPL-3.0-only
#import "BFRootListController.h"
#import <Preferences/PSSpecifier.h>
#import "BFPrefs.h"
#import "BFLog.h"
#include <notify.h>
#include <sys/utsname.h>
#include <math.h>

#define BFLogCopyMaxBytes (512 * 1024)

@implementation BFRootListController {
	NSArray<PSSpecifier *> *_logRows;
	int _statusToken;
}

static BOOL IsOurs(PSSpecifier *specifier) {
	return [specifier.properties[@"defaults"] isEqualToString:BF_PREFS_DOMAIN] && specifier.properties[@"key"] != nil;
}

// the log buttons, only listed while Debug is on
static NSArray<NSString *> *LogRowIDs(void) {
	return @[ @"shareLog", @"copyLog", @"clearLog" ];
}

static double TempoGap(NSDictionary *prefs) {
	id value = prefs[BF_KEY_TEMPO_GAP];
	return [value respondsToSelector:@selector(doubleValue)] ? fmin(round([value doubleValue]), BF_MAX_TEMPO_GAP) : BF_DEFAULT_TEMPO_GAP;
}

static NSString *TempoFooter(NSDictionary *prefs) {
	NSString *footer = @"BeatFade lines up the beats of the two songs. With this on, when the next song is much faster or "
		"slower than the one playing, Music's usual crossfade is used instead. The value is the largest tempo difference "
		"BeatFade still mixes (half and double time count as the same tempo)";
	double gap = TempoGap(prefs);
	footer = [footer stringByAppendingFormat:@"\n\n%.0f%%: after a 100 BPM song, BeatFade mixes the next one if it is between %.0f and %.0f BPM",
		gap, 100 / (1 + gap / 100), 100 * (1 + gap / 100)];
	if (!BFPrefBool(prefs, BF_KEY_SKIP_TEMPO, BF_DEFAULT_SKIP_TEMPO)) footer = [footer stringByAppendingString:@" (off now: every song is mixed)"];
	footer = [footer stringByAppendingFormat:@"\n\nShort Mix for Tempo Gaps: Apple Music songs are not sped up to meet each other, so their beats drift "
		"apart while both play. When the tempos are more than %.0f %% apart, the next song comes in at most %.0f s before the playing one "
		"stops (at least 2 bars)", BF_SHORT_FROM_GAP * 100, BF_SHORT_SEAM_S];
	return footer;
}

static NSString *TroubleshootingFooter(BOOL debug) {
	NSString *footer = @"Toast Notifications: a note at the top of Music for each pair of songs (Apple Music \"DRM\" or \"Local\" files): when BeatFade mixes them, or why Music's own crossfade plays instead.\n\nDebug: reproduce the problem, then share or copy the log to help find the cause. Turning it off deletes the log";
	if (debug) footer = [footer stringByAppendingFormat:@"\n\nLog saved at: %@ (at most %d KB)", BFLogPath(), BFLogFileMaxBytes / 1024];
	return footer;
}

- (NSArray *)specifiers {
	if (!_specifiers) {
		NSMutableArray *specifiers = [[self loadSpecifiersFromPlistName:@"Root" target:self] mutableCopy];
		NSDictionary *prefs = BFPrefsLoad();
		NSMutableArray *logRows = [NSMutableArray array];
		for (PSSpecifier *specifier in specifiers)
			if ([LogRowIDs() containsObject:specifier.identifier]) [logRows addObject:specifier];
		_logRows = logRows;
		BOOL debug = BFPrefBool(prefs, BF_KEY_DEBUG, BF_DEFAULT_DEBUG);
		if (!debug) [specifiers removeObjectsInArray:logRows];
		_specifiers = specifiers;
		[[self specifierForID:@"troubleshootingGroup"] setProperty:TroubleshootingFooter(debug) forKey:@"footerText"];
		[[self specifierForID:@"tempoGroup"] setProperty:TempoFooter(prefs) forKey:@"footerText"];
		[[self specifierForID:BF_KEY_TEMPO_GAP] setProperty:@(BFPrefBool(prefs, BF_KEY_SKIP_TEMPO, BF_DEFAULT_SKIP_TEMPO)) forKey:@"enabled"];
	}
	return _specifiers;
}

- (void)setLogRowsShown:(BOOL)shown {
	BOOL listed = [self specifierForID:LogRowIDs().firstObject] != nil;
	if (shown && !listed) [self insertContiguousSpecifiers:_logRows afterSpecifierID:BF_KEY_DEBUG animated:YES];
	else if (!shown && listed) [self removeContiguousSpecifiers:_logRows animated:YES];
	PSSpecifier *group = [self specifierForID:@"troubleshootingGroup"];
	[group setProperty:TroubleshootingFooter(shown) forKey:@"footerText"];
	[self reloadSpecifier:group animated:YES];
}

- (void)refreshTempoRows {
	NSDictionary *prefs = BFPrefsLoad();
	PSSpecifier *slider = [self specifierForID:BF_KEY_TEMPO_GAP];
	[slider setProperty:@(BFPrefBool(prefs, BF_KEY_SKIP_TEMPO, BF_DEFAULT_SKIP_TEMPO)) forKey:@"enabled"];
	[self reloadSpecifier:slider animated:NO];
	PSSpecifier *group = [self specifierForID:@"tempoGroup"];
	[group setProperty:TempoFooter(prefs) forKey:@"footerText"];
	[self reloadSpecifier:group animated:NO];
}

- (id)readPreferenceValue:(PSSpecifier *)specifier {
	if (!IsOurs(specifier)) return [super readPreferenceValue:specifier];
	// a gap saved by an older version (20 to 40) is not one of the choices any more: show the largest
	if ([specifier.properties[@"key"] isEqualToString:BF_KEY_TEMPO_GAP]) return [NSString stringWithFormat:@"%.0f", TempoGap(BFPrefsLoad())];
	return BFPrefsLoad()[specifier.properties[@"key"]] ?: specifier.properties[@"default"];
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
	if (!IsOurs(specifier)) {
		[super setPreferenceValue:value specifier:specifier];
		return;
	}
	NSString *key = specifier.properties[@"key"];
	BFPrefsSet(key, value);
	if ([key isEqualToString:BF_KEY_DEBUG]) {
		[self setLogRowsShown:[value boolValue]];
		if (![value boolValue]) {
			BFLogFileClear();
			// Music may still write a line or two before it hears of the change
			dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
				if (!BFPrefBool(BFPrefsLoad(), BF_KEY_DEBUG, BF_DEFAULT_DEBUG)) BFLogFileClear();
			});
		}
	} else if ([key isEqualToString:BF_KEY_SKIP_TEMPO] || [key isEqualToString:BF_KEY_TEMPO_GAP]) {
		// the cell sets its own look after this returns: reload on the next turn of the run loop
		dispatch_async(dispatch_get_main_queue(), ^{ [self refreshTempoRows]; });
	}
}

#pragma mark - Library status

static NSArray<NSString *> *StatusRowIDs(void) {
	return @[ @"status", @"lastScan", @"count.library", @"count.withBeats", @"count.noBeats", @"count.notFetched", @"count.local" ];
}

static NSDictionary *LibraryStatus(void) {
	return [NSDictionary dictionaryWithContentsOfFile:BFLibraryStatusPath()];
}

- (void)viewDidLoad {
	[super viewDidLoad];
	__weak typeof(self) weakSelf = self;
	notify_register_dispatch(BF_NOTIFY_STATUS, &_statusToken, dispatch_get_main_queue(), ^(int t) { [weakSelf reloadStatusRows]; });
}

- (void)viewWillAppear:(BOOL)animated {
	[super viewWillAppear:animated];
	[self reloadStatusRows];
}

- (void)dealloc {
	if (_statusToken) notify_cancel(_statusToken);
}

- (void)reloadStatusRows {
	for (NSString *identifier in StatusRowIDs()) [self reloadSpecifierID:identifier animated:NO];
	PSSpecifier *group = [self specifierForID:@"statusGroup"];
	NSString *error = LibraryStatus()[BF_STATUS_ERROR];
	if (error) [group setProperty:[NSString stringWithFormat:@"Last request failed: %@. Songs not fetched are asked for again the next time Music opens", error] forKey:@"footerText"];
	else [group removePropertyForKey:@"footerText"];
	[self reloadSpecifier:group animated:NO];
}

- (NSString *)libraryStatus:(PSSpecifier *)specifier {
	NSDictionary *status = LibraryStatus();
	NSString *state = status[BF_STATUS_STATE];
	if (!status) return @"Not scanned yet (open Music)";
	if ([state isEqualToString:BF_STATE_WAITING]) return @"Waiting for Music to open";
	NSUInteger total = [status[BF_STATUS_LIBRARY] unsignedIntegerValue], left = [status[BF_STATUS_NOT_FETCHED] unsignedIntegerValue];
	if ([state isEqualToString:BF_STATE_SCANNING]) return [NSString stringWithFormat:@"Scanning… %lu of %lu", (unsigned long)(total - left), (unsigned long)total];
	NSUInteger localTotal = [status[BF_STATUS_LOCAL_TOTAL] unsignedIntegerValue], localLeft = [status[BF_STATUS_LOCAL_PENDING] unsignedIntegerValue];
	if (localLeft) return [NSString stringWithFormat:@"Analysing local files… %lu of %lu", (unsigned long)(localTotal - localLeft), (unsigned long)localTotal];
	return left ? @"Incomplete" : @"Up to date";
}

- (NSString *)libraryLastScan:(PSSpecifier *)specifier {
	NSDate *date = LibraryStatus()[BF_STATUS_LAST_SCAN];
	if (![date isKindOfClass:[NSDate class]]) return @"Never";
	static NSDateFormatter *formatter;
	if (!formatter) {
		formatter = [NSDateFormatter new];
		formatter.dateStyle = NSDateFormatterMediumStyle;
		formatter.timeStyle = NSDateFormatterShortStyle;
		formatter.doesRelativeDateFormatting = YES;
	}
	return [formatter stringFromDate:date];
}

// "analysed of total", and how many failed
- (NSString *)localCount:(PSSpecifier *)specifier {
	NSDictionary *status = LibraryStatus();
	NSNumber *total = status[BF_STATUS_LOCAL_TOTAL];
	if (![total isKindOfClass:[NSNumber class]]) return @"–";
	NSString *text = [NSString stringWithFormat:@"%@ of %@", status[BF_STATUS_LOCAL] ?: @0, total];
	NSUInteger failed = [status[BF_STATUS_LOCAL_FAILED] unsignedIntegerValue];
	return failed ? [text stringByAppendingFormat:@", %lu failed", (unsigned long)failed] : text;
}

// the row's id names the key: count.<key>
- (NSString *)libraryCount:(PSSpecifier *)specifier {
	NSString *key = [specifier.identifier substringFromIndex:@"count.".length];
	NSNumber *n = LibraryStatus()[key];
	return [n isKindOfClass:[NSNumber class]] ? [NSString stringWithFormat:@"%lu", n.unsignedLongValue] : @"–";
}

#pragma mark - Library

- (void)rescanLibrary {
	UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Rescan the library?"
		message:@"The saved beat analysis of every song is deleted and fetched again. Until it is back, songs play with Music's usual crossfade"
		preferredStyle:UIAlertControllerStyleAlert];
	[alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
	[alert addAction:[UIAlertAction actionWithTitle:@"Rescan" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
		BFPrefsSet(BF_KEY_RESCAN_AT, @([NSDate date].timeIntervalSinceReferenceDate));
		notify_post(BF_NOTIFY_RESCAN);
		BFLog(@"Settings: rescan asked for");
		[self showAlertWithTitle:@"Rescan started" message:@"Music rescans now if it is open, otherwise the next time it opens"];
	}]];
	[self presentViewController:alert animated:YES completion:nil];
}

- (void)updateLibrary {
	BFPrefsSet(BF_KEY_UPDATE_AT, @([NSDate date].timeIntervalSinceReferenceDate));
	notify_post(BF_NOTIFY_UPDATE);
	BFLog(@"Settings: update asked for");
	[self showAlertWithTitle:@"Update started" message:@"Music fetches the songs added since the last scan now if it is open, otherwise the next time it opens"];
}

#pragma mark - About

- (NSString *)tweakVersion:(PSSpecifier *)specifier {
	return @BF_VERSION;
}

- (void)openURLString:(NSString *)string {
	[[UIApplication sharedApplication] openURL:[NSURL URLWithString:string] options:@{} completionHandler:nil];
}

- (void)openSourceCode:(PSSpecifier *)specifier {
	[self openURLString:@"https://github.com/qnblackcat/BeatFade"];
}

- (void)openTwitter:(PSSpecifier *)specifier {
	[self openURLString:@"https://x.com/t70438299"];
}

#pragma mark - Troubleshooting

- (void)showAlertWithTitle:(NSString *)title message:(NSString *)message {
	UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
	[alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
	// from the top controller: the page may be inside a navigation controller that refuses a second presentation
	UIViewController *presenter = self.view.window.rootViewController ?: self;
	while (presenter.presentedViewController) presenter = presenter.presentedViewController;
	[presenter presentViewController:alert animated:YES completion:nil];
}

// the log with a header naming iOS and the device, or nil (after telling the user) when it is empty
- (NSString *)debugLogWithHeader {
	NSString *log = BFLogFileRead(BFLogCopyMaxBytes);
	if (!log.length) {
		[self showAlertWithTitle:@"Debug log is empty" message:@"Turn on Debug, then play a few songs in Music"];
		return nil;
	}
	struct utsname system;
	uname(&system);
	NSString *header = [NSString stringWithFormat:@"BeatFade %s debug log, iOS %@, %s\n", BF_VERSION, [UIDevice currentDevice].systemVersion, system.machine];
	return [header stringByAppendingString:log];
}

- (void)copyDebugLog {
	NSString *log = [self debugLogWithHeader];
	if (!log) return;
	[UIPasteboard generalPasteboard].string = log;
	[self showAlertWithTitle:@"Copied" message:[NSString stringWithFormat:@"%lu KB of debug log copied to the clipboard", (unsigned long)(log.length / 1024 + 1)]];
}

- (void)shareDebugLog {
	NSString *log = [self debugLogWithHeader];
	if (!log) return;
	NSURL *url = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:@"BeatFade-debug.log"]];
	NSError *error = nil;
	if (![log writeToURL:url atomically:YES encoding:NSUTF8StringEncoding error:&error]) {
		[self showAlertWithTitle:@"Could not share the log" message:error.localizedDescription];
		return;
	}
	UIActivityViewController *sheet = [[UIActivityViewController alloc] initWithActivityItems:@[ url ] applicationActivities:nil];
	sheet.popoverPresentationController.sourceView = self.view;
	sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
	[self presentViewController:sheet animated:YES completion:nil];
}

- (void)clearDebugLog {
	UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Clear debug log?" message:nil preferredStyle:UIAlertControllerStyleAlert];
	[alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
	[alert addAction:[UIAlertAction actionWithTitle:@"Clear" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
		BFLogFileClear();
	}]];
	[self presentViewController:alert animated:YES completion:nil];
}

@end
