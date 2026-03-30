#import "BitmapFontRenderer.h"

#pragma mark - Internal Structures

typedef struct {
    uint32_t startChar;
    uint32_t endChar;
    uint32_t startGlyph;
} CmapGroup;

typedef struct {
    NSInteger ppem;
    int8_t ascender;
    int8_t descender;
    uint32_t offsetArrayStart;  // absolute offset into fontData for uint16 offset array
    uint32_t imageDataStart;    // absolute offset into fontData for bdat glyph data
    uint16_t firstGlyph;
    uint16_t lastGlyph;
} StrikeInfo;

typedef struct {
    uint8_t ppem;
    uint32_t widthsOffset;  // absolute offset into fontData for width array
} HdmxRecord;

// bigGlyphMetrics from bdat imageFormat 6
typedef struct {
    uint8_t height;
    uint8_t width;
    int8_t horiBearingX;
    int8_t horiBearingY;
    uint8_t horiAdvance;
    int8_t vertBearingX;
    int8_t vertBearingY;
    uint8_t vertAdvance;
} BigGlyphMetrics;

#pragma mark - Byte Reading Helpers

static uint16_t readU16(const uint8_t *p) {
    return (uint16_t)(p[0] << 8 | p[1]);
}

static uint32_t readU32(const uint8_t *p) {
    return (uint32_t)(p[0] << 24 | p[1] << 16 | p[2] << 8 | p[3]);
}

static int8_t readS8(const uint8_t *p) {
    return (int8_t)p[0];
}

#pragma mark - Implementation

@implementation BitmapFontRenderer {
    NSData *_fontData;
    const uint8_t *_bytes;
    NSUInteger _length;

    // cmap
    CmapGroup *_cmapGroups;
    uint32_t _cmapGroupCount;

    // bloc/bdat strikes
    StrikeInfo _strikes[16];
    NSInteger _strikeCount;

    // hdmx
    HdmxRecord _hdmxRecords[64];
    NSInteger _hdmxRecordCount;
    uint16_t _numGlyphs;

    // hmtx fallback
    uint32_t _hmtxOffset;
    uint16_t _numHMetrics;
    uint16_t _unitsPerEm;
}

- (void)dealloc {
    if (_cmapGroups) {
        free(_cmapGroups);
        _cmapGroups = NULL;
    }
}

- (instancetype)initWithFontPath:(NSString *)path {
    self = [super init];
    if (!self) return nil;

    NSData *fileData = [NSData dataWithContentsOfFile:path];
    if (!fileData || fileData.length < 12) return nil;

    _fontPath = [path copy];

    // Check if this is a raw TrueType/OpenType file or a .dfont (resource fork)
    const uint8_t *fileBytes = (const uint8_t *)fileData.bytes;
    uint32_t magic = readU32(fileBytes);
    // 0x00010000 = TrueType, 'true' = Apple TrueType, 'OTTO' = OpenType CFF
    if (magic == 0x00010000 || magic == 0x74727565 || magic == 0x4F54544F) {
        _fontData = fileData;
    } else {
        // Try to extract sfnt resource from .dfont resource fork
        _fontData = [self extractSfntFromDfont:fileData];
        if (!_fontData) return nil;
    }

    _bytes = (const uint8_t *)_fontData.bytes;
    _length = _fontData.length;

    if (![self parseFont]) return nil;

    return self;
}

/// Extract the sfnt TrueType resource data from a .dfont (data-fork resource file).
/// Returns nil if the file is not a valid .dfont or has no sfnt resource.
- (NSData *)extractSfntFromDfont:(NSData *)data {
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    NSUInteger length = data.length;
    if (length < 16) return nil;

    // Resource fork header: dataOffset(4), mapOffset(4), dataLength(4), mapLength(4)
    uint32_t dataOffset = readU32(bytes);
    uint32_t mapOffset = readU32(bytes + 4);

    if (dataOffset > length || mapOffset > length || mapOffset + 30 > length) return nil;

    // Resource map: typeListOffset at mapOffset+24
    uint16_t typeListOffset = readU16(bytes + mapOffset + 24);
    uint32_t typeListAbs = mapOffset + typeListOffset;
    if (typeListAbs + 2 > length) return nil;

    uint16_t numTypes = readU16(bytes + typeListAbs) + 1;

    for (uint16_t t = 0; t < numTypes; t++) {
        uint32_t typeEntryOff = typeListAbs + 2 + t * 8;
        if (typeEntryOff + 8 > length) break;

        uint32_t typeCode = readU32(bytes + typeEntryOff);
        uint16_t refListOffset = readU16(bytes + typeEntryOff + 6);
        uint32_t refListAbs = typeListAbs + refListOffset;

        if (typeCode == 'sfnt' && refListAbs + 12 <= length) {
            // Reference list entry: resID(2), nameOffset(2), attrs+dataOffset(4), handle(4)
            // Data offset is 3 bytes at refListAbs+5
            uint32_t resDataOff = ((uint32_t)bytes[refListAbs + 5] << 16) |
                                  ((uint32_t)bytes[refListAbs + 6] << 8) |
                                  (uint32_t)bytes[refListAbs + 7];
            uint32_t resAbsOff = dataOffset + resDataOff;
            if (resAbsOff + 4 > length) return nil;

            uint32_t sfntLength = readU32(bytes + resAbsOff);
            uint32_t sfntStart = resAbsOff + 4;
            if (sfntStart + sfntLength > length) return nil;

            return [NSData dataWithBytes:bytes + sfntStart length:sfntLength];
        }
    }

    return nil;
}

#pragma mark - Font Parsing

- (BOOL)parseFont {
    // Read offset table
    uint16_t numTables = readU16(_bytes + 4);

    // Locate tables we need
    uint32_t cmapOff = 0, cmapLen = 0;
    uint32_t blocOff = 0, blocLen = 0;
    uint32_t bdatOff = 0;
    uint32_t hdmxOff = 0, hdmxLen = 0;
    uint32_t hmtxOff = 0;
    uint32_t headOff = 0;
    uint32_t maxpOff = 0;
    uint32_t hheaOff = 0;

    for (uint16_t i = 0; i < numTables; i++) {
        uint32_t off = 12 + i * 16;
        if (off + 16 > _length) break;

        uint32_t tag = readU32(_bytes + off);
        uint32_t tOffset = readU32(_bytes + off + 8);
        uint32_t tLength = readU32(_bytes + off + 12);

        if (tag == 'cmap') { cmapOff = tOffset; cmapLen = tLength; }
        else if (tag == 'bloc') { blocOff = tOffset; blocLen = tLength; }
        else if (tag == 'bdat') { bdatOff = tOffset; }
        else if (tag == 'hdmx') { hdmxOff = tOffset; hdmxLen = tLength; }
        else if (tag == 'hmtx') { hmtxOff = tOffset; }
        else if (tag == 'head') { headOff = tOffset; }
        else if (tag == 'maxp') { maxpOff = tOffset; }
        else if (tag == 'hhea') { hheaOff = tOffset; }
    }

    if (!cmapOff || !blocOff || !bdatOff) return NO;

    // Parse head for unitsPerEm
    if (headOff && headOff + 54 <= _length) {
        _unitsPerEm = readU16(_bytes + headOff + 18);
    }
    if (_unitsPerEm == 0) _unitsPerEm = 2048;

    // Parse maxp for numGlyphs
    if (maxpOff && maxpOff + 6 <= _length) {
        _numGlyphs = readU16(_bytes + maxpOff + 4);
    }

    // Parse hhea for numOfLongHorMetrics
    if (hheaOff && hheaOff + 36 <= _length) {
        _numHMetrics = readU16(_bytes + hheaOff + 34);
    }
    _hmtxOffset = hmtxOff;

    [self parseCmap:cmapOff length:cmapLen];
    [self parseBloc:blocOff length:blocLen bdatOffset:bdatOff];
    if (hdmxOff) [self parseHdmx:hdmxOff length:hdmxLen];

    return (_cmapGroupCount > 0 && _strikeCount > 0);
}

- (void)parseCmap:(uint32_t)offset length:(uint32_t)length {
    if (offset + 4 > _length) return;

    uint16_t numSubtables = readU16(_bytes + offset + 2);

    // Find a format 12 subtable (preferred) or format 4
    uint32_t format12Off = 0;

    for (uint16_t i = 0; i < numSubtables; i++) {
        uint32_t recOff = offset + 4 + i * 8;
        if (recOff + 8 > _length) break;

        uint32_t subtableOffset = offset + readU32(_bytes + recOff + 4);
        if (subtableOffset + 2 > _length) continue;

        uint16_t format = readU16(_bytes + subtableOffset);
        if (format == 12) {
            format12Off = subtableOffset;
            break;
        }
    }

    if (format12Off && format12Off + 16 <= _length) {
        uint32_t nGroups = readU32(_bytes + format12Off + 12);
        if (nGroups > 0 && nGroups < 100000) {
            _cmapGroups = (CmapGroup *)malloc(nGroups * sizeof(CmapGroup));
            _cmapGroupCount = nGroups;

            for (uint32_t i = 0; i < nGroups; i++) {
                uint32_t gOff = format12Off + 16 + i * 12;
                if (gOff + 12 > _length) { _cmapGroupCount = i; break; }
                _cmapGroups[i].startChar = readU32(_bytes + gOff);
                _cmapGroups[i].endChar = readU32(_bytes + gOff + 4);
                _cmapGroups[i].startGlyph = readU32(_bytes + gOff + 8);
            }
        }
    }
}

- (void)parseBloc:(uint32_t)offset length:(uint32_t)length bdatOffset:(uint32_t)bdatOff {
    if (offset + 8 > _length) return;

    uint32_t numSizes = readU32(_bytes + offset + 4);
    _strikeCount = 0;

    for (uint32_t i = 0; i < numSizes && i < 16; i++) {
        uint32_t so = offset + 8 + i * 48;
        if (so + 48 > _length) break;

        uint32_t indexSubTableArrayOffset = readU32(_bytes + so);
        uint32_t numberOfIndexSubTables = readU32(_bytes + so + 8);

        uint8_t ppemX = _bytes[so + 44];

        int8_t ascender = readS8(_bytes + so + 16);
        int8_t descender = readS8(_bytes + so + 17);

        uint16_t firstGlyph = readU16(_bytes + so + 40);
        uint16_t lastGlyph = readU16(_bytes + so + 42);

        if (ppemX == 0 || numberOfIndexSubTables == 0) continue;

        // Read the indexSubTable header to get imageDataOffset
        uint32_t indexSubTableArrayAbs = offset + indexSubTableArrayOffset;
        if (indexSubTableArrayAbs + 8 > _length) continue;

        // First entry in indexSubTableArray: firstGlyph(2), lastGlyph(2), additionalOffset(4)
        uint32_t additionalOffset = readU32(_bytes + indexSubTableArrayAbs + 4);
        uint32_t indexSubTableAbs = indexSubTableArrayAbs + additionalOffset;
        if (indexSubTableAbs + 8 > _length) continue;

        uint16_t indexFormat = readU16(_bytes + indexSubTableAbs);
        uint16_t imageFormat = readU16(_bytes + indexSubTableAbs + 2);
        uint32_t imageDataOffset = readU32(_bytes + indexSubTableAbs + 4);

        // We support indexFormat 3 (16-bit offsets) with imageFormat 6 (bigGlyphMetrics + bitmap)
        if (indexFormat != 3 || imageFormat != 6) continue;

        // The offset array starts right after the 8-byte indexSubTable header
        uint32_t offsetArrayStart = indexSubTableAbs + 8;

        _strikes[_strikeCount].ppem = ppemX;
        _strikes[_strikeCount].ascender = ascender;
        _strikes[_strikeCount].descender = descender;
        _strikes[_strikeCount].offsetArrayStart = offsetArrayStart;
        _strikes[_strikeCount].imageDataStart = bdatOff + imageDataOffset;
        _strikes[_strikeCount].firstGlyph = firstGlyph;
        _strikes[_strikeCount].lastGlyph = lastGlyph;
        _strikeCount++;
    }
}

- (void)parseHdmx:(uint32_t)offset length:(uint32_t)length {
    if (offset + 8 > _length) return;

    uint16_t numRecords = readU16(_bytes + offset + 2);
    uint32_t sizeDeviceRecord = readU32(_bytes + offset + 4);

    _hdmxRecordCount = 0;
    for (uint16_t i = 0; i < numRecords && i < 64; i++) {
        uint32_t recOff = offset + 8 + (uint32_t)i * sizeDeviceRecord;
        if (recOff + 2 > _length) break;

        _hdmxRecords[_hdmxRecordCount].ppem = _bytes[recOff];
        _hdmxRecords[_hdmxRecordCount].widthsOffset = recOff + 2;
        _hdmxRecordCount++;
    }
}

#pragma mark - Glyph Lookup

- (uint32_t)glyphIDForCharacter:(uint32_t)codePoint {
    if (!_cmapGroups || _cmapGroupCount == 0) return 0;

    // Binary search
    uint32_t lo = 0, hi = _cmapGroupCount;
    while (lo < hi) {
        uint32_t mid = (lo + hi) / 2;
        if (codePoint < _cmapGroups[mid].startChar) {
            hi = mid;
        } else if (codePoint > _cmapGroups[mid].endChar) {
            lo = mid + 1;
        } else {
            return _cmapGroups[mid].startGlyph + (codePoint - _cmapGroups[mid].startChar);
        }
    }
    return 0; // .notdef
}

- (NSInteger)strikeIndexForPPEM:(NSInteger)ppem {
    for (NSInteger i = 0; i < _strikeCount; i++) {
        if (_strikes[i].ppem == ppem) return i;
    }
    return -1;
}

- (uint8_t)hdmxAdvanceForGlyph:(uint32_t)glyphID ppem:(NSInteger)ppem {
    for (NSInteger i = 0; i < _hdmxRecordCount; i++) {
        if (_hdmxRecords[i].ppem == ppem) {
            uint32_t off = _hdmxRecords[i].widthsOffset + glyphID;
            if (off < _length) return _bytes[off];
            return 0;
        }
    }
    return 0;
}

- (uint8_t)advanceForGlyph:(uint32_t)glyphID ppem:(NSInteger)ppem {
    // Try hdmx first
    uint8_t hdmxWidth = [self hdmxAdvanceForGlyph:glyphID ppem:ppem];
    if (hdmxWidth > 0) return hdmxWidth;

    // Fallback to hmtx
    if (_hmtxOffset && glyphID < _numHMetrics) {
        uint32_t off = _hmtxOffset + glyphID * 4;
        if (off + 2 <= _length) {
            uint16_t advanceWidth = readU16(_bytes + off);
            return (uint8_t)((advanceWidth * ppem + _unitsPerEm / 2) / _unitsPerEm);
        }
    }

    return 0;
}

- (const uint8_t *)bitmapForGlyph:(uint32_t)glyphID
                       strikeIndex:(NSInteger)si
                           metrics:(BigGlyphMetrics *)outMetrics
                          dataSize:(uint32_t *)outSize {
    if (si < 0 || si >= _strikeCount) return NULL;

    StrikeInfo *strike = &_strikes[si];
    if (glyphID < strike->firstGlyph || glyphID > strike->lastGlyph) return NULL;

    uint32_t idx = glyphID - strike->firstGlyph;
    uint32_t offArrPos = strike->offsetArrayStart + idx * 2;
    if (offArrPos + 4 > _length) return NULL;

    uint16_t glyphOff = readU16(_bytes + offArrPos);
    uint16_t nextOff = readU16(_bytes + offArrPos + 2);

    if (nextOff <= glyphOff) return NULL; // no bitmap for this glyph

    uint32_t dataStart = strike->imageDataStart + glyphOff;
    uint32_t size = nextOff - glyphOff;

    if (dataStart + size > _length || size < 8) return NULL;

    const uint8_t *p = _bytes + dataStart;
    outMetrics->height = p[0];
    outMetrics->width = p[1];
    outMetrics->horiBearingX = (int8_t)p[2];
    outMetrics->horiBearingY = (int8_t)p[3];
    outMetrics->horiAdvance = p[4];
    outMetrics->vertBearingX = (int8_t)p[5];
    outMetrics->vertBearingY = (int8_t)p[6];
    outMetrics->vertAdvance = p[7];

    if (outSize) *outSize = size - 8;
    return p + 8; // pointer to pixel data
}

#pragma mark - Public API

- (NSArray *)availableSizes {
    NSMutableArray *sizes = [NSMutableArray array];
    for (NSInteger i = 0; i < _strikeCount; i++) {
        [sizes addObject:@(_strikes[i].ppem)];
    }
    return sizes;
}

- (uint8_t)hdmxAdvanceForGlyphID:(uint16_t)glyphID ppem:(NSInteger)ppem {
    return [self hdmxAdvanceForGlyph:(uint32_t)glyphID ppem:ppem];
}

- (BOOL)hasHdmxForPPEM:(NSInteger)ppem {
    for (NSInteger i = 0; i < _hdmxRecordCount; i++) {
        if (_hdmxRecords[i].ppem == ppem) return YES;
    }
    return NO;
}

- (uint8_t)bdatAdvanceForCharacter:(unichar)ch ppem:(NSInteger)ppem {
    uint32_t glyphID = [self glyphIDForCharacter:(uint32_t)ch];
    if (glyphID == 0 && ch != 0) return 0;

    NSInteger si = [self strikeIndexForPPEM:ppem];
    if (si < 0 || _strikes[si].ppem != ppem) return 0;

    BigGlyphMetrics metrics;
    uint32_t dataSize;
    const uint8_t *data = [self bitmapForGlyph:glyphID strikeIndex:si
                                       metrics:&metrics dataSize:&dataSize];
    if (!data) return 0;
    return metrics.horiAdvance;
}

- (NSInteger)nearestPPEM:(NSInteger)requestedPPEM {
    if (_strikeCount == 0) return 0;

    NSInteger best = _strikes[0].ppem;
    NSInteger bestDist = labs(requestedPPEM - best);

    for (NSInteger i = 1; i < _strikeCount; i++) {
        NSInteger dist = labs(requestedPPEM - _strikes[i].ppem);
        if (dist < bestDist) {
            best = _strikes[i].ppem;
            bestDist = dist;
        }
    }
    return best;
}

- (void)getMetricsForPPEM:(NSInteger)ppem
                 ascender:(CGFloat *)outAscender
                descender:(CGFloat *)outDescender {
    NSInteger si = [self strikeIndexForPPEM:ppem];
    if (si >= 0) {
        if (outAscender) *outAscender = _strikes[si].ascender;
        if (outDescender) *outDescender = _strikes[si].descender;
    } else {
        if (outAscender) *outAscender = ppem;
        if (outDescender) *outDescender = -(ppem / 4);
    }
}

- (NSSize)measureString:(NSString *)string
                   ppem:(NSInteger)ppem
               maxWidth:(CGFloat)maxWidth
              kernExtra:(CGFloat)kernExtra {
    NSInteger si = [self strikeIndexForPPEM:ppem];
    if (si < 0) return NSMakeSize(0, 0);

    CGFloat ascender = _strikes[si].ascender;
    CGFloat descender = _strikes[si].descender;
    CGFloat lineHeight = ascender - descender;

    CGFloat penX = 0;
    CGFloat maxLineWidth = 0;
    NSInteger numLines = 1;
    NSUInteger len = string.length;

    for (NSUInteger i = 0; i < len; i++) {
        unichar ch = [string characterAtIndex:i];

        if (ch == '\n' || ch == '\r') {
            if (penX > maxLineWidth) maxLineWidth = penX;
            penX = 0;
            numLines++;
            // Skip \r\n pair
            if (ch == '\r' && i + 1 < len && [string characterAtIndex:i + 1] == '\n') i++;
            continue;
        }

        uint32_t glyphID = [self glyphIDForCharacter:ch];
        CGFloat advance = [self advanceForGlyph:glyphID ppem:ppem] + kernExtra;

        // Word wrap: if this character would exceed maxWidth, wrap
        if (maxWidth > 0 && penX + advance > maxWidth && penX > 0) {
            if (penX > maxLineWidth) maxLineWidth = penX;
            penX = 0;
            numLines++;
        }

        penX += advance;
    }

    if (penX > maxLineWidth) maxLineWidth = penX;

    return NSMakeSize(ceil(maxLineWidth), ceil(numLines * lineHeight));
}

- (CGFloat)renderString:(NSString *)string
                atPoint:(CGPoint)origin
                   ppem:(NSInteger)ppem
               maxWidth:(CGFloat)maxWidth
            intoContext:(CGContextRef)ctx
             foreground:(CGColorRef)fgColor
              kernExtra:(CGFloat)kernExtra {
    NSInteger si = [self strikeIndexForPPEM:ppem];
    if (si < 0) return 0;

    CGFloat ascender = _strikes[si].ascender;
    CGFloat descender = _strikes[si].descender;
    CGFloat lineHeight = ascender - descender;

    // Set foreground fill color on the context
    CGContextSetFillColorWithColor(ctx, fgColor);

    CGFloat penX = origin.x;
    CGFloat penY = origin.y;
    CGFloat maxPenX = 0;
    NSUInteger len = string.length;

    for (NSUInteger i = 0; i < len; i++) {
        unichar ch = [string characterAtIndex:i];

        if (ch == '\n' || ch == '\r') {
            if (penX > maxPenX) maxPenX = penX;
            penX = origin.x;
            penY += lineHeight;
            if (ch == '\r' && i + 1 < len && [string characterAtIndex:i + 1] == '\n') i++;
            continue;
        }

        uint32_t glyphID = [self glyphIDForCharacter:ch];
        CGFloat advance = [self advanceForGlyph:glyphID ppem:ppem] + kernExtra;

        // Word wrap
        if (maxWidth > 0 && penX - origin.x + advance > maxWidth && penX > origin.x) {
            if (penX > maxPenX) maxPenX = penX;
            penX = origin.x;
            penY += lineHeight;
        }

        // Get bitmap data
        BigGlyphMetrics metrics;
        uint32_t pixelDataSize;
        const uint8_t *pixelData = [self bitmapForGlyph:glyphID strikeIndex:si
                                                metrics:&metrics dataSize:&pixelDataSize];

        if (pixelData && metrics.width > 0 && metrics.height > 0) {
            // Position: pen + bearing, with ascender offset
            NSInteger drawX = (NSInteger)(penX + metrics.horiBearingX);
            NSInteger drawY = (NSInteger)(penY + ascender - metrics.horiBearingY);

            NSInteger rowStride = (metrics.width + 7) / 8;

            // Blit 1-bit pixels using CGContextFillRect (goes through CTM)
            for (NSInteger row = 0; row < metrics.height; row++) {
                const uint8_t *rowData = pixelData + row * rowStride;
                for (NSInteger col = 0; col < metrics.width; col++) {
                    uint8_t byte = rowData[col / 8];
                    uint8_t bit = (byte >> (7 - (col % 8))) & 1;
                    if (bit) {
                        CGContextFillRect(ctx, CGRectMake(drawX + col, drawY + row, 1, 1));
                    }
                }
            }
        }

        penX += advance;
    }

    if (penX > maxPenX) maxPenX = penX;
    return maxPenX - origin.x;
}

@end
