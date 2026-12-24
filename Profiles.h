#import <Cocoa/Cocoa.h>
#import "Terminal.h"

#define Prefs NSUserDefaults.standardUserDefaults
NSColor *termColor(unsigned rgb);
NSDictionary *profiles(void);
NSDictionary *defaultProfile(void);
NSDictionary *readProfile(NSURL *url);
BOOL writeProfile(NSDictionary *profile, NSURL *url, NSError **error);
NSDictionary *editProfile(NSDictionary *profile);
NSString *askText(NSString *title, NSString *value, NSString *action);
