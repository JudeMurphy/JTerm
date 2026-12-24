#import <Cocoa/Cocoa.h>
#import "Terminal.h"

@protocol SessionDisplay
- (void)sessionUpdated;
@end

@interface Session : NSObject
@property(readonly) Terminal *terminal;
@property(readonly) BOOL busy;
@property(readonly) NSString *directory;
@property(readonly) NSString *tty;
@property(readonly) NSString *process;
- (BOOL)canQueue:(NSUInteger)length;
- (instancetype)initWithRows:(int)rows cols:(int)cols directory:(NSString *)directory view:(NSView<SessionDisplay> *)view error:(NSError **)error;
- (void)resizeRows:(int)rows cols:(int)cols;
- (void)send:(NSString *)string;
- (void)close;
@end
