#import "ViewController.h"
#import "TextRenderView.h"

@implementation ViewController

#pragma mark - View Lifecycle

- (void)loadView {
    self.view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 350, 700)];
}

- (void)viewDidLoad {
    [super viewDidLoad];

    // Default state
    self.displayText = @"The quick brown fox jumps over the lazy dog.";
    self.textBackgroundColor = [NSColor whiteColor];
    self.textForegroundColor = [NSColor blackColor];
    self.antialiased = YES;
    self.retinaEnabled = YES;
    self.inspectorScale = 1.0;
    self.isEditing = NO;

    [self updateFont];
    [self buildUI];
    [self renderText];
}

#pragma mark - UI Construction

- (void)buildUI {
    // --- Controls container (bottom, fixed height) ---
    NSView *controlsContainer = [[NSView alloc] init];
    controlsContainer.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:controlsContainer];

    // --- Scroll view (top, fills remaining space) ---
    self.scrollView = [[NSScrollView alloc] init];
    self.scrollView.translatesAutoresizingMaskIntoConstraints = NO;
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

    // Layout: scroll view on top, controls on bottom
    [NSLayoutConstraint activateConstraints:@[
        [self.scrollView.topAnchor constraintEqualToAnchor:self.view.topAnchor constant:8],
        [self.scrollView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:8],
        [self.scrollView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-8],

        [controlsContainer.topAnchor constraintEqualToAnchor:self.scrollView.bottomAnchor constant:8],
        [controlsContainer.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:8],
        [controlsContainer.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-8],
        [controlsContainer.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor constant:-8],
    ]];

    [self buildControlsInContainer:controlsContainer];
}

- (void)buildControlsInContainer:(NSView *)container {
    CGFloat y = 0;
    CGFloat rowHeight = 26;
    CGFloat spacing = 8;
    CGFloat labelWidth = 80;

    // --- Edit Button ---
    self.editButton = [NSButton buttonWithTitle:@"Edit Text" target:self action:@selector(toggleEditing:)];
    [self.editButton setButtonType:NSButtonTypeToggle];
    self.editButton.alternateTitle = @"Done Editing";
    self.editButton.frame = NSMakeRect(0, y, 200, rowHeight);
    [container addSubview:self.editButton];
    y += rowHeight + spacing;

    // --- Font Family ---
    NSTextField *fontLabel = [NSTextField labelWithString:@"Font:"];
    fontLabel.frame = NSMakeRect(0, y, labelWidth, rowHeight);
    [container addSubview:fontLabel];

    self.fontFamilyPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(labelWidth, y, 200, rowHeight) pullsDown:NO];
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
    y += rowHeight + spacing;

    // --- Font Size ---
    NSTextField *sizeLabel = [NSTextField labelWithString:@"Size:"];
    sizeLabel.frame = NSMakeRect(0, y, labelWidth, rowHeight);
    [container addSubview:sizeLabel];

    self.fontSizeField = [[NSTextField alloc] initWithFrame:NSMakeRect(labelWidth, y, 60, rowHeight)];
    self.fontSizeField.stringValue = @"14";
    self.fontSizeField.target = self;
    self.fontSizeField.action = @selector(fontSettingChanged:);
    [container addSubview:self.fontSizeField];

    self.fontSizeStepper = [[NSStepper alloc] initWithFrame:NSMakeRect(labelWidth + 64, y, 19, rowHeight)];
    self.fontSizeStepper.minValue = 4;
    self.fontSizeStepper.maxValue = 200;
    self.fontSizeStepper.integerValue = 14;
    self.fontSizeStepper.increment = 1;
    self.fontSizeStepper.valueWraps = NO;
    self.fontSizeStepper.target = self;
    self.fontSizeStepper.action = @selector(stepperChanged:);
    [container addSubview:self.fontSizeStepper];
    y += rowHeight + spacing;

    // --- Variant ---
    NSTextField *variantLabel = [NSTextField labelWithString:@"Variant:"];
    variantLabel.frame = NSMakeRect(0, y, labelWidth, rowHeight);
    [container addSubview:variantLabel];

    self.variantPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(labelWidth, y, 200, rowHeight) pullsDown:NO];
    [self.variantPopup addItemWithTitle:@"Regular"];
    [self.variantPopup addItemWithTitle:@"Bold"];
    [self.variantPopup addItemWithTitle:@"Italic"];
    [self.variantPopup addItemWithTitle:@"Bold Italic"];
    self.variantPopup.target = self;
    self.variantPopup.action = @selector(fontSettingChanged:);
    [container addSubview:self.variantPopup];
    y += rowHeight + spacing;

    // --- Antialiasing ---
    self.antialiasCheckbox = [NSButton checkboxWithTitle:@"Antialiasing" target:self action:@selector(renderOptionChanged:)];
    self.antialiasCheckbox.frame = NSMakeRect(0, y, 200, rowHeight);
    self.antialiasCheckbox.state = NSControlStateValueOn;
    [container addSubview:self.antialiasCheckbox];
    y += rowHeight + spacing;

    // --- Retina ---
    self.retinaCheckbox = [NSButton checkboxWithTitle:@"Retina" target:self action:@selector(renderOptionChanged:)];
    self.retinaCheckbox.frame = NSMakeRect(0, y, 200, rowHeight);
    self.retinaCheckbox.state = NSControlStateValueOn;
    [container addSubview:self.retinaCheckbox];
    y += rowHeight + spacing;

    // --- Inspector Scale ---
    NSTextField *scaleLabel = [NSTextField labelWithString:@"Scale:"];
    scaleLabel.frame = NSMakeRect(0, y, labelWidth, rowHeight);
    [container addSubview:scaleLabel];

    self.scalePopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(labelWidth, y, 200, rowHeight) pullsDown:NO];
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
    y += rowHeight + spacing;

    // --- Background Color ---
    NSTextField *bgLabel = [NSTextField labelWithString:@"Background:"];
    bgLabel.frame = NSMakeRect(0, y, labelWidth, rowHeight);
    [container addSubview:bgLabel];

    self.backgroundColorWell = [[NSColorWell alloc] initWithFrame:NSMakeRect(labelWidth, y, 44, rowHeight)];
    self.backgroundColorWell.color = [NSColor whiteColor];
    self.backgroundColorWell.target = self;
    self.backgroundColorWell.action = @selector(backgroundColorChanged:);
    [container addSubview:self.backgroundColorWell];
    y += rowHeight + spacing;

    // --- Foreground Color ---
    NSTextField *fgLabel = [NSTextField labelWithString:@"Foreground:"];
    fgLabel.frame = NSMakeRect(0, y, labelWidth, rowHeight);
    [container addSubview:fgLabel];

    self.foregroundColorWell = [[NSColorWell alloc] initWithFrame:NSMakeRect(labelWidth, y, 44, rowHeight)];
    self.foregroundColorWell.color = [NSColor blackColor];
    self.foregroundColorWell.target = self;
    self.foregroundColorWell.action = @selector(foregroundColorChanged:);
    [container addSubview:self.foregroundColorWell];
    y += rowHeight + spacing;

    // Set fixed height for controls container
    NSLayoutConstraint *heightConstraint = [container.heightAnchor constraintEqualToConstant:y];
    heightConstraint.active = YES;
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

    CGFloat baseWidth = self.scrollView.contentSize.width;
    if (baseWidth <= 0) baseWidth = 334; // fallback

    // Set up text layout
    NSTextStorage *textStorage = [[NSTextStorage alloc] initWithString:self.displayText
                                                           attributes:@{
        NSFontAttributeName: self.currentFont,
        NSForegroundColorAttributeName: self.textForegroundColor
    }];

    NSLayoutManager *layoutManager = [[NSLayoutManager alloc] init];
    [textStorage addLayoutManager:layoutManager];

    NSTextContainer *textContainer = [[NSTextContainer alloc] initWithContainerSize:NSMakeSize(baseWidth, CGFLOAT_MAX)];
    textContainer.lineFragmentPadding = 5.0;
    [layoutManager addTextContainer:textContainer];

    // Force layout
    [layoutManager ensureLayoutForTextContainer:textContainer];
    NSRect usedRect = [layoutManager usedRectForTextContainer:textContainer];

    CGFloat textWidth = baseWidth;
    CGFloat textHeight = ceil(usedRect.size.height) + 10; // small padding
    if (textHeight < 40) textHeight = 40;

    // Determine backing scale
    CGFloat backingScale = 1.0;
    if (self.retinaEnabled) {
        backingScale = self.view.window.backingScaleFactor;
        if (backingScale < 1.0) backingScale = 2.0; // fallback for retina
    }

    NSInteger pixelWidth = (NSInteger)(textWidth * backingScale);
    NSInteger pixelHeight = (NSInteger)(textHeight * backingScale);

    // Create bitmap rep for controlling pixel resolution (retina vs 1x)
    NSBitmapImageRep *bitmapRep = [[NSBitmapImageRep alloc]
        initWithBitmapDataPlanes:NULL
                      pixelsWide:pixelWidth
                      pixelsHigh:pixelHeight
                   bitsPerSample:8
                 samplesPerPixel:4
                        hasAlpha:YES
                        isPlanar:NO
                  colorSpaceName:NSCalibratedRGBColorSpace
                     bytesPerRow:0
                    bitsPerPixel:0];
    bitmapRep.size = NSMakeSize(textWidth, textHeight);

    // Create image and draw with a properly flipped context
    // (lockFocusFlipped:YES makes NSLayoutManager render glyphs correctly)
    NSImage *image = [[NSImage alloc] initWithSize:NSMakeSize(textWidth, textHeight)];
    [image addRepresentation:bitmapRep];
    [image lockFocusFlipped:YES];

    NSGraphicsContext *ctx = [NSGraphicsContext currentContext];
    [ctx setShouldAntialias:self.antialiased];

    // Fill background
    [self.textBackgroundColor setFill];
    NSRectFill(NSMakeRect(0, 0, textWidth, textHeight));

    // Draw text glyphs
    NSRange glyphRange = [layoutManager glyphRangeForTextContainer:textContainer];
    [layoutManager drawBackgroundForGlyphRange:glyphRange atPoint:NSZeroPoint];
    [layoutManager drawGlyphsForGlyphRange:glyphRange atPoint:NSZeroPoint];

    [image unlockFocus];

    // Update render view — ensure it fills the entire scroll view content area
    CGFloat scaledWidth = textWidth * self.inspectorScale;
    CGFloat scaledHeight = textHeight * self.inspectorScale;
    NSSize visibleSize = self.scrollView.contentSize;
    CGFloat viewWidth = MAX(scaledWidth, visibleSize.width);
    CGFloat viewHeight = MAX(scaledHeight, visibleSize.height);

    self.renderView.fillColor = self.textBackgroundColor;
    self.renderView.renderedImage = image;
    [self.renderView setFrameSize:NSMakeSize(viewWidth, viewHeight)];
    [self.renderView setNeedsDisplay:YES];
}

#pragma mark - Actions

- (void)toggleEditing:(id)sender {
    self.isEditing = (self.editButton.state == NSControlStateValueOn);

    if (self.isEditing) {
        // Switch to editable text view, preserving colors
        self.textView.string = self.displayText ?: @"";
        self.textView.font = self.currentFont;
        self.textView.backgroundColor = self.textBackgroundColor;
        self.textView.textColor = self.textForegroundColor;
        self.textView.insertionPointColor = self.textForegroundColor;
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
    }
}

- (void)fontSettingChanged:(id)sender {
    [self updateFont];
    if (self.isEditing) {
        self.textView.font = self.currentFont;
    } else {
        [self renderText];
    }
}

- (void)stepperChanged:(id)sender {
    self.fontSizeField.integerValue = self.fontSizeStepper.integerValue;
    [self fontSettingChanged:sender];
}

- (void)renderOptionChanged:(id)sender {
    self.antialiased = (self.antialiasCheckbox.state == NSControlStateValueOn);
    self.retinaEnabled = (self.retinaCheckbox.state == NSControlStateValueOn);
    [self renderText];
}

- (void)scaleChanged:(id)sender {
    NSString *title = self.scalePopup.titleOfSelectedItem;
    NSInteger percent = [[title stringByReplacingOccurrencesOfString:@"%" withString:@""] integerValue];
    self.inspectorScale = percent / 100.0;
    [self renderText];
}

- (void)backgroundColorChanged:(id)sender {
    self.textBackgroundColor = self.backgroundColorWell.color;
    if (self.isEditing) {
        self.textView.backgroundColor = self.textBackgroundColor;
    } else {
        [self renderText];
    }
}

- (void)foregroundColorChanged:(id)sender {
    self.textForegroundColor = self.foregroundColorWell.color;
    if (self.isEditing) {
        self.textView.textColor = self.textForegroundColor;
        self.textView.insertionPointColor = self.textForegroundColor;
    } else {
        [self renderText];
    }
}

#pragma mark - Layout

- (void)viewDidLayout {
    [super viewDidLayout];
    if (!self.isEditing) {
        [self renderText];
    }
}

@end
