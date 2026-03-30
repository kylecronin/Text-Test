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
    self.view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 350, 550)];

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

    // --- Diagnostic label (between controls and scroll view) ---
    CGFloat diagHeight = 100;
    CGFloat diagY = margin + controlsHeight + controlsSpacing;
    self.diagnosticLabel = [[NSTextField alloc] initWithFrame:NSMakeRect(
        margin, diagY, viewWidth - margin * 2, diagHeight)];
    self.diagnosticLabel.editable = NO;
    self.diagnosticLabel.selectable = YES;
    self.diagnosticLabel.bezeled = YES;
    self.diagnosticLabel.bezelStyle = NSTextFieldSquareBezel;
    self.diagnosticLabel.drawsBackground = YES;
    self.diagnosticLabel.backgroundColor = [NSColor colorWithCalibratedWhite:0.95 alpha:1.0];
    self.diagnosticLabel.font = [NSFont fontWithName:@"Monaco" size:9];
    self.diagnosticLabel.stringValue = @"";
    self.diagnosticLabel.autoresizingMask = NSViewWidthSizable | NSViewMaxYMargin;
    [self.view addSubview:self.diagnosticLabel];

    // --- Scroll view (top, fills remaining space) ---
    CGFloat scrollY = diagY + diagHeight + controlsSpacing;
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

    // --- Render Mode ---
    y -= (rowHeight + spacing);
    NSTextField *modeLabel = [self makeLabelWithString:@"Mode:"];
    modeLabel.frame = NSMakeRect(0, y, labelWidth, rowHeight);
    [container addSubview:modeLabel];

    self.renderModePopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(labelWidth, y, 225, rowHeight) pullsDown:NO];
    [self.renderModePopup addItemWithTitle:@"CoreText"];
    [self.renderModePopup addItemWithTitle:@"CT (auto kern)"];
    [self.renderModePopup addItemWithTitle:@"AppKit Layout"];
    [self.renderModePopup addItemWithTitle:@"Bitmap Strikes"];
    [self.renderModePopup addItemWithTitle:@"CT (screen adv)"];
    [self.renderModePopup addItemWithTitle:@"CT (bdat adv)"];
    [self.renderModePopup selectItemAtIndex:0];
    self.renderModePopup.target = self;
    self.renderModePopup.action = @selector(renderModeChanged:);
    [container addSubview:self.renderModePopup];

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

    switch (self.renderMode) {
        case 0: // CoreText
        case 1: // CT (auto kern)
            image = [self renderCoreTextWithBaseWidth:baseWidth
                                            textInset:textInset
                                         contentWidth:contentWidth
                                            textWidth:&textWidth
                                           textHeight:&textHeight];
            break;
        case 2: // AppKit Layout
            image = [self renderAppKitLayoutWithBaseWidth:baseWidth
                                               textInset:textInset
                                            contentWidth:contentWidth
                                               textWidth:&textWidth
                                              textHeight:&textHeight];
            break;
        case 3: // Bitmap Strikes
            image = [self renderBitmapStrikesWithBaseWidth:baseWidth
                                                textInset:textInset
                                             contentWidth:contentWidth
                                                textWidth:&textWidth
                                               textHeight:&textHeight];
            break;
        case 4: // CT (screen adv)
            image = [self renderScreenAdvancesWithBaseWidth:baseWidth
                                                  textInset:textInset
                                               contentWidth:contentWidth
                                                  textWidth:&textWidth
                                                 textHeight:&textHeight];
            break;
        case 5: // CT (bdat adv)
            image = [self renderBdatAdvancesWithBaseWidth:baseWidth
                                                textInset:textInset
                                             contentWidth:contentWidth
                                                textWidth:&textWidth
                                               textHeight:&textHeight];
            break;
        default:
            image = [self renderCoreTextWithBaseWidth:baseWidth
                                            textInset:textInset
                                         contentWidth:contentWidth
                                            textWidth:&textWidth
                                           textHeight:&textHeight];
            break;
    }

    if (!image) return;

    // Update diagnostics
    [self updateDiagnostics];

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

- (NSImage *)renderAppKitLayoutWithBaseWidth:(CGFloat)baseWidth
                                    textInset:(CGFloat)textInset
                                 contentWidth:(CGFloat)contentWidth
                                    textWidth:(CGFloat *)outTextWidth
                                   textHeight:(CGFloat *)outTextHeight {
    // Use NSLayoutManager for glyph layout (same engine as NSTextView),
    // rendered into our custom bitmap context for full control over rendering settings.

    NSMutableDictionary *attrs = [NSMutableDictionary dictionary];
    [attrs setObject:self.currentFont forKey:NSFontAttributeName];
    [attrs setObject:self.textForegroundColor forKey:NSForegroundColorAttributeName];
    // Only set kern attribute when non-zero; leaving it unset preserves the font's
    // built-in kerning pairs (setting 0.0 disables them).
    if (self.kernValue != 0.0) {
        [attrs setObject:@(self.kernValue) forKey:NSKernAttributeName];
    }
    [attrs setObject:@(self.ligatureLevel) forKey:NSLigatureAttributeName];

    NSTextStorage *textStorage = [[NSTextStorage alloc] initWithString:self.displayText
                                                           attributes:attrs];
    NSLayoutManager *layoutManager = [[NSLayoutManager alloc] init];
    [layoutManager setUsesScreenFonts:YES]; // Match NSTextView behavior
    NSTextContainer *textContainer = [[NSTextContainer alloc]
        initWithContainerSize:NSMakeSize(contentWidth, CGFLOAT_MAX)];
    textContainer.lineFragmentPadding = 0;
    [layoutManager addTextContainer:textContainer];
    [textStorage addLayoutManager:layoutManager];

    [layoutManager ensureLayoutForTextContainer:textContainer];
    NSRect usedRect = [layoutManager usedRectForTextContainer:textContainer];

    CGFloat textWidth = baseWidth;
    CGFloat textHeight = ceil(usedRect.size.height) + textInset * 2;
    if (textHeight < 40) textHeight = 40;

    *outTextWidth = textWidth;
    *outTextHeight = textHeight;

    // Create bitmap context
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
    if (!cgCtx) return nil;

    // Scale for retina, then flip for NSLayoutManager (expects y=0 at top)
    CGContextScaleCTM(cgCtx, backingScale, backingScale);
    CGContextTranslateCTM(cgCtx, 0, textHeight);
    CGContextScaleCTM(cgCtx, 1.0, -1.0);

    // Configure rendering options on the CG context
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

    // Draw glyphs via NSLayoutManager into our custom bitmap context.
    // graphicsContextWithGraphicsPort: is the 10.4+ API (deprecated in 10.14).
    NSGraphicsContext *gctx = [NSGraphicsContext graphicsContextWithGraphicsPort:cgCtx flipped:YES];
    [NSGraphicsContext saveGraphicsState];
    [NSGraphicsContext setCurrentContext:gctx];

    NSRange glyphRange = [layoutManager glyphRangeForTextContainer:textContainer];
    [layoutManager drawGlyphsForGlyphRange:glyphRange atPoint:NSMakePoint(textInset, textInset)];

    [NSGraphicsContext restoreGraphicsState];

    // Create image
    CGImageRef cgImage = CGBitmapContextCreateImage(cgCtx);
    CGContextRelease(cgCtx);

    NSImage *image = [[NSImage alloc] initWithCGImage:cgImage size:NSMakeSize(textWidth, textHeight)];
    CGImageRelease(cgImage);

    return image;
}

- (NSImage *)renderBdatAdvancesWithBaseWidth:(CGFloat)baseWidth
                                     textInset:(CGFloat)textInset
                                  contentWidth:(CGFloat)contentWidth
                                     textWidth:(CGFloat *)outTextWidth
                                    textHeight:(CGFloat *)outTextHeight {
    // Render glyphs using CTFontDrawGlyphs but positioned at bdat bitmap strike advances.
    // These advances are baked into the font file and identical on every macOS version.

    NSFont *font = self.currentFont;
    CTFontRef ctFont = CTFontCreateWithName((__bridge CFStringRef)font.fontName,
                                            font.pointSize, NULL);

    // Ensure bitmap renderer is initialized
    NSURL *fontURL = (__bridge_transfer NSURL *)CTFontCopyAttribute(ctFont, kCTFontURLAttribute);
    NSString *fontPath = fontURL.path;
    if (fontPath && (!self.bitmapRenderer || ![fontPath isEqualToString:self.bitmapRenderer.fontPath])) {
        self.bitmapRenderer = [[BitmapFontRenderer alloc] initWithFontPath:fontPath];
    }

    NSInteger ppem = (NSInteger)round(font.pointSize);

    // Get glyphs for CTFontDrawGlyphs
    NSInteger charCount = (NSInteger)self.displayText.length;
    UniChar *characters = malloc(sizeof(UniChar) * charCount);
    CGGlyph *glyphs = malloc(sizeof(CGGlyph) * charCount);
    [self.displayText getCharacters:characters range:NSMakeRange(0, charCount)];
    CTFontGetGlyphsForCharacters(ctFont, characters, glyphs, charCount);

    // Get bdat advances and compute positions
    CGFloat *xPositions = malloc(sizeof(CGFloat) * charCount);
    CGFloat curX = 0;

    // Get line metrics from bitmap renderer
    CGFloat ascender = 0, descender = 0;
    if (self.bitmapRenderer) {
        [self.bitmapRenderer getMetricsForPPEM:ppem ascender:&ascender descender:&descender];
    }
    CGFloat lineHeight = ascender - descender;
    if (lineHeight < 1) lineHeight = ceil(font.pointSize * 1.2);

    NSInteger lineCount = 1;
    for (NSInteger i = 0; i < charCount; i++) {
        if (curX > 0 && curX >= contentWidth) {
            lineCount++;
            curX = 0;
        }
        xPositions[i] = curX;
        CGFloat advance;
        if (self.bitmapRenderer) {
            uint8_t bdatAdv = [self.bitmapRenderer bdatAdvanceForCharacter:characters[i] ppem:ppem];
            advance = (bdatAdv > 0) ? (CGFloat)bdatAdv : 6.0; // fallback
        } else {
            advance = 6.0;
        }
        if (self.kernValue != 0.0) advance += self.kernValue;
        curX += advance;
    }

    CGFloat textWidth = baseWidth;
    CGFloat textHeight = lineCount * lineHeight + textInset * 2;
    if (textHeight < 40) textHeight = 40;

    *outTextWidth = textWidth;
    *outTextHeight = textHeight;

    // Create bitmap context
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
        free(characters); free(glyphs); free(xPositions);
        CFRelease(ctFont);
        return nil;
    }

    CGContextScaleCTM(cgCtx, backingScale, backingScale);
    CGContextTranslateCTM(cgCtx, 0, textHeight);
    CGContextScaleCTM(cgCtx, 1.0, -1.0);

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

    // Set foreground color
    NSColor *fgRGB = [self.textForegroundColor colorUsingColorSpaceName:NSDeviceRGBColorSpace];
    CGContextSetRGBFillColor(cgCtx, fgRGB.redComponent, fgRGB.greenComponent,
                             fgRGB.blueComponent, fgRGB.alphaComponent);

    // Draw glyphs at bdat-computed positions
    CGContextSaveGState(cgCtx);
    CGContextTranslateCTM(cgCtx, 0, textHeight);
    CGContextScaleCTM(cgCtx, 1.0, -1.0);

    CGFloat baseline = textInset + ascender;
    CGFloat lineStartY = 0;
    CGFloat prevX = -1;
    for (NSInteger i = 0; i < charCount; i++) {
        CGFloat drawX = textInset + xPositions[i];
        if (i > 0 && xPositions[i] < prevX) {
            lineStartY += lineHeight;
        }
        prevX = xPositions[i];
        CGFloat drawY = textHeight - (baseline + lineStartY);
        CGPoint pos = CGPointMake(drawX, drawY);
        CTFontDrawGlyphs(ctFont, &glyphs[i], &pos, 1, cgCtx);
    }
    CGContextRestoreGState(cgCtx);

    free(characters);
    free(glyphs);
    free(xPositions);

    CGImageRef cgImage = CGBitmapContextCreateImage(cgCtx);
    CGContextRelease(cgCtx);

    NSImage *image = [[NSImage alloc] initWithCGImage:cgImage size:NSMakeSize(textWidth, textHeight)];
    CGImageRelease(cgImage);
    CFRelease(ctFont);

    return image;
}

- (NSImage *)renderScreenAdvancesWithBaseWidth:(CGFloat)baseWidth
                                      textInset:(CGFloat)textInset
                                   contentWidth:(CGFloat)contentWidth
                                      textWidth:(CGFloat *)outTextWidth
                                     textHeight:(CGFloat *)outTextHeight {
    // Render glyphs using CTFontDrawGlyphs but positioned at screen font integer advances.
    // The screen font provides the same integer advance widths that NSTextView uses.

    NSFont *screenFont = [self.currentFont screenFont];
    if (!screenFont) screenFont = self.currentFont;

    CTFontRef ctFont = CTFontCreateWithName((__bridge CFStringRef)self.currentFont.fontName,
                                            self.currentFont.pointSize, NULL);

    // Get glyphs
    NSInteger charCount = (NSInteger)self.displayText.length;
    UniChar *characters = malloc(sizeof(UniChar) * charCount);
    CGGlyph *glyphs = malloc(sizeof(CGGlyph) * charCount);
    [self.displayText getCharacters:characters range:NSMakeRange(0, charCount)];
    CTFontGetGlyphsForCharacters(ctFont, characters, glyphs, charCount);

    // Get screen font advances and compute line breaks
    CGFloat *xPositions = malloc(sizeof(CGFloat) * charCount);
    CGFloat curX = 0;
    CGFloat lineHeight = ceil([screenFont ascender] - [screenFont descender] + [screenFont leading]);
    if (lineHeight < 1) lineHeight = ceil(self.currentFont.pointSize * 1.2);
    NSInteger lineCount = 1;

    for (NSInteger i = 0; i < charCount; i++) {
        if (curX > 0 && curX >= contentWidth) {
            lineCount++;
            curX = 0;
        }
        xPositions[i] = curX;
        CGFloat advance = [screenFont advancementForGlyph:(NSGlyph)glyphs[i]].width;
        if (self.kernValue != 0.0) advance += self.kernValue;
        curX += advance;
    }

    CGFloat textWidth = baseWidth;
    CGFloat textHeight = lineCount * lineHeight + textInset * 2;
    if (textHeight < 40) textHeight = 40;

    *outTextWidth = textWidth;
    *outTextHeight = textHeight;

    // Create bitmap context (1x, no retina — matching bitmap font rendering)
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
        free(characters); free(glyphs); free(xPositions);
        CFRelease(ctFont);
        return nil;
    }

    CGContextScaleCTM(cgCtx, backingScale, backingScale);
    CGContextTranslateCTM(cgCtx, 0, textHeight);
    CGContextScaleCTM(cgCtx, 1.0, -1.0);

    // Configure rendering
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

    // Set foreground color
    NSColor *fgRGB = [self.textForegroundColor colorUsingColorSpaceName:NSDeviceRGBColorSpace];
    CGContextSetRGBFillColor(cgCtx, fgRGB.redComponent, fgRGB.greenComponent,
                             fgRGB.blueComponent, fgRGB.alphaComponent);

    // Draw glyphs one by one at screen font positions
    // CTFontDrawGlyphs uses the flipped CG context, so we need to un-flip for text
    CGContextSaveGState(cgCtx);
    CGContextTranslateCTM(cgCtx, 0, textHeight);
    CGContextScaleCTM(cgCtx, 1.0, -1.0);

    CGFloat baseline = textInset + [screenFont ascender];
    CGFloat lineStartY = 0;
    CGFloat prevX = -1;
    for (NSInteger i = 0; i < charCount; i++) {
        CGFloat drawX = textInset + xPositions[i];
        // Detect line wrap (xPositions resets to 0)
        if (i > 0 && xPositions[i] < prevX) {
            lineStartY += lineHeight;
        }
        prevX = xPositions[i];
        CGFloat drawY = textHeight - (baseline + lineStartY);
        CGPoint pos = CGPointMake(drawX, drawY);
        CTFontDrawGlyphs(ctFont, &glyphs[i], &pos, 1, cgCtx);
    }
    CGContextRestoreGState(cgCtx);

    free(characters);
    free(glyphs);
    free(xPositions);

    CGImageRef cgImage = CGBitmapContextCreateImage(cgCtx);
    CGContextRelease(cgCtx);

    NSImage *image = [[NSImage alloc] initWithCGImage:cgImage size:NSMakeSize(textWidth, textHeight)];
    CGImageRelease(cgImage);
    CFRelease(ctFont);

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

    // Mode 0 (CoreText): always set kern attr (disables font auto-kerning when 0)
    // Mode 1 (CT auto kern): only set kern attr when non-zero, preserving built-in kerning
    NSMutableDictionary *attrs = [NSMutableDictionary dictionaryWithDictionary:@{
        (__bridge id)kCTFontAttributeName: (__bridge id)ctFont,
        (__bridge id)kCTForegroundColorAttributeName: (__bridge id)ctFgColor,
        (__bridge id)kCTParagraphStyleAttributeName: (__bridge id)paragraphStyle,
        (__bridge id)kCTLigatureAttributeName: ligatureNumber
    }];
    if (self.renderMode == 0 || self.kernValue != 0.0) {
        [attrs setObject:@(self.kernValue) forKey:(__bridge id)kCTKernAttributeName];
    }

    CFAttributedStringRef attrStr = CFAttributedStringCreate(NULL,
        (__bridge CFStringRef)self.displayText, (__bridge CFDictionaryRef)attrs);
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

#pragma mark - Diagnostics

- (void)updateDiagnostics {
    if (!self.currentFont || !self.displayText || self.displayText.length == 0) {
        self.diagnosticLabel.stringValue = @"";
        return;
    }

    NSMutableString *diag = [NSMutableString string];

    // Mode name
    NSString *modeName = @"CoreText";
    switch (self.renderMode) {
        case 0: modeName = @"CoreText"; break;
        case 1: modeName = @"CT (auto kern)"; break;
        case 2: modeName = @"AppKit Layout"; break;
        case 3: modeName = @"Bitmap Strikes"; break;
        case 4: modeName = @"CT (screen adv)"; break;
        case 5: modeName = @"CT (bdat adv)"; break;
    }

    // Font file path
    CTFontRef ctFont = CTFontCreateWithName((__bridge CFStringRef)self.currentFont.fontName,
                                            self.currentFont.pointSize, NULL);
    NSURL *fontURL = (__bridge_transfer NSURL *)CTFontCopyAttribute(ctFont, kCTFontURLAttribute);
    NSString *fontPath = fontURL.path ?: @"(unknown)";
    [diag appendFormat:@"Mode: %@ | %@\n", modeName, fontPath];

    // Get glyphs for the display text (up to first 15 characters)
    NSInteger maxChars = MIN((NSInteger)self.displayText.length, 15);
    UniChar *characters = malloc(sizeof(UniChar) * maxChars);
    CGGlyph *glyphs = malloc(sizeof(CGGlyph) * maxChars);
    [self.displayText getCharacters:characters range:NSMakeRange(0, maxChars)];
    CTFontGetGlyphsForCharacters(ctFont, characters, glyphs, maxChars);

    // CT advances (fractional, from outline metrics)
    CGSize *advances = malloc(sizeof(CGSize) * maxChars);
    CTFontGetAdvancesForGlyphs(ctFont, kCTFontOrientationHorizontal, glyphs, advances, maxChars);
    [diag appendString:@"CT adv: "];
    for (NSInteger i = 0; i < maxChars; i++) {
        [diag appendFormat:@"%.1f ", advances[i].width];
    }
    [diag appendString:@"\n"];

    // Screen font advances (integer, what NSTextView uses)
    NSFont *screenFont = [self.currentFont screenFont];
    [diag appendString:@"Scrn:   "];
    if (screenFont) {
        for (NSInteger i = 0; i < maxChars; i++) {
            NSSize adv = [screenFont advancementForGlyph:(NSGlyph)glyphs[i]];
            [diag appendFormat:@"%.0f ", adv.width];
        }
    } else {
        [diag appendString:@"(no screen font)"];
    }
    [diag appendString:@"\n"];

    // hdmx advances
    NSInteger ppem = (NSInteger)round(self.currentFont.pointSize);
    CFDataRef hdmxData = CTFontCopyTable(ctFont, 'hdmx', 0);
    [diag appendString:@"hdmx:   "];
    if (hdmxData) {
        const uint8_t *bytes = CFDataGetBytePtr(hdmxData);
        CFIndex length = CFDataGetLength(hdmxData);
        if (length >= 8) {
            int16_t numRecords = (int16_t)((bytes[2] << 8) | bytes[3]);
            int32_t recordSize = (int32_t)((bytes[4] << 24) | (bytes[5] << 16) | (bytes[6] << 8) | bytes[7]);
            BOOL found = NO;
            for (int16_t r = 0; r < numRecords; r++) {
                CFIndex offset = 8 + r * recordSize;
                if (offset + 2 > length) break;
                uint8_t recPPEM = bytes[offset];
                if (recPPEM == ppem) {
                    found = YES;
                    for (NSInteger i = 0; i < maxChars; i++) {
                        CFIndex glyphOffset = offset + 2 + glyphs[i];
                        if (glyphOffset < length) {
                            [diag appendFormat:@"%d ", bytes[glyphOffset]];
                        } else {
                            [diag appendString:@"? "];
                        }
                    }
                    break;
                }
            }
            if (!found) [diag appendFormat:@"(no record for ppem %ld)", (long)ppem];
        }
        CFRelease(hdmxData);
    } else {
        [diag appendString:@"(no hdmx table)"];
    }
    [diag appendString:@"\n"];

    // bdat advances (bitmap strike metrics — same on all OS versions)
    // Lazy-init bitmap renderer from font URL
    if (fontURL.path && (!self.bitmapRenderer || ![fontURL.path isEqualToString:self.bitmapRenderer.fontPath])) {
        self.bitmapRenderer = [[BitmapFontRenderer alloc] initWithFontPath:fontURL.path];
    }
    [diag appendString:@"bdat:   "];
    if (self.bitmapRenderer) {
        for (NSInteger i = 0; i < maxChars; i++) {
            uint8_t adv = [self.bitmapRenderer bdatAdvanceForCharacter:characters[i] ppem:ppem];
            if (adv > 0) {
                [diag appendFormat:@"%d ", adv];
            } else {
                [diag appendString:@"? "];
            }
        }
    } else {
        [diag appendString:@"(no bitmap data)"];
    }
    [diag appendString:@"\n"];

    // NSLayoutManager glyph X positions (with usesScreenFonts)
    NSMutableDictionary *lmAttrs = [NSMutableDictionary dictionary];
    [lmAttrs setObject:self.currentFont forKey:NSFontAttributeName];
    if (self.kernValue != 0.0) {
        [lmAttrs setObject:@(self.kernValue) forKey:NSKernAttributeName];
    }
    NSTextStorage *ts = [[NSTextStorage alloc] initWithString:self.displayText attributes:lmAttrs];
    NSLayoutManager *lm = [[NSLayoutManager alloc] init];
    [lm setUsesScreenFonts:YES];
    NSTextContainer *tc = [[NSTextContainer alloc] initWithContainerSize:NSMakeSize(10000, CGFLOAT_MAX)];
    tc.lineFragmentPadding = 0;
    [lm addTextContainer:tc];
    [ts addLayoutManager:lm];
    [lm ensureLayoutForTextContainer:tc];

    NSRange glyphRange = [lm glyphRangeForTextContainer:tc];
    NSInteger maxGlyphs = MIN((NSInteger)glyphRange.length, maxChars);
    [diag appendString:@"LM X:   "];
    for (NSInteger i = 0; i < maxGlyphs; i++) {
        NSPoint loc = [lm locationForGlyphAtIndex:i];
        NSRect lineRect = [lm lineFragmentRectForGlyphAtIndex:i effectiveRange:NULL];
        CGFloat absX = lineRect.origin.x + loc.x;
        [diag appendFormat:@"%.0f ", absX];
    }

    free(characters);
    free(glyphs);
    free(advances);
    CFRelease(ctFont);

    self.diagnosticLabel.stringValue = diag;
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

- (void)renderModeChanged:(id)sender {
    self.renderMode = self.renderModePopup.indexOfSelectedItem;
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
    [defaults setInteger:self.renderMode forKey:@"renderMode"];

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

    if ([defaults objectForKey:@"renderMode"]) {
        self.renderMode = [defaults integerForKey:@"renderMode"];
        if (self.renderMode < 0 || self.renderMode > 5) self.renderMode = 0;
        [self.renderModePopup selectItemAtIndex:self.renderMode];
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
