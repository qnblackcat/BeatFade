#import "BFLog.h"
#include <roothide.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

static NSString *LogDirectory(void) {
	return jbroot(@"/var/mobile/Library/Caches/BeatFade");
}

NSString *BFLogPath(void) {
	return [LogDirectory() stringByAppendingPathComponent:@"BeatFade.log"];
}

// The first directory this process may really write to. The jbroot folder is the one Settings reads; the app's own tmp
// folder is the fallback because the sandbox always allows it.
static NSString *WritableDirectory(void) {
	static NSString *directory;
	static BOOL failed;
	if (directory || failed) return directory;
	for (NSString *candidate in @[LogDirectory(), NSTemporaryDirectory()]) {
		if (![[NSFileManager defaultManager] createDirectoryAtPath:candidate withIntermediateDirectories:YES attributes:nil error:NULL]) continue;
		// access() can say yes where the sandbox still refuses open(): try a real file
		NSString *probe = [candidate stringByAppendingPathComponent:@".probe"];
		int fd = open(probe.fileSystemRepresentation, O_WRONLY | O_CREAT, 0644);
		if (fd < 0) continue;
		close(fd);
		unlink(probe.fileSystemRepresentation);
		directory = candidate;
		// the rotated file of older builds
		unlink([directory stringByAppendingPathComponent:@"BeatFade.log.1"].fileSystemRepresentation);
		return directory;
	}
	failed = YES;
	return nil;
}

// the newest part of a string, from a whole line
static NSString *Tail(NSString *text, NSUInteger maxLength) {
	if (text.length <= maxLength) return text;
	NSString *tail = [text substringFromIndex:text.length - maxLength];
	NSRange newline = [tail rangeOfString:@"\n"];
	return newline.location == NSNotFound ? tail : [tail substringFromIndex:NSMaxRange(newline)];
}

void BFLogWrite(NSString *format, ...) {
	va_list args;
	va_start(args, format);
	NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
	va_end(args);
	NSLog(@"[BeatFade] %@", message);

	static dispatch_queue_t queue;
	static NSDateFormatter *formatter;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		queue = dispatch_queue_create("com.qn.beatfade.log", DISPATCH_QUEUE_SERIAL);
		formatter = [NSDateFormatter new];
		formatter.dateFormat = @"MM-dd HH:mm:ss.SSS";
	});
	NSString *line = [NSString stringWithFormat:@"%@ %@[%d] %@\n", [formatter stringFromDate:[NSDate date]],
		NSProcessInfo.processInfo.processName, getpid(), message];
	dispatch_async(queue, ^{
		NSString *directory = WritableDirectory();
		if (!directory) return;
		NSString *path = [directory stringByAppendingPathComponent:@"BeatFade.log"];
		struct stat st;
		if (stat(path.fileSystemRepresentation, &st) == 0 && st.st_size >= BFLogFileMaxBytes) {
			// one file only: keep its newest half
			NSString *old = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL] ?: @"";
			[Tail(old, BFLogFileMaxBytes / 2) writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
		}
		int fd = open(path.fileSystemRepresentation, O_WRONLY | O_APPEND | O_CREAT, 0644);
		if (fd < 0) return;
		NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
		write(fd, data.bytes, data.length);
		close(fd);
	});
}

NSString *BFLogFileRead(NSUInteger maxBytes) {
	NSString *log = [NSString stringWithContentsOfFile:BFLogPath() encoding:NSUTF8StringEncoding error:NULL] ?: @"";
	return Tail(log, maxBytes);
}

void BFLogFileClear(void) {
	[[NSFileManager defaultManager] removeItemAtPath:BFLogPath() error:NULL];
}
