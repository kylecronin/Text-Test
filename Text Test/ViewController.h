#import <Cocoa/Cocoa.h>

@class TextRenderView;
@class BitmapFontRenderer;

@interface ViewController : NSViewController

// Text display
@property (nonatomic, strong) NSScrollView *scrollView;
@property (nonatomic, strong) TextRenderView *renderView;
@property (nonatomic, strong) NSTextView *textView;

// Controls
@property (nonatomic, strong) NSButton *editButton;
@property (nonatomic, strong) NSPopUpButton *fontFamilyPopup;
@property (nonatomic, strong) NSTextField *fontSizeField;
@property (nonatomic, strong) NSStepper *fontSizeStepper;
@property (nonatomic, strong) NSPopUpButton *variantPopup;
@property (nonatomic, strong) NSButton *antialiasCheckbox;
@property (nonatomic, strong) NSButton *smoothingCheckbox;
@property (nonatomic, strong) NSButton *hintingCheckbox;
@property (nonatomic, strong) NSButton *subpixelPosCheckbox;
@property (nonatomic, strong) NSButton *subpixelQuantCheckbox;
@property (nonatomic, strong) NSButton *retinaCheckbox;
@property (nonatomic, strong) NSPopUpButton *ligaturesPopup;
@property (nonatomic, strong) NSPopUpButton *renderModePopup;
@property (nonatomic, strong) NSPopUpButton *scalePopup;
@property (nonatomic, strong) NSColorWell *backgroundColorWell;
@property (nonatomic, strong) NSColorWell *foregroundColorWell;
@property (nonatomic, strong) NSTextField *kernField;
@property (nonatomic, strong) NSStepper *kernStepper;
@property (nonatomic, strong) NSPopUpButton *os9AdvancePopup;
@property (nonatomic, strong) NSTextField *os9OversampleField;
@property (nonatomic, strong) NSStepper *os9OversampleStepper;

// State
@property (nonatomic, copy) NSString *displayText;
@property (nonatomic, strong) NSFont *currentFont;
@property (nonatomic, strong) NSColor *textBackgroundColor;
@property (nonatomic, strong) NSColor *textForegroundColor;
@property (nonatomic, assign) BOOL isEditing;
@property (nonatomic, assign) BOOL antialiased;
@property (nonatomic, assign) BOOL fontSmoothing;
@property (nonatomic, assign) BOOL hinting;
@property (nonatomic, assign) BOOL subpixelPositioning;
@property (nonatomic, assign) BOOL subpixelQuantization;
@property (nonatomic, assign) BOOL retinaEnabled;
@property (nonatomic, assign) NSInteger ligatureLevel;
@property (nonatomic, assign) CGFloat inspectorScale;
@property (nonatomic, assign) CGFloat kernValue;
@property (nonatomic, assign) NSInteger renderMode; // 0-6: CoreText, CT(auto kern), AppKit Layout, Bitmap Strikes, CT(screen adv), CT(bdat adv), OS9 Antialias
@property (nonatomic, assign) NSInteger os9AdvanceMode; // 0=screen font, 1=round(CT), 2=floor(CT), 3=ceil(CT)
@property (nonatomic, assign) NSInteger os9Oversample;  // 2, 3, 4, etc.
@property (nonatomic, strong) BitmapFontRenderer *bitmapRenderer;
@property (nonatomic, strong) NSTextField *diagnosticLabel;

@end
