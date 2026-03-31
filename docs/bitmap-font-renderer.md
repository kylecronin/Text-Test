# BitmapFontRenderer Internals

`BitmapFontRenderer.h` / `BitmapFontRenderer.m`

A pure Objective-C parser and renderer for bitmap font data from TrueType `bloc`/`bdat` tables and Mac OS classic NFNT resources. No external dependencies beyond Foundation and CoreGraphics.

## Initialization Strategy

`initWithFontPath:` detects the file type from the first 4 bytes:

```
0x00010000 → TrueType (.ttf)
0x74727565 ('true') → Apple TrueType
0x4F54544F ('OTTO') → OpenType CFF
anything else → try .dfont resource fork
```

**For .ttf**: Parse directly. Must have `cmap` + `bloc` + `bdat` tables or init returns nil.

**For .dfont**:
1. Extract `sfnt` resource from the resource fork
2. Try parsing the sfnt for bloc/bdat
3. If sfnt has no bloc/bdat → fall back to NFNT resources
4. NFNT parsing uses the FOND resource to filter to Regular-style only (styleCode=0)

The `_useNFNT` flag tracks which path was taken. All public API methods check this flag and dispatch accordingly.

## Data Structures

### StrikeInfo (bloc/bdat strikes)

```c
typedef struct {
    NSInteger ppem;
    int8_t ascender;           // from sbitLineMetrics in bloc
    int8_t descender;          // negative value
    uint32_t indexSubTableArrayOffset;  // absolute byte offset in font data
    uint32_t numberOfIndexSubTables;
    uint32_t bdatBaseOffset;   // absolute offset of bdat table start
    uint16_t firstGlyph;       // glyph ID range covered
    uint16_t lastGlyph;
    uint8_t bitDepth;          // 1=mono, 8=grayscale
} StrikeInfo;
```

Max 16 strikes (`_strikes[16]`).

### NFNTStrike (Mac OS classic bitmap)

```c
typedef struct {
    NSInteger ppem;
    uint16_t firstChar;       // first character code
    uint16_t lastChar;        // last character code
    uint16_t rectHeight;      // height of all glyph bitmaps
    uint16_t rowWords;        // row stride in 16-bit words
    int16_t ascent;           // baseline to top
    int16_t descent;          // baseline to bottom (positive)
    int16_t leading;          // inter-line spacing
    uint32_t bitmapStart;     // byte offset within NFNT resource data
    uint32_t locTableStart;   // byte offset to location table
    uint32_t widOffTableStart; // byte offset to width/offset table
} NFNTStrike;
```

Max 32 NFNT strikes (`_nfntStrikes[32]`). Each backed by an NSData in `_nfntDataArray`, with a raw pointer cache in `_nfntBytePtrs[]`.

### CmapGroup (character-to-glyph mapping)

```c
typedef struct {
    uint32_t startChar;
    uint32_t endChar;
    uint32_t startGlyph;
} CmapGroup;
```

For cmap format 12, these map directly from the table's sequential map groups. For format 4, each character gets its own group (one entry per character, startChar == endChar). Looked up via binary search in `glyphIDForCharacter:`.

## Table Parsing Details

### parseFont (line ~349)

Locates these tables by scanning the table directory:
- **cmap**: character-to-glyph mapping (required)
- **bloc**: bitmap location table (required)
- **bdat**: bitmap data table (required)
- **hdmx**: horizontal device metrics (optional, for advance lookup fallback)
- **hmtx**: horizontal metrics (optional, last-resort advance fallback)
- **head**: font header (for unitsPerEm)
- **maxp**: maximum profile (for numGlyphs)
- **hhea**: horizontal header (for numOfLongHorMetrics)

Returns NO if cmap, bloc, or bdat are missing. Also returns NO if cmap parsing yields 0 groups or bloc parsing yields 0 strikes.

### parseCmap (line ~407)

Scans cmap subtables. Prefers format 12 (32-bit Unicode); falls back to format 4 (16-bit UCS-2).

**Format 4 parsing** (`parseCmapFormat4:`, line ~451): Creates one CmapGroup per character (not per segment). This is memory-wasteful for large fonts but keeps the binary search simple. Handles both `idRangeOffset == 0` (direct delta) and `idRangeOffset != 0` (indirect via glyphIdArray).

### parseBloc (line ~510)

Reads bitmapSizeTable entries. Key offsets within each 48-byte entry:
- Byte 0-3: indexSubTableArrayOffset (relative to bloc table start)
- Byte 8-11: numberOfIndexSubTables
- Byte 16: hori sbitLineMetrics.ascender (int8)
- Byte 17: hori sbitLineMetrics.descender (int8)
- Byte 40-41: startGlyphIndex (uint16)
- Byte 42-43: endGlyphIndex (uint16)
- Byte 44: ppemX (uint8)
- Byte 46: bitDepth (uint8) — **this is the critical field for grayscale support**

If bitDepth reads as 0, defaults to 1 (mono).

Stores `indexSubTableArrayOffset` as an **absolute** offset (bloc offset + relative offset) so glyph lookup doesn't need to know the bloc table's position.

## Glyph Bitmap Lookup

`bitmapForGlyph:strikeIndex:metrics:dataSize:` (line ~640)

1. Check glyphID is within strike's [firstGlyph, lastGlyph] range
2. Iterate through indexSubTables to find one covering this glyphID
3. Each indexSubTableArray entry (8 bytes): firstGlyph(2), lastGlyph(2), additionalOffset(4)
4. Compute absolute indexSubTable position = arrayStart + additionalOffset
5. Read indexFormat(2), imageFormat(2), imageDataOffset(4)
6. **Only supports indexFormat=3 + imageFormat=6** (short offsets, BigGlyphMetrics + bitmap)
7. Read offset array: `offset[idx]` and `offset[idx+1]` give the data range
8. Data starts at `bdatBaseOffset + imageDataOffset + offset[idx]`
9. First 8 bytes = BigGlyphMetrics, remainder = pixel data
10. Returns pointer to pixel data (within the NSData backing, so valid for renderer lifetime)

## Advance Width Lookup Chain

`advanceForGlyph:ppem:` tries three sources in order:

1. **bdat**: Read BigGlyphMetrics.horiAdvance from the bitmap strike
2. **hdmx**: Look up in horizontal device metrics table (integer advances per ppem)
3. **hmtx**: Scale outline advance from font units: `(advanceWidth * ppem + unitsPerEm/2) / unitsPerEm`

For NFNT, advances come directly from the width/offset table.

## NFNT Rendering (renderNFNTString, line ~973)

The NFNT format stores all character bitmaps in a single large monochrome bitmap strip:

```
[  space  | ! | " | # | $ | ... | ~ | missing_char ]
```

For each character:
1. **widOffTable**: `charOffset` (x drawing offset) and `charWidth` (advance) at index `(ch - firstChar) * 2`
2. **locTable**: `locStart` and `locEnd` column positions at index `(ch - firstChar) * 2` — defines the pixel columns in the bitmap strip
3. **Bitmap**: monochrome, `rowWords * 2` bytes per row, `rectHeight` rows. Extract bits from `locStart` to `locEnd` for each row.

Special values: `offset=0xFF, width=0xFF` means undefined character.

The `oWTLoc` field (NFNT header byte 16) encodes the width/offset table position as a word offset from itself: `byteOffset = 16 + oWTLoc * 2`. This is per "Inside Macintosh: Text" specification.

## FOND Resource Integration

When parsing NFNT from .dfont, the Font Association Table in the FOND resource maps resID → (pointSize, styleCode). Only entries with `styleCode == 0` (Regular) are kept. This filters out Bold, Italic, etc. that may share the same .dfont file.

Without FOND filtering, you'd get NFNT resources for all styles, and the renderer would incorrectly use a Bold strike for Regular text (or vice versa).

## Rendering Paths

### bloc/bdat Grayscale (bitDepth=8)

In `renderString:` (line ~937):
```objc
if (_strikes[si].bitDepth == 8) {
    for each row, col:
        alpha = pixelData[row * width + col]
        CGContextSetAlpha(ctx, alpha / 255.0)
        CGContextFillRect(ctx, rect(x+col, y+row, 1, 1))
    CGContextSetAlpha(ctx, 1.0)  // restore
}
```

Note: this per-pixel CGContext approach is simple but slow. The OS9 renderer in ViewController.m uses direct pixel buffer access instead for much better performance.

### bloc/bdat Monochrome (bitDepth=1)

```objc
rowStride = (width + 7) / 8
for each row, col:
    byte = pixelData[row * rowStride + col/8]
    bit = (byte >> (7 - col%8)) & 1
    if (bit) CGContextFillRect(...)
```

### NFNT Monochrome

Dispatched to `renderNFNTString:` which reads directly from the NFNT bitmap strip using the location table for column ranges and width/offset table for positioning.

## Public API Summary

| Method | Returns | Notes |
|--------|---------|-------|
| `initWithFontPath:` | self or nil | Parses font file |
| `availableSizes` | NSArray of NSNumber | All ppem values with strikes |
| `nearestPPEM:` | NSInteger | Closest available ppem |
| `getMetricsForPPEM:ascender:descender:` | void (out params) | Line metrics |
| `renderString:atPoint:ppem:maxWidth:intoContext:foreground:kernExtra:` | CGFloat advance | Full text render |
| `measureString:ppem:maxWidth:kernExtra:` | NSSize | Text dimensions |
| `bdatAdvanceForCharacter:ppem:` | uint8_t | Bitmap advance for a character |
| `hdmxAdvanceForGlyphID:ppem:` | uint8_t | hdmx advance for a glyph ID |
| `hasHdmxForPPEM:` | BOOL | Whether hdmx has data for this ppem |
| `bitDepthForPPEM:` | uint8_t | 1 or 8 (0 if no strike) |
| `bitmapForCharacter:ppem:metrics:dataSize:` | const uint8_t* | Raw pixel data + metrics |
| `diagnosticInfoForPPEM:` | NSString | Debug info string |
| `usesNFNT` | BOOL | Whether using NFNT vs bloc/bdat |
| `fontPath` | NSString | File path |
