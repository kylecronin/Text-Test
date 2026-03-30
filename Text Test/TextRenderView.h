#import <Cocoa/Cocoa.h>

@interface TextRenderView : NSView

@property (nonatomic, strong) NSImage *renderedImage;
@property (nonatomic, assign) NSSize imageDrawSize;
@property (nonatomic, strong) NSColor *fillColor;

@end
