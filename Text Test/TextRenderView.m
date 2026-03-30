#import "TextRenderView.h"

@implementation TextRenderView

- (BOOL)isFlipped {
    return YES;
}

- (void)drawRect:(NSRect)dirtyRect {
    [super drawRect:dirtyRect];

    // Fill entire view with background color
    if (self.fillColor) {
        [self.fillColor setFill];
        NSRectFill(self.bounds);
    }

    if (self.renderedImage) {
        [NSGraphicsContext saveGraphicsState];
        [[NSGraphicsContext currentContext] setImageInterpolation:NSImageInterpolationNone];
        [self.renderedImage drawInRect:NSMakeRect(0, 0, self.imageDrawSize.width, self.imageDrawSize.height)
                              fromRect:NSZeroRect
                             operation:NSCompositeSourceOver
                              fraction:1.0
                        respectFlipped:YES
                                 hints:nil];
        [NSGraphicsContext restoreGraphicsState];
    }
}

@end
