#import "ViewController.h"
#import "TextRenderView.h"
#import "BitmapFontRenderer.h"
#import "OS9GlyphAtlas.h"
#import <CoreText/CoreText.h>
#import <dlfcn.h>

// Big-endian byte reading helpers for font table parsing
static inline uint16_t readBE16(const uint8_t *p) { return (uint16_t)(p[0] << 8 | p[1]); }
static inline uint32_t readBE32(const uint8_t *p) { return (uint32_t)(p[0] << 24 | p[1] << 16 | p[2] << 8 | p[3]); }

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

#pragma mark - bdat Advance Lookup via CTFontCopyTable

// Read bitmap strike advance for a glyph from bloc/bdat tables obtained via CTFontCopyTable.
// This works regardless of font file format (.dfont, .ttf, etc.)
+ (uint8_t)bdatAdvanceForGlyphID:(CGGlyph)glyphID
                             ppem:(NSInteger)ppem
                         blocBytes:(const uint8_t *)bloc blocLength:(CFIndex)blocLen
                         bdatBytes:(const uint8_t *)bdat bdatLength:(CFIndex)bdatLen {
    if (blocLen < 8) return 0;

    uint32_t numSizes = readBE32(bloc + 4);

    for (uint32_t s = 0; s < numSizes; s++) {
        uint32_t so = 8 + s * 48;
        if (so + 48 > (uint32_t)blocLen) break;

        uint8_t ppemX = bloc[so + 44];
        if (ppemX != ppem) continue;

        uint32_t indexSubTableArrayOffset = readBE32(bloc + so);
        uint32_t numberOfIndexSubTables = readBE32(bloc + so + 8);

        // Iterate indexSubTables to find the one covering this glyph
        for (uint32_t t = 0; t < numberOfIndexSubTables; t++) {
            uint32_t entryOff = indexSubTableArrayOffset + t * 8;
            if (entryOff + 8 > (uint32_t)blocLen) break;

            uint16_t subFirstGlyph = readBE16(bloc + entryOff);
            uint16_t subLastGlyph = readBE16(bloc + entryOff + 2);
            uint32_t additionalOffset = readBE32(bloc + entryOff + 4);

            if (glyphID < subFirstGlyph || glyphID > subLastGlyph) continue;

            uint32_t indexSubTableAbs = indexSubTableArrayOffset + additionalOffset;
            if (indexSubTableAbs + 8 > (uint32_t)blocLen) return 0;

            uint16_t indexFormat = readBE16(bloc + indexSubTableAbs);
            uint16_t imageFormat = readBE16(bloc + indexSubTableAbs + 2);
            uint32_t imageDataOffset = readBE32(bloc + indexSubTableAbs + 4);

            // We support indexFormat 3 (short offsets) with imageFormat 6 (bigGlyphMetrics + bitmap)
            if (indexFormat != 3 || imageFormat != 6) return 0;

            uint32_t offsetArrayStart = indexSubTableAbs + 8;
            uint32_t idx = glyphID - subFirstGlyph;
            uint32_t offArrPos = offsetArrayStart + idx * 2;
            if (offArrPos + 4 > (uint32_t)blocLen) return 0;

            uint16_t glyphOff = readBE16(bloc + offArrPos);
            uint16_t nextOff = readBE16(bloc + offArrPos + 2);

            if (nextOff <= glyphOff) return 0; // no bitmap

            uint32_t dataStart = imageDataOffset + glyphOff;
            if (dataStart + 8 > (uint32_t)bdatLen) return 0;

            // bigGlyphMetrics: byte 4 = horiAdvance
            return bdat[dataStart + 4];
        }
    }

    return 0;
}

#pragma mark - NFNT Advance Lookup from .dfont

// Parse a .dfont resource fork file to extract per-character bitmap advance widths.
// Strategy: 1) Find NFNT resources for the ppem. 2) If none, find the sfnt resource
// and read bloc/bdat tables from within it (the TrueType bitmap strike tables).
// Returns nil if the file is not a .dfont or has no bitmap data for the requested ppem.
+ (NSDictionary *)nfntAdvancesFromFontPath:(NSString *)path ppem:(NSInteger)ppem {
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data || data.length < 16) return nil;

    const uint8_t *bytes = (const uint8_t *)data.bytes;
    NSUInteger length = data.length;

    // Resource fork header
    uint32_t dataOffset = readBE32(bytes + 0);
    uint32_t mapOffset = readBE32(bytes + 4);

    // Basic validation: check offsets are reasonable
    if (dataOffset > length || mapOffset > length || mapOffset + 30 > length) return nil;

    // Resource map: type list offset at mapOffset+24
    uint16_t typeListOffset = readBE16(bytes + mapOffset + 24);
    uint32_t typeListAbs = mapOffset + typeListOffset;
    if (typeListAbs + 2 > length) return nil;

    uint16_t numTypesMinusOne = readBE16(bytes + typeListAbs);
    uint16_t numTypes = numTypesMinusOne + 1;

    // Preliminary pass: find FOND resource and build resID→pointSize mapping for Regular style.
    // This filters out Bold/Italic NFNT resources and provides correct ppem values.
    NSMutableDictionary *fondResIDtoPPEM = nil;  // @(resID) → @(pointSize)
    for (uint16_t t = 0; t < numTypes; t++) {
        uint32_t typeEntryOff = typeListAbs + 2 + t * 8;
        if (typeEntryOff + 8 > length) break;
        uint32_t typeCode = readBE32(bytes + typeEntryOff);
        if (typeCode != 'FOND') continue;
        uint16_t refListOffset = readBE16(bytes + typeEntryOff + 6);
        uint32_t refListAbs = typeListAbs + refListOffset;
        if (refListAbs + 12 <= length) {
            uint32_t resDataOff = ((uint32_t)bytes[refListAbs + 5] << 16) |
                                  ((uint32_t)bytes[refListAbs + 6] << 8) |
                                  (uint32_t)bytes[refListAbs + 7];
            uint32_t resAbsOff = dataOffset + resDataOff;
            if (resAbsOff + 4 <= length) {
                uint32_t resLength = readBE32(bytes + resAbsOff);
                uint32_t fondStart = resAbsOff + 4;
                if (fondStart + 54 <= length && resLength >= 54) {
                    const uint8_t *fond = bytes + fondStart;
                    uint16_t numAssoc = readBE16(fond + 52) + 1;
                    fondResIDtoPPEM = [NSMutableDictionary dictionary];
                    for (uint16_t a = 0; a < numAssoc; a++) {
                        uint32_t entryOff = 54 + a * 6;
                        if (entryOff + 6 > resLength) break;
                        uint16_t pointSize = readBE16(fond + entryOff);
                        uint16_t styleCode = readBE16(fond + entryOff + 2);
                        uint16_t fontResID = readBE16(fond + entryOff + 4);
                        if (styleCode == 0 && pointSize > 0) {
                            [fondResIDtoPPEM setObject:@(pointSize) forKey:@(fontResID)];
                        }
                    }
                }
            }
        }
        break;
    }

    // Main pass: look for NFNT/FONT resources (filtered by FOND),
    // then sfnt resource for bloc/bdat fallback
    const uint8_t *sfntData = NULL;
    uint32_t sfntLength = 0;

    for (uint16_t t = 0; t < numTypes; t++) {
        uint32_t typeEntryOff = typeListAbs + 2 + t * 8;
        if (typeEntryOff + 8 > length) break;

        uint32_t typeCode = readBE32(bytes + typeEntryOff);
        uint16_t numResMinusOne = readBE16(bytes + typeEntryOff + 4);
        uint16_t refListOffset = readBE16(bytes + typeEntryOff + 6);
        uint16_t numResources = numResMinusOne + 1;
        uint32_t refListAbs = typeListAbs + refListOffset;

        if (typeCode == 'NFNT' || typeCode == 'FONT') {
            // Try NFNT resources
            for (uint16_t r = 0; r < numResources; r++) {
                uint32_t refOff = refListAbs + r * 12;
                if (refOff + 12 > length) break;

                uint16_t resID = readBE16(bytes + refOff);
                uint32_t resDataOff = ((uint32_t)bytes[refOff + 5] << 16) |
                                      ((uint32_t)bytes[refOff + 6] << 8) |
                                      (uint32_t)bytes[refOff + 7];

                // Use FOND pointSize for filtering; skip non-Regular or wrong-ppem resources
                if (fondResIDtoPPEM) {
                    NSNumber *ppemNum = [fondResIDtoPPEM objectForKey:@(resID)];
                    if (!ppemNum || ppemNum.integerValue != ppem) continue;
                } else {
                    NSInteger resPPEM = resID % 128;
                    if (resPPEM != ppem) continue;
                }

                uint32_t resAbsOff = dataOffset + resDataOff;
                if (resAbsOff + 4 > length) continue;
                uint32_t resLength = readBE32(bytes + resAbsOff);
                uint32_t nfntStart = resAbsOff + 4;
                if (nfntStart + 26 > length || resLength < 26) continue;

                const uint8_t *nfnt = bytes + nfntStart;
                uint16_t firstChar = readBE16(nfnt + 2);
                uint16_t lastChar = readBE16(nfnt + 4);
                uint16_t oWTLoc = readBE16(nfnt + 16);

                // oWTLoc is a word offset FROM ITSELF (byte 16 in NFNT resource)
                uint32_t widthTableByteOff = 16 + (uint32_t)oWTLoc * 2;
                uint32_t numEntries = lastChar - firstChar + 2;
                if (widthTableByteOff + numEntries * 2 > resLength) continue;

                NSMutableDictionary *advances = [NSMutableDictionary dictionary];
                for (uint32_t c = 0; c < numEntries; c++) {
                    uint32_t entryOff = widthTableByteOff + c * 2;
                    uint8_t charBitmapOffset = nfnt[entryOff];
                    uint8_t charWidth = nfnt[entryOff + 1];
                    if (charBitmapOffset == 0xFF && charWidth == 0xFF) continue;
                    [advances setObject:@(charWidth) forKey:@(firstChar + c)];
                }
                if (advances.count > 0) return advances;
            }
        } else if (typeCode == 'sfnt') {
            // Remember the sfnt resource for later parsing
            if (numResources > 0 && refListAbs + 12 <= length) {
                uint32_t resDataOff = ((uint32_t)bytes[refListAbs + 5] << 16) |
                                      ((uint32_t)bytes[refListAbs + 6] << 8) |
                                      (uint32_t)bytes[refListAbs + 7];
                uint32_t resAbsOff = dataOffset + resDataOff;
                if (resAbsOff + 4 <= length) {
                    sfntLength = readBE32(bytes + resAbsOff);
                    sfntData = bytes + resAbsOff + 4;
                    if (resAbsOff + 4 + sfntLength > length) {
                        sfntData = NULL;
                        sfntLength = 0;
                    }
                }
            }
        }
    }

    // No NFNT found — try parsing bloc/bdat from sfnt resource
    if (!sfntData || sfntLength < 12) return nil;

    // Parse sfnt TrueType table directory
    uint16_t numTables = readBE16(sfntData + 4);
    const uint8_t *blocTab = NULL; CFIndex blocTabLen = 0;
    const uint8_t *bdatTab = NULL; CFIndex bdatTabLen = 0;
    const uint8_t *cmapTab = NULL; CFIndex cmapTabLen = 0;

    for (uint16_t i = 0; i < numTables; i++) {
        uint32_t tOff = 12 + i * 16;
        if (tOff + 16 > sfntLength) break;

        uint32_t tag = readBE32(sfntData + tOff);
        uint32_t tableOffset = readBE32(sfntData + tOff + 8);
        uint32_t tableLength = readBE32(sfntData + tOff + 12);

        if (tableOffset + tableLength > sfntLength) continue;

        if (tag == 'bloc' || tag == 'EBLC') { blocTab = sfntData + tableOffset; blocTabLen = tableLength; }
        else if (tag == 'bdat' || tag == 'EBDT') { bdatTab = sfntData + tableOffset; bdatTabLen = tableLength; }
        else if (tag == 'cmap') { cmapTab = sfntData + tableOffset; cmapTabLen = tableLength; }
    }

    if (!blocTab || !bdatTab || !cmapTab) return nil;

    // Parse cmap to build character→glyphID mapping (format 12 preferred)
    if (cmapTabLen < 4) return nil;
    uint16_t numSubtables = readBE16(cmapTab + 2);
    const uint8_t *cmapSubtable = NULL;

    for (uint16_t i = 0; i < numSubtables; i++) {
        uint32_t recOff = 4 + i * 8;
        if (recOff + 8 > cmapTabLen) break;
        uint32_t subtableOffset = readBE32(cmapTab + recOff + 4);
        if (subtableOffset + 2 > cmapTabLen) continue;
        uint16_t fmt = readBE16(cmapTab + subtableOffset);
        if (fmt == 12) { cmapSubtable = cmapTab + subtableOffset; break; }
    }
    if (!cmapSubtable) return nil;

    // Use cmap format 12 to map chars, then get bdat advances
    if (cmapSubtable + 16 > cmapTab + cmapTabLen) return nil;
    uint32_t nGroups = readBE32(cmapSubtable + 12);

    // Build advances for ASCII printable range (covers most text)
    NSMutableDictionary *advances = [NSMutableDictionary dictionary];
    for (unichar ch = 0; ch < 256; ch++) {
        // cmap format 12 lookup
        uint32_t glyphID = 0;
        for (uint32_t g = 0; g < nGroups; g++) {
            uint32_t gOff = 16 + g * 12;
            if (cmapSubtable + gOff + 12 > cmapTab + cmapTabLen) break;
            uint32_t startChar = readBE32(cmapSubtable + gOff);
            uint32_t endChar = readBE32(cmapSubtable + gOff + 4);
            uint32_t startGlyph = readBE32(cmapSubtable + gOff + 8);
            if (ch >= startChar && ch <= endChar) {
                glyphID = startGlyph + (ch - startChar);
                break;
            }
        }
        if (glyphID == 0 && ch != 0) continue;

        // Look up bdat advance for this glyph
        uint8_t adv = [ViewController bdatAdvanceForGlyphID:(CGGlyph)glyphID
                                                       ppem:ppem
                                                  blocBytes:blocTab blocLength:blocTabLen
                                                  bdatBytes:bdatTab bdatLength:bdatTabLen];
        if (adv > 0) {
            [advances setObject:@(adv) forKey:@(ch)];
        }
    }

    return advances.count > 0 ? advances : nil;
}

#pragma mark - View Lifecycle

- (void)loadView {
    self.view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 350, 700)];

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
    self.os9AdvanceMode = 0; // screen font
    self.os9Oversample = 4;  // 4x4 supersampling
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
    CGFloat controlsHeight = 12 * rowHeight + 11 * spacing;

    // --- Controls container (bottom, fixed height) ---
    NSView *controlsContainer = [[NSView alloc] initWithFrame:NSMakeRect(
        margin, margin, viewWidth - margin * 2, controlsHeight)];
    controlsContainer.autoresizingMask = NSViewWidthSizable | NSViewMaxYMargin;
    [self.view addSubview:controlsContainer];

    // --- Diagnostic label (between controls and scroll view) ---
    CGFloat diagHeight = 140;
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
    [self.renderModePopup addItemWithTitle:@"OS9 Antialias"];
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

    // --- OS9 Options (advance mode + oversample factor) ---
    y -= (rowHeight + spacing);
    NSTextField *os9Label = [self makeLabelWithString:@"OS9:"];
    os9Label.frame = NSMakeRect(0, y, labelWidth, rowHeight);
    [container addSubview:os9Label];

    self.os9AdvancePopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(labelWidth, y, 110, rowHeight) pullsDown:NO];
    [self.os9AdvancePopup addItemWithTitle:@"Screen Adv"];
    [self.os9AdvancePopup addItemWithTitle:@"Round(CT)"];
    [self.os9AdvancePopup addItemWithTitle:@"Floor(CT)"];
    [self.os9AdvancePopup addItemWithTitle:@"Ceil(CT)"];
    self.os9AdvancePopup.target = self;
    self.os9AdvancePopup.action = @selector(os9OptionChanged:);
    [container addSubview:self.os9AdvancePopup];

    NSTextField *osLabel = [self makeLabelWithString:@"x"];
    osLabel.frame = NSMakeRect(labelWidth + 115, y, 12, rowHeight);
    [container addSubview:osLabel];

    self.os9OversampleField = [[NSTextField alloc] initWithFrame:NSMakeRect(labelWidth + 127, y, 30, rowHeight)];
    self.os9OversampleField.integerValue = 4;
    self.os9OversampleField.target = self;
    self.os9OversampleField.action = @selector(os9OptionChanged:);
    [container addSubview:self.os9OversampleField];

    self.os9OversampleStepper = [[NSStepper alloc] initWithFrame:NSMakeRect(labelWidth + 159, y, 19, rowHeight)];
    self.os9OversampleStepper.minValue = 2;
    self.os9OversampleStepper.maxValue = 8;
    self.os9OversampleStepper.integerValue = 4;
    self.os9OversampleStepper.increment = 1;
    self.os9OversampleStepper.valueWraps = NO;
    self.os9OversampleStepper.target = self;
    self.os9OversampleStepper.action = @selector(os9OversampleStepperChanged:);
    [container addSubview:self.os9OversampleStepper];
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
        case 6: // OS9 Antialias
            image = [self renderOS9AntialiasWithBaseWidth:baseWidth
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
    // Render text using bitmap strike pixel data for correct glyph shapes and spacing.
    // Uses BitmapFontRenderer which now handles both .ttf and .dfont files.
    // Falls back to CTFontDrawGlyphs only if no bitmap strike is available.

    NSFont *font = self.currentFont;
    CTFontRef ctFont = CTFontCreateWithName((__bridge CFStringRef)font.fontName,
                                            font.pointSize, NULL);
    NSInteger ppem = (NSInteger)round(font.pointSize);

    NSURL *fontURL = (__bridge_transfer NSURL *)CTFontCopyAttribute(ctFont, kCTFontURLAttribute);
    NSString *fontPath = fontURL.path;

    // Check if CTFontCopyTable can provide bdat data directly
    CFDataRef blocData = CTFontCopyTable(ctFont, 'bloc', 0);
    if (!blocData) blocData = CTFontCopyTable(ctFont, 'EBLC', 0);
    CFDataRef bdatTableData = CTFontCopyTable(ctFont, 'bdat', 0);
    if (!bdatTableData) bdatTableData = CTFontCopyTable(ctFont, 'EBDT', 0);

    const uint8_t *blocBytes = blocData ? CFDataGetBytePtr(blocData) : NULL;
    CFIndex blocLen = blocData ? CFDataGetLength(blocData) : 0;
    const uint8_t *bdatBytes = bdatTableData ? CFDataGetBytePtr(bdatTableData) : NULL;
    CFIndex bdatLen = bdatTableData ? CFDataGetLength(bdatTableData) : 0;

    BOOL hasBdatViaCTFont = (blocBytes && bdatBytes);

    // When CTFontCopyTable can't access bdat (e.g. .dfont on 10.7/10.15),
    // use BitmapFontRenderer for true bitmap pixel rendering instead of CTFontDrawGlyphs
    // (outline glyphs have different shapes/bearings that cause collisions at bitmap positions).
    if (!hasBdatViaCTFont && fontPath) {
        if (!self.bitmapRenderer || ![fontPath isEqualToString:self.bitmapRenderer.fontPath]) {
            self.bitmapRenderer = [[BitmapFontRenderer alloc] initWithFontPath:fontPath];
        }
        NSInteger bitmapPPEM = 0;
        if (self.bitmapRenderer) {
            bitmapPPEM = [self.bitmapRenderer nearestPPEM:ppem];
            if (bitmapPPEM != ppem) bitmapPPEM = 0;
        }
        if (bitmapPPEM > 0) {
            if (blocData) CFRelease(blocData);
            if (bdatTableData) CFRelease(bdatTableData);
            CFRelease(ctFont);
            return [self renderBitmapStrikesWithBaseWidth:baseWidth
                                                textInset:textInset
                                             contentWidth:contentWidth
                                                textWidth:outTextWidth
                                               textHeight:outTextHeight];
        }
    }

    // If no bdat from CTFontCopyTable, try NFNT advances from .dfont
    NSDictionary *nfntAdvances = nil;
    if (!hasBdatViaCTFont && fontPath) {
        nfntAdvances = [ViewController nfntAdvancesFromFontPath:fontPath ppem:ppem];
    }

    // Get glyphs
    NSInteger charCount = (NSInteger)self.displayText.length;
    UniChar *characters = malloc(sizeof(UniChar) * charCount);
    CGGlyph *glyphs = malloc(sizeof(CGGlyph) * charCount);
    [self.displayText getCharacters:characters range:NSMakeRange(0, charCount)];
    CTFontGetGlyphsForCharacters(ctFont, characters, glyphs, charCount);

    // Get bitmap advances and compute positions
    CGFloat *xPositions = malloc(sizeof(CGFloat) * charCount);
    CGFloat curX = 0;

    CGFloat ascender = CTFontGetAscent(ctFont);
    CGFloat descender = CTFontGetDescent(ctFont);
    CGFloat lineHeight = ceil(ascender + descender + CTFontGetLeading(ctFont));
    if (lineHeight < 1) lineHeight = ceil(font.pointSize * 1.2);

    NSInteger lineCount = 1;
    for (NSInteger i = 0; i < charCount; i++) {
        if (curX > 0 && curX >= contentWidth) {
            lineCount++;
            curX = 0;
        }
        xPositions[i] = curX;
        CGFloat advance;
        if (hasBdatViaCTFont) {
            uint8_t bdatAdv = [ViewController bdatAdvanceForGlyphID:glyphs[i]
                                                               ppem:ppem
                                                          blocBytes:blocBytes blocLength:blocLen
                                                          bdatBytes:bdatBytes bdatLength:bdatLen];
            advance = (bdatAdv > 0) ? (CGFloat)bdatAdv : 6.0;
        } else if (nfntAdvances) {
            NSNumber *adv = [nfntAdvances objectForKey:@(characters[i])];
            advance = adv ? adv.doubleValue : 6.0;
        } else {
            CGSize ctAdv;
            CTFontGetAdvancesForGlyphs(ctFont, kCTFontOrientationHorizontal, &glyphs[i], &ctAdv, 1);
            advance = round(ctAdv.width);
        }
        if (self.kernValue != 0.0) advance += self.kernValue;
        curX += advance;
    }

    CGFloat textWidth = baseWidth;
    CGFloat textHeight = lineCount * lineHeight + textInset * 2;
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
        free(characters); free(glyphs); free(xPositions);
        if (blocData) CFRelease(blocData);
        if (bdatTableData) CFRelease(bdatTableData);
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

    // Draw glyphs at bdat-computed positions using CTFontDrawGlyphs (outline fallback)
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
    if (blocData) CFRelease(blocData);
    if (bdatTableData) CFRelease(bdatTableData);

    CGImageRef cgImage = CGBitmapContextCreateImage(cgCtx);
    CGContextRelease(cgCtx);

    NSImage *image = [[NSImage alloc] initWithCGImage:cgImage size:NSMakeSize(textWidth, textHeight)];
    CGImageRelease(cgImage);
    CFRelease(ctFont);

    return image;
}

/// Mac OS 9 antialiased text rendering using pre-rendered FreeType glyph atlas.
/// The atlas was generated with the true Mac OS 9 algorithm: TrueType hinting at 12ppem,
/// mono rasterization at 4x, NxN box-filter downsample. This produces crisp H/V stems
/// because hinting snaps outlines to the 1x pixel grid before oversampled rasterization.
- (NSImage *)renderOS9AntialiasWithBaseWidth:(CGFloat)baseWidth
                                    textInset:(CGFloat)textInset
                                 contentWidth:(CGFloat)contentWidth
                                    textWidth:(CGFloat *)outTextWidth
                                   textHeight:(CGFloat *)outTextHeight {
    // Atlas metrics from FreeType: ascender=12, descender=3, height=16 (Charcoal OS9 at 12ppem)
    NSInteger ascender = 12;
    NSInteger lineHeight = 16;

    // Compute positions with line wrapping using atlas advances
    NSInteger charCount = (NSInteger)self.displayText.length;
    UniChar *characters = malloc(sizeof(UniChar) * charCount);
    [self.displayText getCharacters:characters range:NSMakeRange(0, charCount)];

    CGFloat *xPositions = malloc(sizeof(CGFloat) * charCount);
    NSInteger *lineNumbers = malloc(sizeof(NSInteger) * charCount);
    CGFloat curX = 0;
    NSInteger curLine = 0;
    NSInteger lineCount = 1;

    for (NSInteger i = 0; i < charCount; i++) {
        UniChar ch = characters[i];
        if (ch == '\n' || ch == '\r') {
            xPositions[i] = curX;
            lineNumbers[i] = curLine;
            curX = 0;
            curLine++;
            lineCount++;
            if (ch == '\r' && i + 1 < charCount && characters[i + 1] == '\n') {
                i++;
                xPositions[i] = 0;
                lineNumbers[i] = curLine;
            }
            continue;
        }

        // Look up advance from atlas
        NSInteger advance = 0;
        if (ch >= OS9_ATLAS_FIRST_CHAR && ch <= OS9_ATLAS_LAST_CHAR) {
            const OS9GlyphInfo *glyph = &os9_atlas_glyphs[ch - OS9_ATLAS_FIRST_CHAR];
            advance = glyph->advance;
        }
        if (self.kernValue != 0.0) advance += (NSInteger)self.kernValue;

        // Word wrap
        if (contentWidth > 0 && curX + advance > contentWidth && curX > 0) {
            curX = 0;
            curLine++;
            lineCount++;
        }

        xPositions[i] = curX;
        lineNumbers[i] = curLine;
        curX += advance;
    }

    // 1x output dimensions
    CGFloat textWidth = baseWidth;
    CGFloat textHeight = lineCount * lineHeight + textInset * 2;
    if (textHeight < 40) textHeight = 40;
    *outTextWidth = textWidth;
    *outTextHeight = textHeight;

    NSInteger width1x = (NSInteger)ceil(textWidth);
    NSInteger height1x = (NSInteger)ceil(textHeight);

    // Create 1x output bitmap
    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx1x = CGBitmapContextCreate(NULL, width1x, height1x, 8, 0,
        colorSpace, kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Host);
    CGColorSpaceRelease(colorSpace);

    if (!ctx1x) {
        free(characters); free(xPositions); free(lineNumbers);
        return nil;
    }

    uint8_t *data1x = (uint8_t *)CGBitmapContextGetData(ctx1x);
    size_t bpr1x = CGBitmapContextGetBytesPerRow(ctx1x);

    // Fill with background color
    NSColor *bgRGB = [self.textBackgroundColor colorUsingColorSpaceName:NSDeviceRGBColorSpace];
    NSColor *fgRGB = [self.textForegroundColor colorUsingColorSpaceName:NSDeviceRGBColorSpace];
    int bgR = (int)(bgRGB.redComponent * 255 + 0.5);
    int bgG = (int)(bgRGB.greenComponent * 255 + 0.5);
    int bgB = (int)(bgRGB.blueComponent * 255 + 0.5);
    int fgR = (int)(fgRGB.redComponent * 255 + 0.5);
    int fgG = (int)(fgRGB.greenComponent * 255 + 0.5);
    int fgB = (int)(fgRGB.blueComponent * 255 + 0.5);

    for (NSInteger y = 0; y < height1x; y++) {
        for (NSInteger x = 0; x < width1x; x++) {
            uint8_t *out = data1x + y * bpr1x + x * 4;
            out[0] = bgB; // BGRA byte order
            out[1] = bgG;
            out[2] = bgR;
            out[3] = 255;
        }
    }

    // Alpha buffer tracks max foreground alpha per pixel (for overlap handling)
    uint8_t *alphaMap = calloc(width1x * height1x, sizeof(uint8_t));

    // Blit each glyph from the atlas
    for (NSInteger i = 0; i < charCount; i++) {
        UniChar ch = characters[i];
        if (ch == '\n' || ch == '\r') continue;
        if (ch < OS9_ATLAS_FIRST_CHAR || ch > OS9_ATLAS_LAST_CHAR) continue;

        const OS9GlyphInfo *glyph = &os9_atlas_glyphs[ch - OS9_ATLAS_FIRST_CHAR];
        if (glyph->width == 0 || glyph->height == 0) continue;

        NSInteger glyphX = (NSInteger)(textInset + xPositions[i]) + glyph->bearing_x;
        // Bitmap data is stored top-to-bottom (y=0 = top of image).
        // Baseline for this line in memory (top-down) coordinates:
        NSInteger baselineY = (NSInteger)textInset + ascender + lineNumbers[i] * lineHeight;
        // Glyph top is bearing_y pixels above baseline:
        NSInteger glyphTopY = baselineY - glyph->bearing_y;

        const uint8_t *pixels = &os9_atlas_pixels[glyph->pixel_offset];

        for (NSInteger gy = 0; gy < glyph->height; gy++) {
            // Atlas pixel row 0 = top of glyph, gy increases downward
            NSInteger outY = glyphTopY + gy;
            if (outY < 0 || outY >= height1x) continue;

            for (NSInteger gx = 0; gx < glyph->width; gx++) {
                NSInteger outX = glyphX + gx;
                if (outX < 0 || outX >= width1x) continue;

                uint8_t alpha = pixels[gy * glyph->width + gx];
                if (alpha == 0) continue;

                // Max blending: only write if this pixel is more foreground
                // than what's already there. Prevents later glyphs with negative
                // bearings from erasing earlier glyphs' stem pixels.
                NSInteger alphaIdx = outY * width1x + outX;
                if (alpha <= alphaMap[alphaIdx]) continue;
                alphaMap[alphaIdx] = alpha;

                uint8_t *out = data1x + outY * bpr1x + outX * 4;
                if (alpha == 255) {
                    out[0] = fgB;
                    out[1] = fgG;
                    out[2] = fgR;
                } else {
                    // Blend: output = bg * (1-a) + fg * a
                    int a = alpha;
                    int ia = 255 - alpha;
                    out[0] = (uint8_t)((bgB * ia + fgB * a + 127) / 255);
                    out[1] = (uint8_t)((bgG * ia + fgG * a + 127) / 255);
                    out[2] = (uint8_t)((bgR * ia + fgR * a + 127) / 255);
                }
                out[3] = 255;
            }
        }
    }

    free(alphaMap);

    CGImageRef cgImage = CGBitmapContextCreateImage(ctx1x);
    CGContextRelease(ctx1x);

    NSImage *image = [[NSImage alloc] initWithCGImage:cgImage size:NSMakeSize(textWidth, textHeight)];
    CGImageRelease(cgImage);

    free(characters);
    free(xPositions);
    free(lineNumbers);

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
        case 6: modeName = @"OS9 Antialias"; break;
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

    // Bitmap advances: try bloc/bdat via CTFontCopyTable, then NFNT from .dfont
    CFDataRef blocData = CTFontCopyTable(ctFont, 'bloc', 0);
    if (!blocData) blocData = CTFontCopyTable(ctFont, 'EBLC', 0);
    CFDataRef bdatTableData = CTFontCopyTable(ctFont, 'bdat', 0);
    if (!bdatTableData) bdatTableData = CTFontCopyTable(ctFont, 'EBDT', 0);

    NSDictionary *nfntAdvances = nil;
    if (!blocData || !bdatTableData) {
        // No bloc/bdat — try parsing .dfont NFNT resources
        nfntAdvances = [ViewController nfntAdvancesFromFontPath:fontPath ppem:ppem];
    }

    [diag appendString:@"bmp:    "];
    if (blocData && bdatTableData) {
        const uint8_t *blocBytes = CFDataGetBytePtr(blocData);
        CFIndex blocLen = CFDataGetLength(blocData);
        const uint8_t *bdatBytes = CFDataGetBytePtr(bdatTableData);
        CFIndex bdatLen = CFDataGetLength(bdatTableData);
        for (NSInteger i = 0; i < maxChars; i++) {
            uint8_t adv = [ViewController bdatAdvanceForGlyphID:glyphs[i]
                                                           ppem:ppem
                                                      blocBytes:blocBytes blocLength:blocLen
                                                      bdatBytes:bdatBytes bdatLength:bdatLen];
            if (adv > 0) {
                [diag appendFormat:@"%d ", adv];
            } else {
                [diag appendString:@"? "];
            }
        }
        [diag appendString:@"(bdat)"];
    } else if (nfntAdvances) {
        for (NSInteger i = 0; i < maxChars; i++) {
            NSNumber *adv = [nfntAdvances objectForKey:@(characters[i])];
            if (adv) {
                [diag appendFormat:@"%d ", adv.intValue];
            } else {
                [diag appendString:@"? "];
            }
        }
        [diag appendString:@"(NFNT)"];
    } else {
        [diag appendString:@"(no bitmap data)"];
    }
    if (blocData) CFRelease(blocData);
    if (bdatTableData) CFRelease(bdatTableData);
    [diag appendString:@"\n"];

    // BitmapFontRenderer diagnostic
    if (self.bitmapRenderer) {
        [diag appendFormat:@"BFR:    %@\n", [self.bitmapRenderer diagnosticInfoForPPEM:ppem]];
    }

    // OS9 mode diagnostic: show which advances are being used
    if (self.renderMode == 6) {
        NSString *advModeName = @"Screen";
        switch (self.os9AdvanceMode) {
            case 1: advModeName = @"Round(CT)"; break;
            case 2: advModeName = @"Floor(CT)"; break;
            case 3: advModeName = @"Ceil(CT)"; break;
        }
        // Check for TrueType hinting tables
        CFDataRef fpgm = CTFontCopyTable(ctFont, 'fpgm', 0);
        CFDataRef prep = CTFontCopyTable(ctFont, 'prep', 0);
        CFDataRef cvt = CTFontCopyTable(ctFont, 'cvt ', 0);
        NSString *hintInfo = [NSString stringWithFormat:@"fpgm=%@ prep=%@ cvt=%@",
            fpgm ? @"Y" : @"N", prep ? @"Y" : @"N", cvt ? @"Y" : @"N"];
        if (fpgm) CFRelease(fpgm);
        if (prep) CFRelease(prep);
        if (cvt) CFRelease(cvt);
        [diag appendFormat:@"OS9:    %@  %ldx  asc=%.0f desc=%.0f lh=%.0f  %@\n",
         advModeName, (long)self.os9Oversample,
         ceil(CTFontGetAscent(ctFont)),
         ceil(CTFontGetDescent(ctFont)),
         ceil(CTFontGetAscent(ctFont) + CTFontGetDescent(ctFont) + CTFontGetLeading(ctFont)),
         hintInfo];
    }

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

- (void)os9OptionChanged:(id)sender {
    self.os9AdvanceMode = self.os9AdvancePopup.indexOfSelectedItem;
    self.os9Oversample = self.os9OversampleField.integerValue;
    if (self.os9Oversample < 2) self.os9Oversample = 2;
    if (self.os9Oversample > 8) self.os9Oversample = 8;
    self.os9OversampleStepper.integerValue = self.os9Oversample;
    [self renderText];
    [self saveSettings];
}

- (void)os9OversampleStepperChanged:(id)sender {
    self.os9Oversample = self.os9OversampleStepper.integerValue;
    self.os9OversampleField.integerValue = self.os9Oversample;
    [self renderText];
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
    [defaults setInteger:self.os9AdvanceMode forKey:@"os9AdvanceMode"];
    [defaults setInteger:self.os9Oversample forKey:@"os9Oversample"];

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
        if (self.renderMode < 0 || self.renderMode > 6) self.renderMode = 0;
        [self.renderModePopup selectItemAtIndex:self.renderMode];
    }

    if ([defaults objectForKey:@"os9AdvanceMode"]) {
        self.os9AdvanceMode = [defaults integerForKey:@"os9AdvanceMode"];
        if (self.os9AdvanceMode < 0 || self.os9AdvanceMode > 3) self.os9AdvanceMode = 0;
        [self.os9AdvancePopup selectItemAtIndex:self.os9AdvanceMode];
    }

    if ([defaults objectForKey:@"os9Oversample"]) {
        self.os9Oversample = [defaults integerForKey:@"os9Oversample"];
        if (self.os9Oversample < 2 || self.os9Oversample > 8) self.os9Oversample = 4;
        self.os9OversampleField.integerValue = self.os9Oversample;
        self.os9OversampleStepper.integerValue = self.os9Oversample;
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
