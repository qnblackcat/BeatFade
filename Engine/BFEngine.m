// SPDX-License-Identifier: GPL-3.0-only
#import "BFEngine.h"
#import "BFAnalyzer.h"
#import "BFAudio.h"
#import "BFModel.h"
#import "BFSeam.h"
#import "BFLog.h"
#import "BFToast.h"
#import "BFTransition.h"
#import <CoreML/CoreML.h>
#import <UIKit/UIKit.h>
#import <roothide.h>
#include "core/bf_beats.h"

#define CACHE_MAGIC 0x32584D41u   // "BF2": + head_end, tail_start
// where local songs live: synced from a computer, downloaded from the cloud library (Media/Music/Cache is left out: temporary files)
#define LIBRARY_DIRS @[@"/var/mobile/Media/iTunes_Control/Music", @"/var/mobile/Media/Music/Downloads"]
#define START_FADE_S 0.010        // the seam fades in while Music's outgoing item fades out (same signal: they add up to 1)

@interface BFSeamFile ()
@property (nonatomic, readwrite) NSURL *url;
@property (nonatomic, readwrite) bf_plan plan;
@property (nonatomic, readwrite) bf_seam seam;
@property (nonatomic, readwrite) double outgoingDuration;
@end
@implementation BFSeamFile @end

// One analysed song (owns the C arrays).
@interface BFSongBox : NSObject { @public bf_song song; }
@end
@implementation BFSongBox
- (void)dealloc { bf_song_free(&song); }
@end

// The local file behind a queue item, or nil (streamed, protected or not a URL asset). Symlinks resolved (/private/var
// and /var name the same file), so a queue item and the library scan agree on the path.
static NSURL *FileURL(AVPlayerItem *item) {
	AVAsset *asset = item.asset;
	if (![asset isKindOfClass:[AVURLAsset class]]) return nil;
	NSURL *url = [(AVURLAsset *)asset URL];
	return url.isFileURL ? url.URLByResolvingSymlinksInPath : nil;
}

// A file the analysis can read: protected (FairPlay) files are Apple Music downloads, analysed by Apple (BFCatalog):
// .m4p, and .movpkg (the HLS packages newer downloads come as). Those count as DRM songs, not local files.
static NSURL *LocalURL(AVPlayerItem *item) {
	NSURL *url = FileURL(item);
	NSString *ext = url.pathExtension.lowercaseString;
	return [ext isEqualToString:@"m4p"] || [ext isEqualToString:@"movpkg"] ? nil : url;
}

static void SongCopy(const bf_song *from, bf_song *to) {
	*to = *from;
	to->beats = malloc(sizeof(double) * (from->nbeats + 1));
	to->downbeats = malloc(sizeof(double) * (from->ndownbeats + 1));
	to->energy = malloc(sizeof(float) * (from->nenergy + 1));
	memcpy(to->beats, from->beats, sizeof(double) * from->nbeats);
	memcpy(to->downbeats, from->downbeats, sizeof(double) * from->ndownbeats);
	memcpy(to->energy, from->energy, sizeof(float) * from->nenergy);
	to->vocals = NULL;
	if (from->vocals) {
		to->vocals = malloc(sizeof(double) * 2 * from->nvocals + 1);
		memcpy(to->vocals, from->vocals, sizeof(double) * 2 * from->nvocals);
	}
}

#pragma mark - Cache

// Library/Application Support/BeatFade in Music's container. A record is keyed by the file's path and size and the model
// version: a changed file or another model makes a new record (old ones are simply never read again).
static NSString *CacheDir(void) {
	static NSString *dir;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		NSString *base = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
		dir = [base stringByAppendingPathComponent:@"BeatFade"];
		[[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
	});
	return dir;
}

static NSString *CachePath(NSURL *file, NSString *modelVersion) {
	NSNumber *size = [[NSFileManager defaultManager] attributesOfItemAtPath:file.path error:nil][NSFileSize];
	NSString *key = [NSString stringWithFormat:@"%@|%@|%@", file.path, size ?: @0, modelVersion];
	uint64_t h = 1469598103934665603ULL;   // FNV-1a 64
	for (const char *c = key.UTF8String; *c; c++) { h ^= (uint8_t)*c; h *= 1099511628211ULL; }
	return [CacheDir() stringByAppendingPathComponent:[NSString stringWithFormat:@"%016llx.bf", h]];
}

static BOOL CacheRead(NSString *path, bf_song *s) {
	NSData *d = [NSData dataWithContentsOfFile:path];
	if (d.length < 32) return NO;
	const uint8_t *p = d.bytes;
	uint32_t magic, nb, nd, ne;
	memcpy(&magic, p, 4); memcpy(&nb, p + 4, 4); memcpy(&nd, p + 8, 4); memcpy(&ne, p + 12, 4);
	size_t need = 40 + sizeof(double) * ((size_t)nb + nd) + sizeof(float) * (size_t)ne;
	if (magic != CACHE_MAGIC || d.length != need) return NO;
	memset(s, 0, sizeof(*s));
	memcpy(&s->duration, p + 16, 8);
	memcpy(&s->head_end, p + 24, 8);
	memcpy(&s->tail_start, p + 32, 8);
	s->nbeats = nb; s->ndownbeats = nd; s->nenergy = ne;
	s->beats = malloc(sizeof(double) * (nb + 1)); s->downbeats = malloc(sizeof(double) * (nd + 1)); s->energy = malloc(sizeof(float) * (ne + 1));
	if (!s->beats || !s->downbeats || !s->energy) { bf_song_free(s); return NO; }
	size_t at = 40;
	memcpy(s->beats, p + at, sizeof(double) * nb); at += sizeof(double) * nb;
	memcpy(s->downbeats, p + at, sizeof(double) * nd); at += sizeof(double) * nd;
	memcpy(s->energy, p + at, sizeof(float) * ne);
	return YES;
}

// Whether a record exists in the current format (reads 4 bytes, not the record).
static BOOL CacheValid(NSString *path) {
	FILE *f = fopen(path.fileSystemRepresentation, "rb");
	uint32_t magic = 0;
	BOOL ok = f && fread(&magic, 4, 1, f) == 1 && magic == CACHE_MAGIC;
	if (f) fclose(f);
	return ok;
}

static void CacheWrite(NSString *path, const bf_song *s) {
	NSMutableData *d = [NSMutableData data];
	uint32_t head[4] = { CACHE_MAGIC, (uint32_t)s->nbeats, (uint32_t)s->ndownbeats, (uint32_t)s->nenergy };
	[d appendBytes:head length:16];
	[d appendBytes:&s->duration length:8];
	[d appendBytes:&s->head_end length:8];
	[d appendBytes:&s->tail_start length:8];
	[d appendBytes:s->beats length:sizeof(double) * s->nbeats];
	[d appendBytes:s->downbeats length:sizeof(double) * s->ndownbeats];
	[d appendBytes:s->energy length:sizeof(float) * s->nenergy];
	[d writeToFile:path atomically:YES];
}

// The installed model's version (part of every cache key). Not from the constructor: jbroot() loads libroot on first
// use, which deadlocks with dyld while the tweak is still being loaded.
static NSString *ModelVersion(void) {
	static NSString *version;
	static dispatch_once_t once;
	dispatch_once(&once, ^{ version = BFModelVersion() ?: @"unknown"; });
	return version;
}

#pragma mark - Benchmark

// config.plist bench = YES: times one model chunk for each compute-unit choice at two priorities, once per launch.
static void Bench(NSURL *modelURL) {
	NSDictionary *config = [NSDictionary dictionaryWithContentsOfFile:jbroot(@"/var/mobile/Library/Caches/BeatFade/config.plist")];
	if (![config[@"bench"] boolValue] || !modelURL) return;
	NSArray *units = @[@(MLComputeUnitsCPUOnly), @(MLComputeUnitsAll)];
	if (@available(iOS 16.0, *)) units = [units arrayByAddingObject:@(MLComputeUnitsCPUAndNeuralEngine)];
	NSDictionary *names = @{ @(MLComputeUnitsCPUOnly): @"CPU", @(MLComputeUnitsAll): @"All", @(3): @"CPU+ANE" };
	MLMultiArray *input = [[MLMultiArray alloc] initWithShape:@[@1, @BF_CHUNK, @128] dataType:MLMultiArrayDataTypeFloat32 error:nil];
	memset(input.dataPointer, 0, sizeof(float) * BF_CHUNK * 128);
	MLDictionaryFeatureProvider *in = [[MLDictionaryFeatureProvider alloc] initWithDictionary:@{ @"spect": input } error:nil];
	for (NSNumber *u in units) {
		MLModelConfiguration *c = [MLModelConfiguration new];
		c.computeUnits = u.integerValue;
		CFAbsoluteTime t = CFAbsoluteTimeGetCurrent();
		NSError *e = nil;
		MLModel *model = [MLModel modelWithContentsOfURL:modelURL configuration:c error:&e];
		double load = CFAbsoluteTimeGetCurrent() - t;
		if (!model) { BFLog(@"bench %@: load failed %@", names[u], e); continue; }
		for (NSNumber *qos in @[@(QOS_CLASS_UTILITY), @(QOS_CLASS_USER_INITIATED)]) {
			__block double first = 0, second = 0;
			dispatch_queue_t q = dispatch_queue_create("bench", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, qos.intValue, 0));
			dispatch_semaphore_t done = dispatch_semaphore_create(0);
			dispatch_async(q, ^{
				for (int i = 0; i < 3; i++) @autoreleasepool {
					CFAbsoluteTime s = CFAbsoluteTimeGetCurrent();
					[model predictionFromFeatures:in error:nil];
					double d = CFAbsoluteTimeGetCurrent() - s;
					if (i == 0) first = d; else second += d / 2;
				}
				dispatch_semaphore_signal(done);
			});
			dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);   // async: a sync block would run at the caller's priority
			BFLog(@"bench %@ %@: load %.2fs, first chunk %.2fs, then %.2fs per chunk", names[u],
				qos.intValue == QOS_CLASS_UTILITY ? @"utility" : @"user-initiated", load, first, second);
		}
	}
}

#pragma mark - Engine

@implementation BFEngine {
	dispatch_queue_t _work;                                    // analyses and renders, one at a time
	BFAnalyzer *_analyzer;                                    // created on _work when first needed
	BOOL _noModel;
	NSMutableDictionary<NSString *, BFSongBox *> *_songs;     // file path -> analysis (only songs a transition needed)
	NSMutableSet<NSString *> *_failed;                         // file paths
	NSMutableSet<NSString *> *_pairsDone;                      // "A|B" rendered (or failed) once already
	NSMapTable<AVPlayerItem *, AVPlayerItem *> *_next, *_previous;   // weak -> weak
	__weak AVPlayerItem *_current;
	int _seamCounter;
	// main thread only:
	NSMutableOrderedSet<NSString *> *_wanted;                  // songs Music is about to play: first, CPU or GPU
	NSMutableOrderedSet<NSString *> *_library;                 // the library scan: only while Music is on screen
	BOOL _heldBack;                                            // work waited for a seam to end (-seamEnded)
	NSString *_busy;                                           // being analysed now
	BOOL _foreground, _scanned;
	BOOL _analysisToast;                                       // the progress toast of the library scan is in use
	NSUInteger _scanTotal, _scanDone;
	CFAbsoluteTime _scanStart;
	NSMutableSet<NSString *> *_scanTodo;                       // the scan's files not analysed yet (wherever they get analysed)
	NSUInteger _libraryTotal, _libraryCached, _libraryAnalysed, _libraryFailed;
}

+ (instancetype)shared {
	static BFEngine *engine;
	static dispatch_once_t once;
	dispatch_once(&once, ^{ engine = [BFEngine new]; });
	return engine;
}

- (instancetype)init {
	if ((self = [super init])) {
		_work = dispatch_queue_create("com.qn.beatfade.work", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
		_songs = [NSMutableDictionary dictionary];
		_failed = [NSMutableSet set];
		_pairsDone = [NSMutableSet set];
		_next = [NSMapTable weakToWeakObjectsMapTable];
		_previous = [NSMapTable weakToWeakObjectsMapTable];
		_wanted = [NSMutableOrderedSet orderedSet];
		_library = [NSMutableOrderedSet orderedSet];
		_scanTodo = [NSMutableSet set];
		// leftovers of an earlier run
		NSString *tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:@"BeatFade"];
		[[NSFileManager defaultManager] removeItemAtPath:tmp error:nil];
		[[NSFileManager defaultManager] createDirectoryAtPath:tmp withIntermediateDirectories:YES attributes:nil error:nil];
		NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
		[nc addObserver:self selector:@selector(becameActive) name:UIApplicationDidBecomeActiveNotification object:nil];
		[nc addObserver:self selector:@selector(wentBackground) name:UIApplicationDidEnterBackgroundNotification object:nil];
		[nc addObserver:self selector:@selector(wentBackground) name:UIApplicationWillResignActiveNotification object:nil];
	}
	return self;
}

#pragma mark Foreground

- (void)becameActive {
	_foreground = YES;
	if (!_scanned) { _scanned = YES; [self scanLibrary]; }   // once per launch; new songs are picked up next launch
	[self showAnalysisProgress];
	[self pump];
}

// The GPU is off limits in the background: the library scan waits, songs Music needs go on the CPU.
- (void)wentBackground { _foreground = NO; }

#pragma mark Queue

- (void)linkItem:(AVPlayerItem *)item after:(AVPlayerItem *)previous {
	if (!item) return;
	if (previous && previous != item) {
		@synchronized (self) {
			AVPlayerItem *old = [_previous objectForKey:item];
			if (old && old != previous) [_next removeObjectForKey:old];
			AVPlayerItem *displaced = [_next objectForKey:previous];
			if (displaced && displaced != item) [_previous removeObjectForKey:displaced];
			[_next setObject:item forKey:previous];
			[_previous setObject:previous forKey:item];
		}
		[self noteItem:previous];
	}
	[self noteItem:item];
	dispatch_async(dispatch_get_main_queue(), ^{ [self considerCurrent]; });
}

- (AVPlayerItem *)successorOf:(AVPlayerItem *)item { @synchronized (self) { return [_next objectForKey:item]; } }

- (BFSongBox *)songFor:(NSURL *)url { @synchronized (self) { return url ? _songs[url.path] : nil; } }

- (NSString *)localPathOf:(AVPlayerItem *)item { return item ? LocalURL(item).path : nil; }

- (BOOL)copySongAtPath:(NSString *)path into:(bf_song *)song {
	memset(song, 0, sizeof(*song));
	if (!path) return NO;
	@synchronized (self) {
		BFSongBox *box = _songs[path];
		if (box) { SongCopy(&box->song, song); return YES; }
	}
	if (CacheRead(CachePath([NSURL fileURLWithPath:path], ModelVersion()), song) && song->nbeats >= 8) return YES;
	bf_song_free(song);
	memset(song, 0, sizeof(*song));
	dispatch_async(dispatch_get_main_queue(), ^{   // wanted now: ahead of the library scan
		@synchronized (self) { if ([self->_failed containsObject:path]) return; }
		if ([path isEqual:self->_busy] || [self->_wanted containsObject:path]) return;
		[self->_wanted addObject:path];
		[self pump];
	});
	return NO;
}

- (void)scanLibraryAgain {
	dispatch_async(dispatch_get_main_queue(), ^{
		[self->_library removeAllObjects];
		@synchronized (self) { [self->_failed removeAllObjects]; }
		self->_scanned = YES;
		[self scanLibrary];
	});
}

// Main thread.
- (void)reportLibrary {
	if (self.onLibraryProgress) self.onLibraryProgress(_libraryTotal, _libraryCached + _libraryAnalysed, _libraryFailed, _scanTodo.count);
	[self showAnalysisProgress];
}

// Main thread: a toast while the scan's files are analysed, which only goes on while Music is on screen.
- (void)showAnalysisProgress {
	if (!BFEnabled()) return;
	NSUInteger left = _scanTodo.count;
	if (left && !_noModel) {
		if (!_foreground) return;
		_analysisToast = YES;
		BFToastProgress(@"BeatFade · Analysing local files", [NSString stringWithFormat:@"%lu of %lu · Keep Music open",
			(unsigned long)(_libraryTotal - left), (unsigned long)_libraryTotal]);
	} else if (_analysisToast) {
		_analysisToast = NO;
		if (_noModel) BFToastProgressDone(@"BeatFade · Analysis stopped", @"BeatFade Model not found");
		else BFToastProgressDone(@"BeatFade · Local files analysed", _libraryFailed
			? [NSString stringWithFormat:@"%lu song(s), %lu failed", (unsigned long)_libraryTotal, (unsigned long)_libraryFailed]
			: [NSString stringWithFormat:@"%lu song(s)", (unsigned long)_libraryTotal]);
	}
}

#pragma mark Analysis

// A song Music is about to play: ahead of the library scan.
- (void)noteItem:(AVPlayerItem *)item {
	NSURL *url = item ? LocalURL(item) : nil;
	if (!url) {
		if (item) BFLog(@"engine: not a local file, skipped: %@", [item.asset isKindOfClass:[AVURLAsset class]] ? [(AVURLAsset *)item.asset URL] : item.asset);
		return;
	}
	NSString *key = url.path;
	dispatch_async(dispatch_get_main_queue(), ^{
		@synchronized (self) { if (self->_songs[key] || [self->_failed containsObject:key]) return; }
		if ([key isEqual:self->_busy] || [self->_wanted containsObject:key]) return;
		[self->_wanted addObject:key];
		[self pump];
	});
}

// Main thread: the local songs without a cache record (the check is a stat, the records are only read when needed).
- (void)scanLibrary {
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
		NSString *version = ModelVersion();
		NSMutableArray<NSString *> *todo = [NSMutableArray array];
		NSUInteger cached = 0;
		NSSet *types = [NSSet setWithArray:@[@"mp3", @"m4a", @"aac", @"wav", @"aif", @"aiff", @"caf"]];   // not m4p (protected)
		for (NSString *dir in LIBRARY_DIRS) {
			NSUInteger found = 0;
			NSDirectoryEnumerator *e = [[NSFileManager defaultManager] enumeratorAtURL:[NSURL fileURLWithPath:dir]
				includingPropertiesForKeys:nil options:NSDirectoryEnumerationSkipsHiddenFiles errorHandler:nil];
			for (NSURL *u in e) {
				NSString *ext = u.pathExtension.lowercaseString;
				if ([ext isEqualToString:@"movpkg"]) { [e skipDescendants]; continue; }   // an HLS download is a folder
				if (![types containsObject:ext]) continue;
				found++;
				NSURL *file = u.URLByResolvingSymlinksInPath;
				if (CacheValid(CachePath(file, version))) cached++;
				else [todo addObject:file.path];
			}
			BFLog(@"scan: %lu local songs in %@", (unsigned long)found, dir);
		}
		dispatch_async(dispatch_get_main_queue(), ^{
			BFLog(@"scan: %lu songs in the library, %lu already analysed, %lu to go", (unsigned long)(todo.count + cached), (unsigned long)cached, (unsigned long)todo.count);
			[self->_library addObjectsFromArray:todo];
			[self->_scanTodo setSet:[NSSet setWithArray:todo]];
			self->_libraryTotal = todo.count + cached; self->_libraryCached = cached;
			self->_libraryAnalysed = 0; self->_libraryFailed = 0;
			[self reportLibrary];
			self->_scanTotal = todo.count; self->_scanDone = 0; self->_scanStart = CFAbsoluteTimeGetCurrent();
			[self pump];
		});
	});
}

// Main thread: starts the next analysis if none is running.
- (void)pump {
	if (_busy || _noModel) return;
	if ([self holdBack:@"analysis"]) return;
	NSString *key = _wanted.firstObject;
	BOOL fromLibrary = NO;
	if (key) [_wanted removeObjectAtIndex:0];
	else if (_foreground && (key = _library.firstObject)) { [_library removeObjectAtIndex:0]; fromLibrary = YES; }
	if (!key) return;
	[_library removeObject:key];
	_busy = key;
	BOOL gpu = _foreground;
	dispatch_async(_work, ^{
		BFSongBox *box = [self analyze:[NSURL fileURLWithPath:key] gpu:gpu];
		dispatch_async(dispatch_get_main_queue(), ^{
			// the library only needs the record on disk; keep in memory what Music is playing
			@synchronized (self) {
				if (!box) [self->_failed addObject:key];
				else if (!fromLibrary) self->_songs[key] = box;
			}
			self->_busy = nil;
			if ([self->_scanTodo containsObject:key]) {
				[self->_scanTodo removeObject:key];
				if (box) self->_libraryAnalysed++; else self->_libraryFailed++;
				[self reportLibrary];
			}
			if (fromLibrary && ++self->_scanDone % 5 == 0) BFLog(@"scan: %lu/%lu analysed in %.0fs", (unsigned long)self->_scanDone,
				(unsigned long)self->_scanTotal, CFAbsoluteTimeGetCurrent() - self->_scanStart);
			if (fromLibrary && self->_library.count == 0) BFLog(@"scan: done, %lu songs in %.0fs", (unsigned long)self->_scanDone,
				CFAbsoluteTimeGetCurrent() - self->_scanStart);
			[self considerCurrent];
			[self pump];
		});
	});
}

// On _work: the song from its cache record, or analysed (its first and last ~89 s) and cached. nil if unusable.
- (BFSongBox *)analyze:(NSURL *)url gpu:(BOOL)gpu {
	BFSongBox *box = [BFSongBox new];
	if (!_analyzer && !_noModel) {
		NSURL *model = BFModelURL();
		NSError *e = nil;
		CFAbsoluteTime t = CFAbsoluteTimeGetCurrent();
		Bench(model);
		_analyzer = model ? [[BFAnalyzer alloc] initWithModelURL:model error:&e] : nil;
		if (_analyzer) BFLog(@"engine: model %@ (%@) loaded in %.2fs", model.path, ModelVersion(), CFAbsoluteTimeGetCurrent() - t);
		else {
			_noModel = YES;
			BFLog(@"engine: model not available (%@): %@ — BeatFade is off", model.path ?: @"package com.qn.beatfade.model not installed", e);
		}
	}
	NSString *cache = CachePath(url, ModelVersion());
	BOOL ok = NO;
	if (CacheRead(cache, &box->song)) ok = YES;
	else if (_analyzer) {
		double timings[4] = {0};
		BOOL usedGPU = NO;
		NSError *e = nil;
		CFAbsoluteTime t = CFAbsoluteTimeGetCurrent();
		@autoreleasepool { ok = [_analyzer analyzeURL:url windowed:YES gpu:gpu song:&box->song timings:timings usedGPU:&usedGPU error:&e]; }
		if (ok) {
			CacheWrite(cache, &box->song);
			BFLog(@"engine: analysed %@ in %.2fs on the %@ (decode %.2f, mel %.2f, model %.2f): %.0fs, beats up to %.0fs and from %.0fs, %zu beats",
				url.lastPathComponent, CFAbsoluteTimeGetCurrent() - t, usedGPU ? @"GPU" : @"CPU", timings[0], timings[1], timings[2],
				box->song.duration, box->song.head_end, box->song.tail_start, box->song.nbeats);
		} else BFLog(@"engine: analysis FAILED for %@: %@", url.lastPathComponent, e);
	}
	return ok && box->song.nbeats >= 8 ? box : nil;
}

#pragma mark Seams

- (void)musicCurrentItem:(AVPlayerItem *)item {
	if (!BFEnabled()) return;
	if (!_foreground && [UIApplication sharedApplication].applicationState == UIApplicationStateActive) [self becameActive];
	if (item == _current) return;
	_current = item;
	BFLog(@"engine: Music is playing %@", FileURL(item).lastPathComponent ?: @"(not a local file)");
	[self noteItem:item];
	[self considerCurrent];
}

- (void)forgetAnalyses {
	@synchronized (self) {
		[_songs removeAllObjects];
		[_failed removeAllObjects];
		[_pairsDone removeAllObjects];
	}
	NSFileManager *manager = [NSFileManager defaultManager];
	NSUInteger n = 0;
	for (NSString *name in [manager contentsOfDirectoryAtPath:CacheDir() error:NULL])
		if ([name.pathExtension isEqualToString:@"bf"] && [manager removeItemAtPath:[CacheDir() stringByAppendingPathComponent:name] error:NULL]) n++;
	BFLog(@"engine: rescan: %lu analysis file(s) deleted", (unsigned long)n);
}

// Main thread: renders the seam current -> next once both analyses are there.
- (void)considerCurrent {
	// Local -> Local is not supported: no seam is rendered, Music plays its own crossfade (Live/BFLive.m says so in a toast)
//	AVPlayerItem *a = _current, *b = a ? [self successorOf:a] : nil;
//	NSURL *ua = a ? LocalURL(a) : nil, *ub = b ? LocalURL(b) : nil;
//	BFSongBox *sa = [self songFor:ua], *sb = [self songFor:ub];
//	if (!sa || !sb || [ua isEqual:ub]) return;
//	if ([self holdBack:@"render"]) return;
//	NSString *pair = [NSString stringWithFormat:@"%p|%p", a, b];
//	@synchronized (self) {
//		if ([_pairsDone containsObject:pair]) return;
//		[_pairsDone addObject:pair];
//	}
//	int n = ++_seamCounter;
//	__weak AVPlayerItem *wa = a, *wb = b;
//	dispatch_async(_work, ^{
//		BFSeamFile *file = [self renderFrom:ua songA:sa to:ub songB:sb number:n];
//		if (!file) return;
//		dispatch_async(dispatch_get_main_queue(), ^{
//			AVPlayerItem *oa = wa, *ob = wb;
//			if (oa && ob && self.onSeamReady) self.onSeamReady(oa, ob, file);
//			else [self finishedWithSeam:file];
//		});
//	});
}

// On _work.
- (BFSeamFile *)renderFrom:(NSURL *)ua songA:(BFSongBox *)sa to:(NSURL *)ub songB:(BFSongBox *)sb number:(int)n {
	bf_plan plan;
	if (bf_plan_make(&sa->song, &sb->song, -1, &plan) != 0) {
		BFLog(@"engine: no plan for %@ -> %@", ua.lastPathComponent, ub.lastPathComponent);
		BFToastFallback([NSString stringWithFormat:@"%@ -> %@", ua.lastPathComponent, ub.lastPathComponent], YES, YES, @"No plan");
		return nil;
	}
	double limit = BFTempoSkipLimit(), gap = BFTempoGap(plan.tempo_a, plan.tempo_b);
	if (BFTempoGapTooBig(gap, limit)) {
		BFLog(@"engine: %@ -> %@: tempo %.1f -> %.1f is %.0f %% apart (limit %.0f %%): skipped", ua.lastPathComponent, ub.lastPathComponent,
			plan.tempo_a, plan.tempo_b, gap * 100, limit * 100);
		BFToastFallback([NSString stringWithFormat:@"%@ -> %@", ua.lastPathComponent, ub.lastPathComponent], YES, YES, [NSString stringWithFormat:@"Tempo gap %.0f%%", gap * 100]);
		return nil;
	}
	CFAbsoluteTime t = CFAbsoluteTimeGetCurrent();
	bf_seam seam;
	double peak = 0;
	NSError *e = nil;
	NSData *pcm;
	@autoreleasepool { pcm = BFRenderSeam(ua, ub, &plan, &sa->song, &sb->song, &seam, &peak, &e); }
	if (!pcm) { BFLog(@"engine: render FAILED %@ -> %@: %@", ua.lastPathComponent, ub.lastPathComponent, e); BFToastFallback([NSString stringWithFormat:@"%@ -> %@", ua.lastPathComponent, ub.lastPathComponent], YES, YES, @"Render failed"); return nil; }
	// fade in over the first START_FADE_S: Music's outgoing item fades out over the same span
	NSMutableData *data = [pcm mutableCopy];
	float *x = data.mutableBytes;
	long fade = lround(START_FADE_S * BF_SEAM_SR);
	for (long i = 0; i < fade && i < seam.frames; i++) { float g = (float)i / fade; x[2 * i] *= g; x[2 * i + 1] *= g; }
	NSURL *url = [NSURL fileURLWithPath:[[NSTemporaryDirectory() stringByAppendingPathComponent:@"BeatFade"] stringByAppendingPathComponent:[NSString stringWithFormat:@"seam-%d.wav", n]]];
	if (!BFWriteWAV(url, data, BF_SEAM_SR, 2)) { BFLog(@"engine: cannot write %@", url.path); BFToastFallback([NSString stringWithFormat:@"%@ -> %@", ua.lastPathComponent, ub.lastPathComponent], YES, YES, @"Render failed"); return nil; }
	BFSeamFile *file = [BFSeamFile new];
	file.url = url; file.plan = plan; file.seam = seam; file.outgoingDuration = sa->song.duration;
	BFLog(@"engine: seam %@ -> %@ rendered in %.2fs: %@ tempo %.1f -> %.1f, seam %.2f..%.2f (%.1fs), drop %.2f, incoming alone from %.2f, incoming at %.2f at the end, limiter %.1f dB",
		ua.lastPathComponent, ub.lastPathComponent, CFAbsoluteTimeGetCurrent() - t, plan.style == BF_STYLE_BEATMATCH ? @"beat-match" : @"ring-out",
		plan.tempo_a, plan.tempo_b, seam.start, seam.end, seam.end - seam.start, seam.t_drop, seam.handoff_from, seam.b_at_end, peak);
	return file;
}

// While a seam plays, no decoding or model work: it ran right when Music moved to the next song, and a stutter was
// heard there (the decoder's audio queues attach to the output device). The work waits for -seamEnded; the next seam
// still has the whole song to get ready.
- (BOOL)holdBack:(NSString *)what {
	if (![BFTransition isPlayingSeam]) return NO;
	if (!_heldBack) BFLog(@"engine: %@ held back while the seam plays", what);
	_heldBack = YES;
	return YES;
}

- (void)seamEnded {
	if (!_heldBack) return;
	_heldBack = NO;
	BFLog(@"engine: seam over, held-back work starts");
	[self considerCurrent];
	[self pump];
}

- (void)finishedWithSeam:(BFSeamFile *)seam {
	if (seam.url) [[NSFileManager defaultManager] removeItemAtURL:seam.url error:nil];
}

@end
