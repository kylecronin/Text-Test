#import <Cocoa/Cocoa.h>

@interface BitmapFontRenderer : NSObject

- (instancetype)initWithFontPath:(NSString *)path;

/// The font file path this renderer was initialized with
@property (nonatomic, readonly, copy) NSString *fontPath;

/// Available ppem sizes that have bitmap strikes
@property (nonatomic, readonly) NSArray *availableSizes;

/// Render a string into a CGBitmapContext using bitmap strikes.
/// Returns the total advance width in pixels.
- (CGFloat)renderString:(NSString *)string
                atPoint:(CGPoint)origin
                   ppem:(NSInteger)ppem
               maxWidth:(CGFloat)maxWidth
            intoContext:(CGContextRef)ctx
             foreground:(CGColorRef)fgColor
              kernExtra:(CGFloat)kernExtra;

/// Measure text dimensions at the given ppem with word wrapping.
/// Returns the size in pixels.
- (NSSize)measureString:(NSString *)string
                   ppem:(NSInteger)ppem
               maxWidth:(CGFloat)maxWidth
              kernExtra:(CGFloat)kernExtra;

/// Get line metrics for a ppem size.
- (void)getMetricsForPPEM:(NSInteger)ppem
                 ascender:(CGFloat *)outAscender
                descender:(CGFloat *)outDescender;

/// Find the nearest available ppem to the requested size.
/// Returns 0 if no strikes are available.
- (NSInteger)nearestPPEM:(NSInteger)requestedPPEM;

/// Get the hdmx integer advance width for a glyph ID at a given ppem.
/// Returns 0 if no hdmx data is available for this glyph/ppem.
- (uint8_t)hdmxAdvanceForGlyphID:(uint16_t)glyphID ppem:(NSInteger)ppem;

/// Check whether hdmx data exists for the given ppem.
- (BOOL)hasHdmxForPPEM:(NSInteger)ppem;

/// Get the bdat bitmap strike advance width for a character at a given ppem.
/// Returns 0 if no bitmap strike exists for this character/ppem.
- (uint8_t)bdatAdvanceForCharacter:(unichar)ch ppem:(NSInteger)ppem;

/// Whether this renderer is using NFNT resources (vs. bloc/bdat TrueType strikes).
@property (nonatomic, readonly) BOOL usesNFNT;

/// Diagnostic string showing available strikes and data source info.
- (NSString *)diagnosticInfoForPPEM:(NSInteger)ppem;

@end
