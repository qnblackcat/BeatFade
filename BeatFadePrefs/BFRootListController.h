#import <Preferences/PSListController.h>

// reads and writes our keys through BFPrefs (jbroot plist) instead of cfprefsd
@interface BFRootListController : PSListController
@end
