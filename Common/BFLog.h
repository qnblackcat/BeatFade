#import <Foundation/Foundation.h>
#import "BFPrefs.h"

#ifdef __cplusplus
extern "C" {
#endif

// BFLog is the only way to log, and it does nothing unless Debug is on (Settings → BeatFade → Troubleshooting). A
// macro, so the arguments are not even evaluated when Debug is off. While on, each line goes to NSLog with the
// "[BeatFade]" prefix and is appended to one log file (BFLogPath), cut to its newest half once it passes
// BFLogFileMaxBytes. Music and Settings share it.

#define BFLogFileMaxBytes (512 * 1024)

#define BFLog(fmt, ...) do { if (BFDebugEnabled()) BFLogWrite(@"" fmt, ##__VA_ARGS__); } while (0)

// What BFLog calls once Debug is known to be on; don't call it directly.
void BFLogWrite(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);

// jbroot's /var/mobile/Library/Caches/BeatFade/BeatFade.log
NSString *BFLogPath(void);
// the log, limited to its last maxBytes characters (from a whole line)
NSString *BFLogFileRead(NSUInteger maxBytes);
void BFLogFileClear(void);

#ifdef __cplusplus
}
#endif
