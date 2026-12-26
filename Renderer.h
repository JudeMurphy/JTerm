#import <Cocoa/Cocoa.h>
#import <QuartzCore/CAMetalLayer.h>
#import "Terminal.h"

@protocol MTLRenderPipelineState;

NSString *cellString(VTermScreenCell cell);

@interface Renderer : NSObject
+ (id<MTLRenderPipelineState>)preparePipeline:(NSError **)error;
@property(copy) NSString *fontName;
@property(readonly) NSSize cellSize;
- (instancetype)initWithLayer:(CAMetalLayer *)layer error:(NSError **)error;
- (void)setFontSize:(CGFloat)points scale:(CGFloat)scale;
- (void)draw:(Terminal *)t offset:(int)offset selection:(NSRange)selection focused:(BOOL)focused;
@end
