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
        // Draw image at top-left at its natural (already scaled) size
        NSSize imgSize = self.renderedImage.size;
        [NSGraphicsContext saveGraphicsState];
        [[NSGraphicsContext currentContext] setImageInterpolation:NSImageInterpolationNone];
        [self.renderedImage drawInRect:NSMakeRect(0, 0, imgSize.width, imgSize.height)];
        [NSGraphicsContext restoreGraphicsState];
    }
}

@end
