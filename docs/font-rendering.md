# Font Rendering Architecture

## Overview

Text Test has 7 render modes (0-6) in `ViewController.m`. All are dispatched from the `renderText` method (around line 674) via a switch on `self.renderMode`. Each mode produces an `NSImage` that gets displayed in a `TextRenderView` (an NSView subclass).

All render methods share the same signature:
```objc
- (NSImage *)render___WithBaseWidth:(CGFloat)baseWidth
                           textInset:(CGFloat)textInset
                        contentWidth:(CGFloat)contentWidth
                           textWidth:(CGFloat *)outTextWidth
                          textHeight:(CGFloat *)outTextHeight;
```

## Mode 6: OS9 Antialias (the main one)

**Method**: `renderOS9AntialiasWithBaseWidth:` (ViewController.m ~line 1122)

This is the flagship render mode. It reproduces Mac OS 9's antialiased text rendering by reading pre-rendered grayscale bitmap strikes from Charcoal.ttf's `bloc`/`bdat` tables.

### How it works, step by step

1. **Font path resolution**: Gets the font's on-disk path via `CTFontCopyAttribute(kCTFontURLAttribute)`. Creates/reuses a `BitmapFontRenderer` instance keyed by path.

2. **ppem selection**: `ppem = round(font.pointSize)`. Checks `nearestPPEM` for an exact match. If no exact match exists, **falls back to CoreText** (mode 0). This is intentional — bitmap strikes at wrong sizes look bad.

3. **baseWidth flooring**: `baseWidth = floor(baseWidth)` prevents sub-pixel scaling jitter. Without this, AppKit would scale a 535px bitmap into a 534.5pt NSImage, causing visible flexing during resize.

4. **Line metrics**: Reads `ascender` and `descender` from the bitmap strike's `sbitLineMetrics` in the bloc table. `lineHeight = ascender - descender`.

5. **Layout pass**: For each character, looks up the advance width from the bitmap strike via `bdatAdvanceForCharacter:ppem:`. Tracks `xPositions[]` and `lineNumbers[]` arrays. Handles word wrapping when `curX + advance > contentWidth`.

6. **Bitmap creation**: Creates a 1x BGRA `CGBitmapContext`. This is always 1x — bitmap strikes are inherently pixel-exact, so retina scaling is not used. Gets direct pointer to pixel buffer via `CGBitmapContextGetData`.

7. **Background fill**: Fills entire buffer with `textBackgroundColor` in BGRA byte order.

8. **Alpha map**: Allocates a `uint8_t` per pixel to track the maximum foreground alpha written. This is critical for the max-alpha compositing described below.

9. **Glyph blitting loop**: For each character:
   - Gets pixel data + `BigGlyphMetrics` via `bitmapForCharacter:ppem:metrics:dataSize:`
   - Computes pixel position:
     - `glyphX = textInset + xPositions[i] + metrics.horiBearingX`
     - `baselineY = textInset + ascender + lineNumbers[i] * lineHeight`
     - `glyphTopY = baselineY - metrics.horiBearingY`
   - For each pixel in the glyph bitmap (width x height, row-major):
     - Read alpha byte (0-255, since bitDepth=8)
     - **Max-alpha check**: `if (alpha <= alphaMap[pixel]) continue;` — skip if we've already written more opaque foreground here
     - Update alphaMap
     - Blend: `output = (bg * (255-alpha) + fg * alpha + 127) / 255`
     - Write BGRA (byte order is B,G,R,A due to `kCGBitmapByteOrder32Host`)

10. **NSImage creation**: `CGBitmapContextCreateImage` + wrap in NSImage at exact point dimensions.

### Max-Alpha Compositing

This is the key technique that prevents glyph overlap artifacts. Many characters have negative `horiBearingX` values (e.g., italic shapes, 'V', 'W') causing them to overlap the previous character's pixel space.

Without max-alpha: a later glyph's low-alpha edge pixels would overwrite a previous glyph's full-alpha stem pixels, creating visible "bites" taken out of stems.

With max-alpha: each pixel only gets written if the new alpha exceeds what's already there. This means:
- A stem at alpha=255 never gets overwritten by an edge pixel at alpha=64
- Overlapping antialiased edges take the maximum, which looks correct

The `alphaMap` buffer (one byte per output pixel) tracks this. It's separate from the BGRA buffer because we need to compare alpha values independently of the blended RGB result.

### Pixel data format

Each glyph's pixel data is `width * height` bytes, row-major, top-to-bottom. Each byte is a grayscale alpha value:
- 0 = fully transparent (background)
- 255 = fully opaque (foreground)
- 1-254 = antialiased edge

## Mode 3: Bitmap Strikes

**Method**: `renderBitmapStrikeWithBaseWidth:` (ViewController.m ~line 746)

Uses `BitmapFontRenderer.renderString:` to render directly. Supports both:
- **bloc/bdat** TrueType bitmap strikes (Charcoal) — mono or grayscale
- **NFNT** Mac resource fork bitmaps (Geneva .dfont) — mono only

Unlike Mode 6, this uses `nearestPPEM` (not exact match), so it works at any size by snapping to the closest available strike. The rendering is done inside BitmapFontRenderer's `renderString:atPoint:ppem:maxWidth:intoContext:foreground:kernExtra:` which handles both NFNT and bloc/bdat paths.

The BitmapFontRenderer rendering path uses `CGContextFillRect` per pixel (or per set bit for mono), which is simpler but doesn't do the max-alpha compositing of Mode 6. For the grayscale path it uses `CGContextSetAlpha` per pixel.

## Mode 5: CT (bdat adv)

**Method**: `renderBdatAdvancesWithBaseWidth:` (ViewController.m ~line 930)

Hybrid approach: uses bitmap strike advance widths for character spacing, but renders actual outline glyphs via `CTFontDrawGlyphs`. This shows what text would look like if CoreText used bitmap advances instead of outline metrics.

Has a complex fallback chain for getting advances:
1. Try `CTFontCopyTable` for `bloc`/`bdat` (or `EBLC`/`EBDT`)
2. If that fails, try `BitmapFontRenderer` for direct file parsing
3. If that fails, try NFNT resources from .dfont
4. Last resort: use outline advances

## Modes 0, 1: CoreText

**Method**: `renderCoreTextWithBaseWidth:` (ViewController.m ~line 1445)

Standard CoreText rendering via `CTFramesetter`. Mode 0 always sets `NSKernAttributeName` (which disables auto-kerning when value is 0). Mode 1 only sets kern when non-zero, preserving CoreText's built-in kerning.

## Mode 2: AppKit Layout

**Method**: `renderAppKitLayoutWithBaseWidth:` — NSLayoutManager + NSTextStorage rendering. Uses `NSLayoutManager.drawGlyphsForGlyphRange:atPoint:`.

## Mode 4: CT (screen adv)

**Method**: `renderScreenAdvancesWithBaseWidth:` (ViewController.m ~line 1320)

Gets integer advance widths from `NSFont.screenFont.advancementForGlyph:`. These are the same advances NSTextView uses. Renders outline glyphs via CTFontDrawGlyphs at screen-font-computed positions.

## The OS9 Antialiasing Algorithm

The pixel data in Charcoal.ttf's bitmap strikes was generated using the Mac OS 9 antialiasing algorithm, reproduced via FreeType:

1. **Hint at target ppem**: Load the glyph outline with FreeType's TrueType interpreter version 35 (the Apple-compatible interpreter). `FT_LOAD_DEFAULT | FT_LOAD_NO_BITMAP` — use the outline, apply hinting, but don't load any existing bitmaps.

2. **Scale hinted outline by 4x**: After hinting snaps stems to the pixel grid at the target ppem, scale the outline coordinates by 4x using `FT_Outline_Transform` with a 16.16 fixed-point matrix `(4*0x10000, 0, 0, 4*0x10000)`. This preserves the hinting decisions while giving us 4x resolution.

3. **Grid-align to 4x boundaries**: Expand the bounding box so width and height are multiples of 4 (pad if needed). This ensures clean NxN blocks for downsampling.

4. **Mono rasterize at 4x**: Create an `FT_Bitmap` with `pixel_mode=FT_PIXEL_MODE_MONO` at the 4x dimensions. Translate the outline so `xMin -> 0, yMin -> 0`, then call `FT_Outline_Get_Bitmap`. This produces a crisp black-and-white bitmap at 4x the target resolution.

5. **4x4 box-filter downsample**: For each 4x4 pixel block, count the number of ON (1) bits (0-16). Convert to grayscale: `alpha = round(count * 255.0 / 16)`. This gives 17 possible alpha levels (0, 16, 32, 48, ..., 240, 255).

6. **Trim**: Remove all-zero rows and columns from edges. Recalculate bearings based on trim offsets.

This algorithm is implemented in `/tmp/gen_multi_strikes.py` (see [font-patching.md](font-patching.md)).

### Why FT_Outline_Transform and not just high-res rendering?

FreeType's hinting operates at a specific ppem. If you render at 48ppem (4x of 12), you get hinting decisions for 48ppem, not 12ppem. The correct approach is:
1. Hint at the target ppem (e.g., 12)
2. Scale the already-hinted outline by 4x
3. Rasterize without additional hinting

This preserves the exact stem widths, alignment, and spacing that the hinter chose for the target size.

### Why mono rasterization at 4x instead of grayscale?

Mac OS 9's actual algorithm used mono rasterization at an oversampled resolution. The anti-aliasing comes purely from the box-filter downsample. Using FreeType's grayscale rasterizer would produce different-looking results because it uses a different coverage calculation algorithm.

## Font Registration

Fonts are registered via `ATSApplicationFontsPath=.` in Info.plist. This tells the system to load all font files from the app bundle's Resources directory. Charcoal.ttf is a project member and gets copied to the bundle automatically.

After registration, fonts appear in `NSFontManager` and can be created via `NSFont fontWithName:`. The font's internal `name` table determines the display name (currently "Charcoal").

## Diagnostics

The `updateDiagnostics` method (ViewController.m ~line 1564) displays:
- Render mode name and font file path
- Per-character advances from: CoreText, screen font, hdmx, bdat
- BitmapFontRenderer diagnostic string (available strikes, bit depths)
- OS9 mode: current ppem and whether bitmap strike or CoreText fallback is active
- NSLayoutManager X positions for comparison
