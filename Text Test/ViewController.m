#import "ViewController.h"
#import "TextRenderView.h"
#import "BitmapFontRenderer.h"
#import <CoreText/CoreText.h>
#import <dlfcn.h>

// Private CG SPI for font hinting control — not in public headers
typedef void (*CGContextSetAllowsFontHintingFunc)(CGContextRef, bool);
static CGContextSetAllowsFontHintingFunc _setAllowsFontHinting;

__attribute__((constructor))
static void _resolveFontHintingSPI(void) {
    _setAllowsFontHinting = dlsym(RTLD_DEFAULT, "CGContextSetAllowsFontHinting");
}

@implementation ViewController

#pragma mark - Helpers

- (NSTextField *)makeLabelWithString:(NSString *)string {
    NSTextField *label = [[NSTextField alloc] initWithFrame:NSZeroRect];
    [label setStringValue:string];
    [label setBezeled:NO];
    [label setDrawsBackground:NO];
    [label setEditable:NO];
    [label setSelectable:NO];
    return label;
}

- (NSButton *)makeCheckboxWithTitle:(NSString *)title action:(SEL)action {
    NSButton *button = [[NSButton alloc] initWithFrame:NSZeroRect];
    [button setTitle:title];
    [button setButtonType:NSSwitchButton];
    [button setTarget:self];
    [button setAction:action];
    return button;
}

#pragma mark - View Lifecycle

- (void)loadView {
    self.view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 350, 450)];

    // Default state
    self.displayText = @"The quick brown fox jumps over the lazy dog.";
    self.textBackgroundColor = [NSColor whiteColor];
    self.textForegroundColor = [NSColor blackColor];
    self.antialiased = YES;
    self.fontSmoothing = YES;
    self.hinting = YES;
    self.subpixelPositioning = YES;
    self.subpixelQuantization = YES;
    self.retinaEnabled = YES;
    self.ligatureLevel = 1;
    self.inspectorScale = 1.0;
    self.isEditing = NO;

    [self buildUI];
    [self loadSettings];
    [self updateFont];

    // Listen for resize instead of viewDidLayout (which requires 10.10)
    self.scrollView.postsFrameChangedNotifications = YES;
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(scrollViewResized:)
                                                 name:NSViewFrameDidChangeNotification
                                               object:self.scrollView];

    [self renderText];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

#pragma mark - UI Construction

- (void)buildUI {
    CGFloat margin = 12;
    CGFloat controlsSpacing = 12;
    NSRect viewBounds = self.view.bounds;
    CGFloat viewWidth = viewBounds.size.width;
    CGFloat viewHeight = viewBounds.size.height;

    // Build controls first to know their height
    CGFloat rowHeight = 26;
    CGFloat spacing = 8;
    CGFloat controlsHeight = 11 * rowHeight + 10 * spacing;

    // --- Controls container (bottom, fixed height) ---
    NSView *controlsContainer = [[NSView alloc] initWithFrame:NSMakeRect(
        margin, margin, viewWidth - margin * 2, controlsHeight)];
    controlsContainer.autoresizingMask = NSViewWidthSizable | NSViewMaxYMargin;
    [self.view addSubview:controlsContainer];

    // --- Scroll view (top, fills remaining space) ---
    CGFloat scrollY = margin + controlsHeight + controlsSpacing;
    self.scrollView = [[NSScrollView alloc] initWithFrame:NSMakeRect(
        margin, scrollY, viewWidth - margin * 2, viewHeight - scrollY - margin)];
    self.scrollView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    self.scrollView.hasVerticalScroller = YES;
    self.scrollView.hasHorizontalScroller = YES;
    self.scrollView.autohidesScrollers = YES;
    self.scrollView.borderType = NSBezelBorder;
    [self.view addSubview:self.scrollView];

    // Render view (document view for non-editing mode)
    self.renderView = [[TextRenderView alloc] initWithFrame:NSMakeRect(0, 0, 100, 100)];

    // Text view (document view for editing mode)
    self.textView = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 100, 100)];
    self.textView.minSize = NSMakeSize(0, 0);
    self.textView.maxSize = NSMakeSize(CGFLOAT_MAX, CGFLOAT_MAX);
    self.textView.verticallyResizable = YES;
    self.textView.horizontallyResizable = NO;
    self.textView.textContainer.containerSize = NSMakeSize(self.scrollView.contentSize.width, CGFLOAT_MAX);
    self.textView.textContainer.widthTracksTextView = YES;
    self.textView.richText = NO;

    self.scrollView.documentView = self.renderView;

    [self buildControlsInContainer:controlsContainer];
}

- (void)buildControlsInContainer:(NSView *)container {
    CGFloat rowHeight = 26;
    CGFloat spacing = 8;
    CGFloat labelWidth = 55;

    // 11 rows with spacing between them
    CGFloat totalHeight = 11 * rowHeight + 10 * spacing;
    CGFloat y = totalHeight;

    // --- Edit Button (top) ---
    y -= rowHeight;
    self.editButton = [[NSButton alloc] initWithFrame:NSMakeRect(0, y, 280, rowHeight)];
    [self.editButton setTitle:@"Edit Text"];
    [self.editButton setAlternateTitle:@"Done Editing"];
    [self.editButton setButtonType:NSPushOnPushOffButton];
    [self.editButton setBezelStyle:NSRoundedBezelStyle];
    [self.editButton setTarget:self];
    [self.editButton setAction:@selector(toggleEditing:)];
    [container addSubview:self.editButton];

    // --- Font Family ---
    y -= (rowHeight + spacing);
    NSTextField *fontLabel = [self makeLabelWithString:@"Font:"];
    fontLabel.frame = NSMakeRect(0, y, labelWidth, rowHeight);
    [container addSubview:fontLabel];

    self.fontFamilyPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(labelWidth, y, 225, rowHeight) pullsDown:NO];
    NSArray *families = [[NSFontManager sharedFontManager] availableFontFamilies];
    families = [families sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
    for (NSString *family in families) {
        [self.fontFamilyPopup addItemWithTitle:family];
    }
    [self.fontFamilyPopup selectItemWithTitle:@"Helvetica"];
    if (self.fontFamilyPopup.indexOfSelectedItem == -1) {
        [self.fontFamilyPopup selectItemAtIndex:0];
    }
    self.fontFamilyPopup.target = self;
    self.fontFamilyPopup.action = @selector(fontSettingChanged:);
    [container addSubview:self.fontFamilyPopup];

    // --- Size + Variant (same row) ---
    y -= (rowHeight + spacing);
    NSTextField *sizeLabel = [self makeLabelWithString:@"Size:"];
    sizeLabel.frame = NSMakeRect(0, y, labelWidth, rowHeight);
    [container addSubview:sizeLabel];

    self.fontSizeField = [[NSTextField alloc] initWithFrame:NSMakeRect(labelWidth, y, 45, rowHeight)];
    self.fontSizeField.stringValue = @"14";
    self.fontSizeField.target = self;
    self.fontSizeField.action = @selector(fontSettingChanged:);
    [container addSubview:self.fontSizeField];

    self.fontSizeStepper = [[NSStepper alloc] initWithFrame:NSMakeRect(labelWidth + 47, y, 19, rowHeight)];
    self.fontSizeStepper.minValue = 4;
    self.fontSizeStepper.maxValue = 200;
    self.fontSizeStepper.integerValue = 14;
    self.fontSizeStepper.increment = 1;
    self.fontSizeStepper.valueWraps = NO;
    self.fontSizeStepper.target = self;
    self.fontSizeStepper.action = @selector(stepperChanged:);
    [container addSubview:self.fontSizeStepper];

    self.variantPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(labelWidth + 75, y, 130, rowHeight) pullsDown:NO];
    [self.variantPopup addItemWithTitle:@"Regular"];
    [self.variantPopup addItemWithTitle:@"Bold"];
    [self.variantPopup addItemWithTitle:@"Italic"];
    [self.variantPopup addItemWithTitle:@"Bold Italic"];
    self.variantPopup.target = self;
    self.variantPopup.action = @selector(fontSettingChanged:);
    [container addSubview:self.variantPopup];

    // --- Kern ---
    y -= (rowHeight + spacing);
    NSTextField *kernLabel = [self makeLabelWithString:@"Kern:"];
    kernLabel.frame = NSMakeRect(0, y, labelWidth, rowHeight);
    [container addSubview:kernLabel];

    self.kernField = [[NSTextField alloc] initWithFrame:NSMakeRect(labelWidth, y, 55, rowHeight)];
    self.kernField.stringValue = @"0.0";
    self.kernField.target = self;
    self.kernField.action = @selector(kernChanged:);
    [container addSubview:self.kernField];

    self.kernStepper = [[NSStepper alloc] initWithFrame:NSMakeRect(labelWidth + 57, y, 19, rowHeight)];
    self.kernStepper.minValue = -20.0;
    self.kernStepper.maxValue = 50.0;
    self.kernStepper.doubleValue = 0.0;
    self.kernStepper.increment = 0.5;
    self.kernStepper.valueWraps = NO;
    self.kernStepper.target = self;
    self.kernStepper.action = @selector(kernStepperChanged:);
    [container addSubview:self.kernStepper];

    // --- Foreground + Background Colors (same row) ---
    y -= (rowHeight + spacing);
    NSTextField *fgLabel = [self makeLabelWithString:@"FG:"];
    fgLabel.frame = NSMakeRect(0, y, 25, rowHeight);
    [container addSubview:fgLabel];

    self.foregroundColorWell = [[NSColorWell alloc] initWithFrame:NSMakeRect(25, y, 44, rowHeight)];
    self.foregroundColorWell.color = [NSColor blackColor];
    self.foregroundColorWell.target = self;
    self.foregroundColorWell.action = @selector(foregroundColorChanged:);
    [container addSubview:self.foregroundColorWell];

    NSTextField *bgLabel = [self makeLabelWithString:@"BG:"];
    bgLabel.frame = NSMakeRect(80, y, 25, rowHeight);
    [container addSubview:bgLabel];

    self.backgroundColorWell = [[NSColorWell alloc] initWithFrame:NSMakeRect(105, y, 44, rowHeight)];
    self.backgroundColorWell.color = [NSColor whiteColor];
    self.backgroundColorWell.target = self;
    self.backgroundColorWell.action = @selector(backgroundColorChanged:);
    [container addSubview:self.backgroundColorWell];

    // --- Antialiasing + Smoothing + Hinting (same row) ---
    y -= (rowHeight + spacing);
    self.antialiasCheckbox = [self makeCheckboxWithTitle:@"Antialias" action:@selector(renderOptionChanged:)];
    self.antialiasCheckbox.frame = NSMakeRect(0, y, 88, rowHeight);
    self.antialiasCheckbox.state = NSOnState;
    [container addSubview:self.antialiasCheckbox];

    self.smoothingCheckbox = [self makeCheckboxWithTitle:@"Smooth" action:@selector(renderOptionChanged:)];
    self.smoothingCheckbox.frame = NSMakeRect(88, y, 80, rowHeight);
    self.smoothingCheckbox.state = NSOnState;
    [container addSubview:self.smoothingCheckbox];

    self.hintingCheckbox = [self makeCheckboxWithTitle:@"Hinting" action:@selector(renderOptionChanged:)];
    self.hintingCheckbox.frame = NSMakeRect(168, y, 80, rowHeight);
    self.hintingCheckbox.state = NSOnState;
    [container addSubview:self.hintingCheckbox];

    // --- Subpixel Positioning + Quantization (same row) ---
    y -= (rowHeight + spacing);
    self.subpixelPosCheckbox = [self makeCheckboxWithTitle:@"Subpixel Pos" action:@selector(renderOptionChanged:)];
    self.subpixelPosCheckbox.frame = NSMakeRect(0, y, 120, rowHeight);
    self.subpixelPosCheckbox.state = NSOnState;
    [container addSubview:self.subpixelPosCheckbox];

    self.subpixelQuantCheckbox = [self makeCheckboxWithTitle:@"Sub Quant" action:@selector(renderOptionChanged:)];
    self.subpixelQuantCheckbox.frame = NSMakeRect(125, y, 100, rowHeight);
    self.subpixelQuantCheckbox.state = NSOnState;
    [container addSubview:self.subpixelQuantCheckbox];

    // --- Retina + Ligatures (same row) ---
    y -= (rowHeight + spacing);
    self.retinaCheckbox = [self makeCheckboxWithTitle:@"Retina" action:@selector(renderOptionChanged:)];
    self.retinaCheckbox.frame = NSMakeRect(0, y, 80, rowHeight);
    self.retinaCheckbox.state = NSOnState;
    [container addSubview:self.retinaCheckbox];

    NSTextField *ligLabel = [self makeLabelWithString:@"Lig:"];
    ligLabel.frame = NSMakeRect(90, y, 28, rowHeight);
    [container addSubview:ligLabel];

    self.ligaturesPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(118, y, 110, rowHeight) pullsDown:NO];
    [self.ligaturesPopup addItemWithTitle:@"None"];
    [self.ligaturesPopup addItemWithTitle:@"Default"];
    [self.ligaturesPopup addItemWithTitle:@"All"];
    [self.ligaturesPopup selectItemAtIndex:1];
    self.ligaturesPopup.target = self;
    self.ligaturesPopup.action = @selector(ligaturesChanged:);
    [container addSubview:self.ligaturesPopup];

    // --- Bitmap Strikes + Integer Widths ---
    y -= (rowHeight + spacing);
    self.bitmapStrikesCheckbox = [self makeCheckboxWithTitle:@"Bitmap Strikes" action:@selector(renderOptionChanged:)];
    self.bitmapStrikesCheckbox.frame = NSMakeRect(0, y, 130, rowHeight);
    self.bitmapStrikesCheckbox.state = NSOffState;
    [container addSubview:self.bitmapStrikesCheckbox];

    self.integerWidthsCheckbox = [self makeCheckboxWithTitle:@"Int Widths" action:@selector(renderOptionChanged:)];
    self.integerWidthsCheckbox.frame = NSMakeRect(130, y, 110, rowHeight);
    self.integerWidthsCheckbox.state = NSOffState;
    [container addSubview:self.integerWidthsCheckbox];

    // --- Inspector Scale ---
    y -= (rowHeight + spacing);
    NSTextField *scaleLabel = [self makeLabelWithString:@"Scale:"];
    scaleLabel.frame = NSMakeRect(0, y, labelWidth, rowHeight);
    [container addSubview:scaleLabel];

    self.scalePopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(labelWidth, y, 225, rowHeight) pullsDown:NO];
    [self.scalePopup addItemWithTitle:@"50%"];
    [self.scalePopup addItemWithTitle:@"100%"];
    [self.scalePopup addItemWithTitle:@"200%"];
    [self.scalePopup addItemWithTitle:@"300%"];
    [self.scalePopup addItemWithTitle:@"400%"];
    [self.scalePopup addItemWithTitle:@"500%"];
    [self.scalePopup selectItemWithTitle:@"100%"];
    self.scalePopup.target = self;
    self.scalePopup.action = @selector(scaleChanged:);
    [container addSubview:self.scalePopup];
}

#pragma mark - Font Management

- (void)updateFont {
    NSString *family = self.fontFamilyPopup ? self.fontFamilyPopup.titleOfSelectedItem : @"Helvetica";
    CGFloat size = self.fontSizeField ? self.fontSizeField.floatValue : 14.0;
    if (size < 4) size = 4;

    NSFont *font = [NSFont fontWithName:family size:size];
    if (!font) {
        font = [NSFont systemFontOfSize:size];
    }

    NSString *variant = self.variantPopup ? self.variantPopup.titleOfSelectedItem : @"Regular";
    NSFontManager *fm = [NSFontManager sharedFontManager];

    if ([variant isEqualToString:@"Bold"]) {
        font = [fm convertFont:font toHaveTrait:NSBoldFontMask];
    } else if ([variant isEqualToString:@"Italic"]) {
        font = [fm convertFont:font toHaveTrait:NSItalicFontMask];
    } else if ([variant isEqualToString:@"Bold Italic"]) {
        font = [fm convertFont:font toHaveTrait:NSBoldFontMask | NSItalicFontMask];
    }

    self.currentFont = font;
}

#pragma mark - Rendering

- (void)renderText {
    if (!self.displayText || !self.currentFont) return;

    CGFloat visibleWidth = self.scrollView.contentSize.width;
    if (visibleWidth <= 0) visibleWidth = 334; // fallback
    CGFloat baseWidth = visibleWidth / self.inspectorScale;
    CGFloat textInset = 8.0;
    CGFloat contentWidth = baseWidth - textInset * 2;

    NSImage *image;
    CGFloat textWidth, textHeight;

    if (self.useBitmapStrikes) {
        image = [self renderBitmapStrikesWithBaseWidth:baseWidth
                                            textInset:textInset
                                         contentWidth:contentWidth
                                            textWidth:&textWidth
                                           textHeight:&textHeight];
    } else {
        image = [self renderCoreTextWithBaseWidth:baseWidth
                                        textInset:textInset
                                     contentWidth:contentWidth
                                        textWidth:&textWidth
                                       textHeight:&textHeight];
    }

    if (!image) return;

    // Update render view — ensure it fills the entire scroll view content area
    CGFloat scaledWidth = textWidth * self.inspectorScale;
    CGFloat scaledHeight = textHeight * self.inspectorScale;
    NSSize visibleSize = self.scrollView.contentSize;
    CGFloat viewWidth = MAX(scaledWidth, visibleSize.width);
    CGFloat viewHeight = MAX(scaledHeight, visibleSize.height);

    self.renderView.fillColor = self.textBackgroundColor;
    self.renderView.renderedImage = image;
    self.renderView.imageDrawSize = NSMakeSize(scaledWidth, scaledHeight);
    [self.renderView setFrameSize:NSMakeSize(viewWidth, viewHeight)];
    [self.renderView setNeedsDisplay:YES];
}

- (NSImage *)renderBitmapStrikesWithBaseWidth:(CGFloat)baseWidth
                                    textInset:(CGFloat)textInset
                                 contentWidth:(CGFloat)contentWidth
                                    textWidth:(CGFloat *)outTextWidth
                                   textHeight:(CGFloat *)outTextHeight {
    // Lazily init the bitmap renderer with the current font's file
    NSFont *font = self.currentFont;
    CTFontRef ctFont = CTFontCreateWithName((__bridge CFStringRef)font.fontName,
                                            font.pointSize, NULL);
    NSURL *fontURL = (__bridge_transfer NSURL *)CTFontCopyAttribute(ctFont, kCTFontURLAttribute);
    CFRelease(ctFont);

    NSString *fontPath = fontURL.path;
    if (!fontPath) return nil;

    // Recreate renderer if font changed
    if (!self.bitmapRenderer || ![fontPath isEqualToString:self.bitmapRenderer.fontPath]) {
        self.bitmapRenderer = [[BitmapFontRenderer alloc] initWithFontPath:fontPath];
    }
    if (!self.bitmapRenderer) return nil;

    // Map font point size to nearest available ppem
    NSInteger requestedPPEM = (NSInteger)round(font.pointSize);
    NSInteger ppem = [self.bitmapRenderer nearestPPEM:requestedPPEM];
    if (ppem == 0) return nil;

    // Measure text to determine image size (in pixels, 1x)
    NSSize measuredSize = [self.bitmapRenderer measureString:self.displayText
                                                        ppem:ppem
                                                    maxWidth:contentWidth
                                                   kernExtra:self.kernValue];

    CGFloat textWidth = baseWidth;
    CGFloat textHeight = measuredSize.height + textInset * 2;
    if (textHeight < 40) textHeight = 40;

    *outTextWidth = textWidth;
    *outTextHeight = textHeight;

    // Create 1x bitmap context (bitmap strikes are inherently 1x)
    NSInteger pixelWidth = (NSInteger)textWidth;
    NSInteger pixelHeight = (NSInteger)textHeight;

    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    CGContextRef cgCtx = CGBitmapContextCreate(NULL, pixelWidth, pixelHeight, 8, 0,
        colorSpace, kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Host);
    CGColorSpaceRelease(colorSpace);

    if (!cgCtx) return nil;

    // Flip coordinate system so y=0 is at top (matching bitmap strike top-down rendering)
    CGContextTranslateCTM(cgCtx, 0, textHeight);
    CGContextScaleCTM(cgCtx, 1.0, -1.0);

    // Fill background
    NSColor *bgRGB = [self.textBackgroundColor colorUsingColorSpaceName:NSDeviceRGBColorSpace];
    CGContextSetRGBFillColor(cgCtx, bgRGB.redComponent, bgRGB.greenComponent,
                             bgRGB.blueComponent, bgRGB.alphaComponent);
    CGContextFillRect(cgCtx, CGRectMake(0, 0, textWidth, textHeight));

    // Create foreground CGColor
    NSColor *fgRGB = [self.textForegroundColor colorUsingColorSpaceName:NSDeviceRGBColorSpace];
    CGFloat fgComps[] = { fgRGB.redComponent, fgRGB.greenComponent,
                          fgRGB.blueComponent, fgRGB.alphaComponent };
    CGColorSpaceRef fgCS = CGColorSpaceCreateDeviceRGB();
    CGColorRef fgColor = CGColorCreate(fgCS, fgComps);
    CGColorSpaceRelease(fgCS);

    // Render glyphs using CGContextFillRect (goes through CTM for correct orientation)
    [self.bitmapRenderer renderString:self.displayText
                              atPoint:CGPointMake(textInset, textInset)
                                 ppem:ppem
                             maxWidth:contentWidth
                          intoContext:cgCtx
                           foreground:fgColor
                            kernExtra:self.kernValue];

    CGColorRelease(fgColor);

    // Create NSImage from bitmap
    CGImageRef cgImage = CGBitmapContextCreateImage(cgCtx);
    CGContextRelease(cgCtx);

    NSImage *image = [[NSImage alloc] initWithCGImage:cgImage size:NSMakeSize(textWidth, textHeight)];
    CGImageRelease(cgImage);

    return image;
}

- (NSImage *)renderCoreTextWithBaseWidth:(CGFloat)baseWidth
                               textInset:(CGFloat)textInset
                            contentWidth:(CGFloat)contentWidth
                               textWidth:(CGFloat *)outTextWidth
                              textHeight:(CGFloat *)outTextHeight {
    CTFontRef ctFont = CTFontCreateWithName((__bridge CFStringRef)self.currentFont.fontName,
                                            self.currentFont.pointSize, NULL);
    CTParagraphStyleSetting settings[] = {};
    CTParagraphStyleRef paragraphStyle = CTParagraphStyleCreate(settings, 0);

    // Create foreground CGColor manually (NSColor.CGColor requires 10.8+)
    NSColor *ctFgRGB = [self.textForegroundColor colorUsingColorSpaceName:NSDeviceRGBColorSpace];
    CGFloat ctFgComps[] = { ctFgRGB.redComponent, ctFgRGB.greenComponent,
                            ctFgRGB.blueComponent, ctFgRGB.alphaComponent };
    CGColorSpaceRef ctFgCS = CGColorSpaceCreateDeviceRGB();
    CGColorRef ctFgColor = CGColorCreate(ctFgCS, ctFgComps);
    CGColorSpaceRelease(ctFgCS);

    NSNumber *ligatureNumber = @(self.ligatureLevel);

    CFAttributedStringRef attrStr;

    if (self.useIntegerWidths) {
        // Use hdmx integer advances via per-character kern adjustments.
        // CoreText uses fractional hmtx advances; hdmx has hand-tuned integer pixel
        // widths that match the classic Mac OS rendering.
        // For each glyph: kern = hdmxAdvance - coreTextAdvance + userKern
        // This makes the effective advance = hdmxAdvance + userKern.

        // Ensure bitmap renderer is initialized for hdmx access
        if (!self.bitmapRenderer) {
            NSURL *fontURL = (__bridge_transfer NSURL *)CTFontCopyAttribute(ctFont, kCTFontURLAttribute);
            NSString *fontPath = fontURL.path;
            if (fontPath) {
                self.bitmapRenderer = [[BitmapFontRenderer alloc] initWithFontPath:fontPath];
            }
        }

        NSInteger ppem = (NSInteger)round(self.currentFont.pointSize);

        BOOL hasHdmx = self.bitmapRenderer && [self.bitmapRenderer hasHdmxForPPEM:ppem];

        // Base attributes without kern (kern will be per-character)
        NSDictionary *baseAttrs = @{
            (__bridge id)kCTFontAttributeName: (__bridge id)ctFont,
            (__bridge id)kCTForegroundColorAttributeName: (__bridge id)ctFgColor,
            (__bridge id)kCTParagraphStyleAttributeName: (__bridge id)paragraphStyle,
            (__bridge id)kCTLigatureAttributeName: ligatureNumber
        };

        NSMutableAttributedString *mutableStr = [[NSMutableAttributedString alloc]
            initWithString:self.displayText attributes:baseAttrs];

        NSUInteger len = self.displayText.length;
        for (NSUInteger i = 0; i < len; i++) {
            UniChar ch = [self.displayText characterAtIndex:i];
            CGGlyph glyph;
            CGFloat kernAdj = self.kernValue;

            if (hasHdmx && CTFontGetGlyphsForCharacters(ctFont, &ch, &glyph, 1)) {
                CGSize ctAdvance;
                CTFontGetAdvancesForGlyphs(ctFont, kCTFontDefaultOrientation,
                                           &glyph, &ctAdvance, 1);
                uint8_t hdmxAdv = [self.bitmapRenderer hdmxAdvanceForGlyphID:glyph ppem:ppem];
                if (hdmxAdv > 0) {
                    kernAdj = (CGFloat)hdmxAdv - ctAdvance.width + self.kernValue;
                }
            }

            [mutableStr addAttribute:(__bridge id)kCTKernAttributeName
                               value:@(kernAdj)
                               range:NSMakeRange(i, 1)];
        }

        attrStr = CFAttributedStringCreateCopy(NULL, (__bridge CFAttributedStringRef)mutableStr);
    } else {
        NSNumber *kernNumber = @(self.kernValue);
        NSDictionary *attrs = @{
            (__bridge id)kCTFontAttributeName: (__bridge id)ctFont,
            (__bridge id)kCTForegroundColorAttributeName: (__bridge id)ctFgColor,
            (__bridge id)kCTParagraphStyleAttributeName: (__bridge id)paragraphStyle,
            (__bridge id)kCTKernAttributeName: kernNumber,
            (__bridge id)kCTLigatureAttributeName: ligatureNumber
        };

        attrStr = CFAttributedStringCreate(NULL,
            (__bridge CFStringRef)self.displayText, (__bridge CFDictionaryRef)attrs);
    }

    CGColorRelease(ctFgColor);

    CTFramesetterRef framesetter = CTFramesetterCreateWithAttributedString(attrStr);

    CFRange fitRange;
    CGSize suggestedSize = CTFramesetterSuggestFrameSizeWithConstraints(framesetter,
        CFRangeMake(0, 0), NULL, CGSizeMake(contentWidth, CGFLOAT_MAX), &fitRange);

    CGFloat textWidth = baseWidth;
    CGFloat textHeight = ceil(suggestedSize.height) + textInset * 2;
    if (textHeight < 40) textHeight = 40;

    *outTextWidth = textWidth;
    *outTextHeight = textHeight;

    CGFloat backingScale = 1.0;
    if (self.retinaEnabled) {
        backingScale = self.view.window.backingScaleFactor;
        if (backingScale < 1.0) backingScale = 2.0;
    }

    NSInteger pixelWidth = (NSInteger)(textWidth * backingScale);
    NSInteger pixelHeight = (NSInteger)(textHeight * backingScale);

    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    CGContextRef cgCtx = CGBitmapContextCreate(NULL, pixelWidth, pixelHeight, 8, 0,
        colorSpace, kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Host);
    CGColorSpaceRelease(colorSpace);

    if (!cgCtx) {
        CFRelease(framesetter);
        CFRelease(attrStr);
        CFRelease(paragraphStyle);
        CFRelease(ctFont);
        return nil;
    }

    CGContextScaleCTM(cgCtx, backingScale, backingScale);
    CGContextTranslateCTM(cgCtx, 0, textHeight);
    CGContextScaleCTM(cgCtx, 1.0, -1.0);

    // Configure text rendering options
    CGContextSetShouldAntialias(cgCtx, self.antialiased);
    CGContextSetShouldSmoothFonts(cgCtx, self.fontSmoothing);
    CGContextSetAllowsFontSmoothing(cgCtx, self.fontSmoothing);
    if (_setAllowsFontHinting) _setAllowsFontHinting(cgCtx, self.hinting);
    CGContextSetShouldSubpixelPositionFonts(cgCtx, self.subpixelPositioning);
    CGContextSetAllowsFontSubpixelPositioning(cgCtx, self.subpixelPositioning);
    CGContextSetShouldSubpixelQuantizeFonts(cgCtx, self.subpixelQuantization);

    // Fill background
    NSColor *bgRGB = [self.textBackgroundColor colorUsingColorSpaceName:NSDeviceRGBColorSpace];
    CGContextSetRGBFillColor(cgCtx, bgRGB.redComponent, bgRGB.greenComponent,
                             bgRGB.blueComponent, bgRGB.alphaComponent);
    CGContextFillRect(cgCtx, CGRectMake(0, 0, textWidth, textHeight));

    // Draw text with CoreText
    CGContextSaveGState(cgCtx);
    CGContextTranslateCTM(cgCtx, 0, textHeight);
    CGContextScaleCTM(cgCtx, 1.0, -1.0);
    CGRect textRect = CGRectMake(textInset, textInset, contentWidth, textHeight - textInset * 2);
    CGMutablePathRef path = CGPathCreateMutable();
    CGPathAddRect(path, NULL, textRect);
    CTFrameRef frame = CTFramesetterCreateFrame(framesetter, CFRangeMake(0, 0), path, NULL);
    CTFrameDraw(frame, cgCtx);
    CFRelease(frame);
    CGPathRelease(path);
    CGContextRestoreGState(cgCtx);

    CGImageRef cgImage = CGBitmapContextCreateImage(cgCtx);
    CGContextRelease(cgCtx);

    NSImage *image = [[NSImage alloc] initWithCGImage:cgImage size:NSMakeSize(textWidth, textHeight)];
    CGImageRelease(cgImage);

    CFRelease(framesetter);
    CFRelease(attrStr);
    CFRelease(paragraphStyle);
    CFRelease(ctFont);

    return image;
}

#pragma mark - Actions

- (void)toggleEditing:(id)sender {
    self.isEditing = (self.editButton.state == NSOnState);

    if (self.isEditing) {
        // Switch to editable text view, preserving colors
        self.textView.string = self.displayText ?: @"";
        self.textView.font = self.currentFont;
        self.textView.backgroundColor = self.textBackgroundColor;
        self.textView.textColor = self.textForegroundColor;
        self.textView.insertionPointColor = self.textForegroundColor;
        self.textView.textContainerInset = NSMakeSize(8, 8);
        self.textView.textContainer.lineFragmentPadding = 0;
        self.textView.textContainer.containerSize = NSMakeSize(self.scrollView.contentSize.width, CGFLOAT_MAX);
        self.textView.textContainer.widthTracksTextView = YES;
        [self.textView setFrameSize:NSMakeSize(self.scrollView.contentSize.width, 0)];
        self.textView.minSize = NSMakeSize(0, self.scrollView.contentSize.height);
        self.textView.maxSize = NSMakeSize(CGFLOAT_MAX, CGFLOAT_MAX);
        self.scrollView.documentView = self.textView;
        [self.textView.window makeFirstResponder:self.textView];
    } else {
        // Copy text back and switch to render view
        self.displayText = [self.textView.string copy];
        self.scrollView.documentView = self.renderView;
        [self renderText];
        [self saveSettings];
    }
}

- (void)fontSettingChanged:(id)sender {
    [self updateFont];
    if (self.isEditing) {
        self.textView.font = self.currentFont;
    } else {
        [self renderText];
    }
    [self saveSettings];
}

- (void)stepperChanged:(id)sender {
    self.fontSizeField.integerValue = self.fontSizeStepper.integerValue;
    [self fontSettingChanged:sender];
}

- (void)renderOptionChanged:(id)sender {
    self.antialiased = (self.antialiasCheckbox.state == NSOnState);
    self.fontSmoothing = (self.smoothingCheckbox.state == NSOnState);
    self.hinting = (self.hintingCheckbox.state == NSOnState);
    self.subpixelPositioning = (self.subpixelPosCheckbox.state == NSOnState);
    self.subpixelQuantization = (self.subpixelQuantCheckbox.state == NSOnState);
    self.retinaEnabled = (self.retinaCheckbox.state == NSOnState);
    self.useBitmapStrikes = (self.bitmapStrikesCheckbox.state == NSOnState);
    self.useIntegerWidths = (self.integerWidthsCheckbox.state == NSOnState);
    [self renderText];
    [self saveSettings];
}

- (void)scaleChanged:(id)sender {
    NSString *title = self.scalePopup.titleOfSelectedItem;
    NSInteger percent = [[title stringByReplacingOccurrencesOfString:@"%" withString:@""] integerValue];
    self.inspectorScale = percent / 100.0;
    [self renderText];
    [self saveSettings];
}

- (void)ligaturesChanged:(id)sender {
    self.ligatureLevel = self.ligaturesPopup.indexOfSelectedItem;
    [self renderText];
    [self saveSettings];
}

- (void)kernChanged:(id)sender {
    self.kernValue = self.kernField.doubleValue;
    self.kernStepper.doubleValue = self.kernValue;
    [self renderText];
    [self saveSettings];
}

- (void)kernStepperChanged:(id)sender {
    self.kernValue = self.kernStepper.doubleValue;
    self.kernField.stringValue = [NSString stringWithFormat:@"%.1f", self.kernValue];
    [self renderText];
    [self saveSettings];
}

- (void)backgroundColorChanged:(id)sender {
    self.textBackgroundColor = self.backgroundColorWell.color;
    if (self.isEditing) {
        self.textView.backgroundColor = self.textBackgroundColor;
    } else {
        [self renderText];
    }
    [self saveSettings];
}

- (void)foregroundColorChanged:(id)sender {
    self.textForegroundColor = self.foregroundColorWell.color;
    if (self.isEditing) {
        self.textView.textColor = self.textForegroundColor;
        self.textView.insertionPointColor = self.textForegroundColor;
    } else {
        [self renderText];
    }
    [self saveSettings];
}

#pragma mark - Resize

- (void)scrollViewResized:(NSNotification *)notification {
    if (!self.isEditing) {
        [self renderText];
    }
}

#pragma mark - Persistence

- (void)saveSettings {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];

    [defaults setObject:self.displayText forKey:@"displayText"];
    [defaults setObject:self.fontFamilyPopup.titleOfSelectedItem forKey:@"fontFamily"];
    [defaults setInteger:self.fontSizeStepper.integerValue forKey:@"fontSize"];
    [defaults setObject:self.variantPopup.titleOfSelectedItem forKey:@"fontVariant"];
    [defaults setBool:self.antialiased forKey:@"antialiased"];
    [defaults setBool:self.fontSmoothing forKey:@"fontSmoothing"];
    [defaults setBool:self.hinting forKey:@"hinting"];
    [defaults setBool:self.subpixelPositioning forKey:@"subpixelPositioning"];
    [defaults setBool:self.subpixelQuantization forKey:@"subpixelQuantization"];
    [defaults setBool:self.retinaEnabled forKey:@"retinaEnabled"];
    [defaults setInteger:self.ligatureLevel forKey:@"ligatureLevel"];
    [defaults setDouble:self.inspectorScale forKey:@"inspectorScale"];
    [defaults setDouble:self.kernValue forKey:@"kernValue"];
    [defaults setBool:self.useBitmapStrikes forKey:@"useBitmapStrikes"];
    [defaults setBool:self.useIntegerWidths forKey:@"useIntegerWidths"];

    NSData *bgData = [NSArchiver archivedDataWithRootObject:self.textBackgroundColor];
    [defaults setObject:bgData forKey:@"backgroundColor"];
    NSData *fgData = [NSArchiver archivedDataWithRootObject:self.textForegroundColor];
    [defaults setObject:fgData forKey:@"foregroundColor"];
}

- (void)loadSettings {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];

    if ([defaults objectForKey:@"displayText"]) {
        self.displayText = [defaults stringForKey:@"displayText"];
    }

    NSString *family = [defaults stringForKey:@"fontFamily"];
    if (family) {
        [self.fontFamilyPopup selectItemWithTitle:family];
    }

    NSInteger fontSize = [defaults integerForKey:@"fontSize"];
    if (fontSize >= 4) {
        self.fontSizeField.integerValue = fontSize;
        self.fontSizeStepper.integerValue = fontSize;
    }

    NSString *variant = [defaults stringForKey:@"fontVariant"];
    if (variant) {
        [self.variantPopup selectItemWithTitle:variant];
    }

    if ([defaults objectForKey:@"antialiased"]) {
        self.antialiased = [defaults boolForKey:@"antialiased"];
        self.antialiasCheckbox.state = self.antialiased ? NSOnState : NSOffState;
    }

    if ([defaults objectForKey:@"fontSmoothing"]) {
        self.fontSmoothing = [defaults boolForKey:@"fontSmoothing"];
        self.smoothingCheckbox.state = self.fontSmoothing ? NSOnState : NSOffState;
    }

    if ([defaults objectForKey:@"hinting"]) {
        self.hinting = [defaults boolForKey:@"hinting"];
        self.hintingCheckbox.state = self.hinting ? NSOnState : NSOffState;
    }

    if ([defaults objectForKey:@"subpixelPositioning"]) {
        self.subpixelPositioning = [defaults boolForKey:@"subpixelPositioning"];
        self.subpixelPosCheckbox.state = self.subpixelPositioning ? NSOnState : NSOffState;
    }

    if ([defaults objectForKey:@"subpixelQuantization"]) {
        self.subpixelQuantization = [defaults boolForKey:@"subpixelQuantization"];
        self.subpixelQuantCheckbox.state = self.subpixelQuantization ? NSOnState : NSOffState;
    }

    if ([defaults objectForKey:@"retinaEnabled"]) {
        self.retinaEnabled = [defaults boolForKey:@"retinaEnabled"];
        self.retinaCheckbox.state = self.retinaEnabled ? NSOnState : NSOffState;
    }

    if ([defaults objectForKey:@"ligatureLevel"]) {
        self.ligatureLevel = [defaults integerForKey:@"ligatureLevel"];
        [self.ligaturesPopup selectItemAtIndex:self.ligatureLevel];
    }

    if ([defaults objectForKey:@"inspectorScale"]) {
        self.inspectorScale = [defaults doubleForKey:@"inspectorScale"];
        NSString *scaleTitle = [NSString stringWithFormat:@"%d%%", (int)(self.inspectorScale * 100)];
        [self.scalePopup selectItemWithTitle:scaleTitle];
    }

    if ([defaults objectForKey:@"kernValue"]) {
        self.kernValue = [defaults doubleForKey:@"kernValue"];
        self.kernField.stringValue = [NSString stringWithFormat:@"%.1f", self.kernValue];
        self.kernStepper.doubleValue = self.kernValue;
    }

    if ([defaults objectForKey:@"useBitmapStrikes"]) {
        self.useBitmapStrikes = [defaults boolForKey:@"useBitmapStrikes"];
        self.bitmapStrikesCheckbox.state = self.useBitmapStrikes ? NSOnState : NSOffState;
    }

    if ([defaults objectForKey:@"useIntegerWidths"]) {
        self.useIntegerWidths = [defaults boolForKey:@"useIntegerWidths"];
        self.integerWidthsCheckbox.state = self.useIntegerWidths ? NSOnState : NSOffState;
    }

    NSData *bgData = [defaults objectForKey:@"backgroundColor"];
    if (bgData) {
        self.textBackgroundColor = [NSUnarchiver unarchiveObjectWithData:bgData];
        self.backgroundColorWell.color = self.textBackgroundColor;
    }

    NSData *fgData = [defaults objectForKey:@"foregroundColor"];
    if (fgData) {
        self.textForegroundColor = [NSUnarchiver unarchiveObjectWithData:fgData];
        self.foregroundColorWell.color = self.textForegroundColor;
    }
}

@end
