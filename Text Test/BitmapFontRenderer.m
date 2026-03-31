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
    uint32_t indexSubTableArrayOffset; // absolute offset to indexSubTableArray
    uint32_t numberOfIndexSubTables;   // number of subtable entries
    uint32_t bdatBaseOffset;           // base offset of bdat table
    uint16_t firstGlyph;
    uint16_t lastGlyph;
    uint8_t bitDepth;  // 1 = monochrome, 8 = grayscale
} StrikeInfo;

typedef struct {
    uint8_t ppem;
    uint32_t widthsOffset;  // absolute offset into fontData for width array
} HdmxRecord;

typedef struct {
    NSInteger ppem;
    uint16_t firstChar;
    uint16_t lastChar;
    uint16_t rectHeight;
    uint16_t rowWords;
    int16_t ascent;
    int16_t descent;
    int16_t leading;
    uint32_t bitmapStart;      // byte offset within NFNT resource
    uint32_t locTableStart;    // byte offset within NFNT resource
    uint32_t widOffTableStart; // byte offset within NFNT resource
} NFNTStrike;

// BigGlyphMetrics is declared in BitmapFontRenderer.h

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

    // NFNT fallback (for .dfont files without bloc/bdat in sfnt)
    BOOL _useNFNT;
    NSMutableArray *_nfntDataArray;       // array of NSData (one per NFNT resource)
    const uint8_t *_nfntBytePtrs[32];     // cached byte pointers into _nfntDataArray
    NFNTStrike _nfntStrikes[32];
    NSInteger _nfntStrikeCount;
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
        _bytes = (const uint8_t *)_fontData.bytes;
        _length = _fontData.length;
        if (![self parseFont]) return nil;
    } else {
        // Try to extract sfnt resource from .dfont resource fork
        _fontData = [self extractSfntFromDfont:fileData];
        if (_fontData) {
            _bytes = (const uint8_t *)_fontData.bytes;
            _length = _fontData.length;
        }
        BOOL sfntOK = _fontData && [self parseFont];
        if (!sfntOK) {
            // sfnt doesn't have bloc/bdat — try NFNT resources from .dfont
            if ([self parseNFNTFromDfont:fileData]) {
                _useNFNT = YES;
            } else {
                return nil;
            }
        }
    }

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

/// Parse ALL NFNT resources from a .dfont for bitmap rendering.
/// Called when the sfnt resource doesn't contain bloc/bdat tables.
/// Uses the FOND resource's Font Association Table to identify Regular-style (style=0)
/// NFNT resources, filtering out Bold/Italic/etc. variants.
- (BOOL)parseNFNTFromDfont:(NSData *)data {
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    NSUInteger length = data.length;
    if (length < 16) return NO;

    uint32_t dataOffset = readU32(bytes);
    uint32_t mapOffset = readU32(bytes + 4);

    if (dataOffset > length || mapOffset > length || mapOffset + 30 > length) return NO;

    uint16_t typeListOffset = readU16(bytes + mapOffset + 24);
    uint32_t typeListAbs = mapOffset + typeListOffset;
    if (typeListAbs + 2 > length) return NO;

    uint16_t numTypes = readU16(bytes + typeListAbs) + 1;

    // First pass: find FOND resource and build resID→pointSize mapping for Regular style.
    // FOND Font Association Table: offset 52 = count-1, offset 54+ = entries (6 bytes each:
    // pointSize(2), styleCode(2), fontResID(2)). styleCode 0 = Regular.
    // We use the FOND's explicit pointSize instead of deriving ppem from resID,
    // because modern .dfont files don't follow the classic resID = fontID*128+size convention.
    NSMutableDictionary *fondResIDtoPPEM = nil;  // @(resID) → @(pointSize)

    for (uint16_t t = 0; t < numTypes; t++) {
        uint32_t typeEntryOff = typeListAbs + 2 + t * 8;
        if (typeEntryOff + 8 > length) break;

        uint32_t typeCode = readU32(bytes + typeEntryOff);
        if (typeCode != 'FOND') continue;

        uint16_t numResMinusOne = readU16(bytes + typeEntryOff + 4);
        uint16_t refListOffset = readU16(bytes + typeEntryOff + 6);
        uint32_t refListAbs = typeListAbs + refListOffset;

        // Use the first FOND resource
        if (numResMinusOne + 1 > 0 && refListAbs + 12 <= length) {
            uint32_t resDataOff = ((uint32_t)bytes[refListAbs + 5] << 16) |
                                  ((uint32_t)bytes[refListAbs + 6] << 8) |
                                  (uint32_t)bytes[refListAbs + 7];
            uint32_t resAbsOff = dataOffset + resDataOff;
            if (resAbsOff + 4 <= length) {
                uint32_t resLength = readU32(bytes + resAbsOff);
                uint32_t fondStart = resAbsOff + 4;
                if (fondStart + 54 <= length && resLength >= 54) {
                    const uint8_t *fond = bytes + fondStart;
                    uint16_t numAssoc = readU16(fond + 52) + 1;
                    fondResIDtoPPEM = [NSMutableDictionary dictionary];
                    for (uint16_t a = 0; a < numAssoc; a++) {
                        uint32_t entryOff = 54 + a * 6;
                        if (entryOff + 6 > resLength) break;
                        uint16_t pointSize = readU16(fond + entryOff);
                        uint16_t styleCode = readU16(fond + entryOff + 2);
                        uint16_t fontResID = readU16(fond + entryOff + 4);
                        if (styleCode == 0 && pointSize > 0) {
                            [fondResIDtoPPEM setObject:@(pointSize) forKey:@(fontResID)];
                        }
                    }
                }
            }
        }
        break; // only need the first FOND
    }

    // Second pass: collect NFNT/FONT resources, filtered by FOND Regular-style resIDs
    _nfntDataArray = [NSMutableArray array];
    _nfntStrikeCount = 0;

    for (uint16_t t = 0; t < numTypes; t++) {
        uint32_t typeEntryOff = typeListAbs + 2 + t * 8;
        if (typeEntryOff + 8 > length) break;

        uint32_t typeCode = readU32(bytes + typeEntryOff);
        uint16_t numResMinusOne = readU16(bytes + typeEntryOff + 4);
        uint16_t refListOffset = readU16(bytes + typeEntryOff + 6);
        uint16_t numResources = numResMinusOne + 1;
        uint32_t refListAbs = typeListAbs + refListOffset;

        if (typeCode != 'NFNT' && typeCode != 'FONT') continue;

        for (uint16_t r = 0; r < numResources; r++) {
            if (_nfntStrikeCount >= 32) break;

            uint32_t refOff = refListAbs + r * 12;
            if (refOff + 12 > length) break;

            uint16_t resID = readU16(bytes + refOff);

            // Filter and get ppem from FOND if available
            NSInteger resPPEM = 0;
            if (fondResIDtoPPEM) {
                NSNumber *ppemNum = [fondResIDtoPPEM objectForKey:@(resID)];
                if (!ppemNum) continue;  // not a Regular-style resource
                resPPEM = ppemNum.integerValue;
            }

            uint32_t resDataOff = ((uint32_t)bytes[refOff + 5] << 16) |
                                  ((uint32_t)bytes[refOff + 6] << 8) |
                                  (uint32_t)bytes[refOff + 7];

            uint32_t resAbsOff = dataOffset + resDataOff;
            if (resAbsOff + 4 > length) continue;
            uint32_t resLength = readU32(bytes + resAbsOff);
            uint32_t nfntStart = resAbsOff + 4;
            if (nfntStart + 26 > length || resLength < 26) continue;

            const uint8_t *nfnt = bytes + nfntStart;

            // NFNT header
            uint16_t firstChar = readU16(nfnt + 2);
            uint16_t lastChar = readU16(nfnt + 4);
            uint16_t fRectHeight = readU16(nfnt + 14);
            uint16_t oWTLoc = readU16(nfnt + 16);  // word offset to width/offset table
            uint16_t ascent = readU16(nfnt + 18);
            uint16_t descent = readU16(nfnt + 20);
            uint16_t leading = readU16(nfnt + 22);
            uint16_t rowWords = readU16(nfnt + 24);

            // Use FOND pointSize if available, otherwise derive from NFNT header
            if (resPPEM == 0) {
                resPPEM = (int16_t)ascent + (int16_t)descent;
            }

            // Validate structure
            uint32_t bitmapSize = (uint32_t)rowWords * 2 * fRectHeight;
            uint32_t numChars = lastChar - firstChar + 2; // +1 for range, +1 for missing char
            uint32_t locTableStart = 26 + bitmapSize;
            uint32_t locTableSize = (numChars + 1) * 2; // n+1 fence posts
            // oWTLoc is a word offset FROM ITSELF (the owTLoc field at byte 16)
            // per "Inside Macintosh: Text". Byte offset = 16 + oWTLoc * 2.
            uint32_t widOffTableByteOff = 16 + (uint32_t)oWTLoc * 2;

            if (locTableStart + locTableSize > resLength) continue;
            if (widOffTableByteOff + numChars * 2 > resLength) continue;

            // Store this NFNT resource
            NSData *resData = [NSData dataWithBytes:nfnt length:resLength];
            [_nfntDataArray addObject:resData];

            NSInteger idx = _nfntStrikeCount;
            _nfntBytePtrs[idx] = (const uint8_t *)resData.bytes;
            _nfntStrikes[idx].ppem = resPPEM;
            _nfntStrikes[idx].firstChar = firstChar;
            _nfntStrikes[idx].lastChar = lastChar;
            _nfntStrikes[idx].rectHeight = fRectHeight;
            _nfntStrikes[idx].rowWords = rowWords;
            _nfntStrikes[idx].ascent = (int16_t)ascent;
            _nfntStrikes[idx].descent = (int16_t)descent;
            _nfntStrikes[idx].leading = (int16_t)leading;
            _nfntStrikes[idx].bitmapStart = 26;
            _nfntStrikes[idx].locTableStart = locTableStart;
            _nfntStrikes[idx].widOffTableStart = widOffTableByteOff;
            _nfntStrikeCount++;
        }
    }

    return _nfntStrikeCount > 0;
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
    uint32_t format4Off = 0;

    for (uint16_t i = 0; i < numSubtables; i++) {
        uint32_t recOff = offset + 4 + i * 8;
        if (recOff + 8 > _length) break;

        uint32_t subtableOffset = offset + readU32(_bytes + recOff + 4);
        if (subtableOffset + 2 > _length) continue;

        uint16_t format = readU16(_bytes + subtableOffset);
        if (format == 12) {
            format12Off = subtableOffset;
            break; // preferred, stop looking
        } else if (format == 4 && format4Off == 0) {
            format4Off = subtableOffset;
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
    } else if (format4Off) {
        [self parseCmapFormat4:format4Off];
    }
}

- (void)parseCmapFormat4:(uint32_t)offset {
    if (offset + 14 > _length) return;

    uint16_t segCount = readU16(_bytes + offset + 6) / 2;
    if (segCount == 0 || segCount > 10000) return;

    uint32_t endCodesOff = offset + 14;
    uint32_t startCodesOff = endCodesOff + segCount * 2 + 2; // +2 for reservedPad
    uint32_t idDeltaOff = startCodesOff + segCount * 2;
    uint32_t idRangeOff = idDeltaOff + segCount * 2;

    if (idRangeOff + segCount * 2 > _length) return;

    // First pass: count how many CmapGroup entries we need.
    // Each contiguous range of characters sharing a delta becomes one group.
    // For simplicity, create one group per character (at most ~65K).
    uint32_t totalChars = 0;
    for (uint16_t seg = 0; seg < segCount; seg++) {
        uint16_t startCode = readU16(_bytes + startCodesOff + seg * 2);
        uint16_t endCode = readU16(_bytes + endCodesOff + seg * 2);
        if (startCode == 0xFFFF) break;
        totalChars += (endCode - startCode + 1);
    }
    if (totalChars == 0 || totalChars > 100000) return;

    _cmapGroups = (CmapGroup *)malloc(totalChars * sizeof(CmapGroup));
    _cmapGroupCount = 0;

    for (uint16_t seg = 0; seg < segCount; seg++) {
        uint16_t endCode = readU16(_bytes + endCodesOff + seg * 2);
        uint16_t startCode = readU16(_bytes + startCodesOff + seg * 2);
        int16_t idDelta = (int16_t)readU16(_bytes + idDeltaOff + seg * 2);
        uint16_t idRangeOffset = readU16(_bytes + idRangeOff + seg * 2);

        if (startCode == 0xFFFF) break;

        for (uint32_t c = startCode; c <= endCode; c++) {
            uint32_t glyphID;
            if (idRangeOffset == 0) {
                glyphID = (uint32_t)((int32_t)c + idDelta) & 0xFFFF;
            } else {
                uint32_t glyphIdxOff = idRangeOff + seg * 2 + idRangeOffset + (c - startCode) * 2;
                if (glyphIdxOff + 2 > _length) continue;
                glyphID = readU16(_bytes + glyphIdxOff);
                if (glyphID != 0) {
                    glyphID = (uint32_t)((int32_t)glyphID + idDelta) & 0xFFFF;
                }
            }

            if (glyphID != 0 && _cmapGroupCount < totalChars) {
                _cmapGroups[_cmapGroupCount].startChar = c;
                _cmapGroups[_cmapGroupCount].endChar = c;
                _cmapGroups[_cmapGroupCount].startGlyph = glyphID;
                _cmapGroupCount++;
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

        uint32_t indexSubTableArrayAbs = offset + indexSubTableArrayOffset;
        if (indexSubTableArrayAbs > _length) continue;

        // Store array offset and count — subtables are searched at lookup time
        _strikes[_strikeCount].ppem = ppemX;
        _strikes[_strikeCount].ascender = ascender;
        _strikes[_strikeCount].descender = descender;
        _strikes[_strikeCount].indexSubTableArrayOffset = indexSubTableArrayAbs;
        _strikes[_strikeCount].numberOfIndexSubTables = numberOfIndexSubTables;
        _strikes[_strikeCount].bdatBaseOffset = bdatOff;
        _strikes[_strikeCount].firstGlyph = firstGlyph;
        _strikes[_strikeCount].lastGlyph = lastGlyph;
        uint8_t bitDepth = (so + 46 < _length) ? _bytes[so + 46] : 1;
        _strikes[_strikeCount].bitDepth = (bitDepth == 0) ? 1 : bitDepth;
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

- (NSInteger)nfntStrikeIndexForPPEM:(NSInteger)ppem {
    for (NSInteger i = 0; i < _nfntStrikeCount; i++) {
        if (_nfntStrikes[i].ppem == ppem) return i;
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
    // Try bdat first — matches the actual bitmap glyph metrics
    NSInteger si = [self strikeIndexForPPEM:ppem];
    if (si >= 0) {
        BigGlyphMetrics metrics;
        uint32_t dataSize;
        const uint8_t *data = [self bitmapForGlyph:glyphID strikeIndex:si
                                           metrics:&metrics dataSize:&dataSize];
        if (data && metrics.horiAdvance > 0) return metrics.horiAdvance;
    }

    // Fallback: hdmx
    uint8_t hdmxWidth = [self hdmxAdvanceForGlyph:glyphID ppem:ppem];
    if (hdmxWidth > 0) return hdmxWidth;

    // Fallback: hmtx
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

    // Search through indexSubTables to find the one covering this glyph
    for (uint32_t t = 0; t < strike->numberOfIndexSubTables; t++) {
        uint32_t entryOff = strike->indexSubTableArrayOffset + t * 8;
        if (entryOff + 8 > _length) break;

        uint16_t subFirstGlyph = readU16(_bytes + entryOff);
        uint16_t subLastGlyph = readU16(_bytes + entryOff + 2);
        uint32_t additionalOffset = readU32(_bytes + entryOff + 4);

        if (glyphID < subFirstGlyph || glyphID > subLastGlyph) continue;

        uint32_t indexSubTableAbs = strike->indexSubTableArrayOffset + additionalOffset;
        if (indexSubTableAbs + 8 > _length) return NULL;

        uint16_t indexFormat = readU16(_bytes + indexSubTableAbs);
        uint16_t imageFormat = readU16(_bytes + indexSubTableAbs + 2);
        uint32_t imageDataOffset = readU32(_bytes + indexSubTableAbs + 4);

        // Support indexFormat 3 (short offsets) with imageFormat 6 (bigGlyphMetrics + bitmap)
        if (indexFormat != 3 || imageFormat != 6) return NULL;

        uint32_t offsetArrayStart = indexSubTableAbs + 8;
        uint32_t idx = glyphID - subFirstGlyph;
        uint32_t offArrPos = offsetArrayStart + idx * 2;
        if (offArrPos + 4 > _length) return NULL;

        uint16_t glyphOff = readU16(_bytes + offArrPos);
        uint16_t nextOff = readU16(_bytes + offArrPos + 2);

        if (nextOff <= glyphOff) return NULL; // no bitmap for this glyph

        uint32_t dataStart = strike->bdatBaseOffset + imageDataOffset + glyphOff;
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

    return NULL;
}

#pragma mark - Public API

- (NSArray *)availableSizes {
    NSMutableArray *sizes = [NSMutableArray array];
    if (_useNFNT) {
        for (NSInteger i = 0; i < _nfntStrikeCount; i++) {
            [sizes addObject:@(_nfntStrikes[i].ppem)];
        }
    } else {
        for (NSInteger i = 0; i < _strikeCount; i++) {
            [sizes addObject:@(_strikes[i].ppem)];
        }
    }
    return sizes;
}

- (BOOL)usesNFNT {
    return _useNFNT;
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
    if (_useNFNT) {
        NSInteger ni = [self nfntStrikeIndexForPPEM:ppem];
        if (ni < 0) return 0;
        return [self nfntAdvanceForChar:ch strikeIndex:ni];
    }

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
    if (_useNFNT) {
        if (_nfntStrikeCount == 0) return 0;
        NSInteger best = _nfntStrikes[0].ppem;
        NSInteger bestDist = labs(requestedPPEM - best);
        for (NSInteger i = 1; i < _nfntStrikeCount; i++) {
            NSInteger dist = labs(requestedPPEM - _nfntStrikes[i].ppem);
            if (dist < bestDist) {
                best = _nfntStrikes[i].ppem;
                bestDist = dist;
            }
        }
        return best;
    }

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
    if (_useNFNT) {
        NSInteger ni = [self nfntStrikeIndexForPPEM:ppem];
        if (ni >= 0) {
            if (outAscender) *outAscender = _nfntStrikes[ni].ascent;
            if (outDescender) *outDescender = -_nfntStrikes[ni].descent;
        } else {
            if (outAscender) *outAscender = ppem;
            if (outDescender) *outDescender = -(ppem / 4);
        }
        return;
    }
    NSInteger si = [self strikeIndexForPPEM:ppem];
    if (si >= 0) {
        if (outAscender) *outAscender = _strikes[si].ascender;
        if (outDescender) *outDescender = _strikes[si].descender;
    } else {
        if (outAscender) *outAscender = ppem;
        if (outDescender) *outDescender = -(ppem / 4);
    }
}

- (uint8_t)nfntAdvanceForChar:(unichar)ch strikeIndex:(NSInteger)ni {
    NFNTStrike *s = &_nfntStrikes[ni];
    const uint8_t *nfntBytes = _nfntBytePtrs[ni];
    uint32_t index;
    if (ch >= s->firstChar && ch <= s->lastChar) {
        index = ch - s->firstChar;
    } else {
        index = s->lastChar - s->firstChar + 1; // missing character glyph
    }
    uint32_t woOff = s->widOffTableStart + index * 2;
    uint8_t offset = nfntBytes[woOff];
    uint8_t width = nfntBytes[woOff + 1];
    if (offset == 0xFF && width == 0xFF) return 0; // undefined character
    return width;
}

- (NSSize)measureString:(NSString *)string
                   ppem:(NSInteger)ppem
               maxWidth:(CGFloat)maxWidth
              kernExtra:(CGFloat)kernExtra {
    CGFloat ascender, descender;
    NSInteger nfntIdx = -1;
    if (_useNFNT) {
        nfntIdx = [self nfntStrikeIndexForPPEM:ppem];
        if (nfntIdx < 0) return NSMakeSize(0, 0);
        ascender = _nfntStrikes[nfntIdx].ascent;
        descender = _nfntStrikes[nfntIdx].descent;
    } else {
        NSInteger si = [self strikeIndexForPPEM:ppem];
        if (si < 0) return NSMakeSize(0, 0);
        ascender = _strikes[si].ascender;
        descender = _strikes[si].descender;
    }
    CGFloat lineHeight = ascender + descender;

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
            if (ch == '\r' && i + 1 < len && [string characterAtIndex:i + 1] == '\n') i++;
            continue;
        }

        CGFloat advance;
        if (_useNFNT) {
            advance = [self nfntAdvanceForChar:ch strikeIndex:nfntIdx] + kernExtra;
        } else {
            uint32_t glyphID = [self glyphIDForCharacter:ch];
            advance = [self advanceForGlyph:glyphID ppem:ppem] + kernExtra;
        }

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
    if (_useNFNT) {
        return [self renderNFNTString:string atPoint:origin ppem:ppem
                             maxWidth:maxWidth intoContext:ctx foreground:fgColor
                            kernExtra:kernExtra];
    }

    NSInteger si = [self strikeIndexForPPEM:ppem];
    if (si < 0) return 0;

    CGFloat ascender = _strikes[si].ascender;
    CGFloat descender = _strikes[si].descender;
    CGFloat lineHeight = ascender - descender;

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

        if (maxWidth > 0 && penX - origin.x + advance > maxWidth && penX > origin.x) {
            if (penX > maxPenX) maxPenX = penX;
            penX = origin.x;
            penY += lineHeight;
        }

        BigGlyphMetrics metrics;
        uint32_t pixelDataSize;
        const uint8_t *pixelData = [self bitmapForGlyph:glyphID strikeIndex:si
                                                metrics:&metrics dataSize:&pixelDataSize];

        if (pixelData && metrics.width > 0 && metrics.height > 0) {
            NSInteger drawX = (NSInteger)(penX + metrics.horiBearingX);
            NSInteger drawY = (NSInteger)(penY + ascender - metrics.horiBearingY);

            if (_strikes[si].bitDepth == 8) {
                // Grayscale: each byte is an 8-bit alpha value
                for (NSInteger row = 0; row < metrics.height; row++) {
                    const uint8_t *rowData = pixelData + row * metrics.width;
                    for (NSInteger col = 0; col < metrics.width; col++) {
                        uint8_t alpha = rowData[col];
                        if (alpha > 0) {
                            CGContextSetAlpha(ctx, alpha / 255.0);
                            CGContextFillRect(ctx, CGRectMake(drawX + col, drawY + row, 1, 1));
                        }
                    }
                }
                CGContextSetAlpha(ctx, 1.0);
            } else {
                // Monochrome: bit-packed, MSB-first
                NSInteger rowStride = (metrics.width + 7) / 8;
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
        }

        penX += advance;
    }

    if (penX > maxPenX) maxPenX = penX;
    return maxPenX - origin.x;
}

/// Render text using NFNT bitmap data from .dfont resource.
- (CGFloat)renderNFNTString:(NSString *)string
                    atPoint:(CGPoint)origin
                       ppem:(NSInteger)ppem
                   maxWidth:(CGFloat)maxWidth
                intoContext:(CGContextRef)ctx
                 foreground:(CGColorRef)fgColor
                  kernExtra:(CGFloat)kernExtra {
    NSInteger ni = [self nfntStrikeIndexForPPEM:ppem];
    if (ni < 0) return 0;

    NFNTStrike *s = &_nfntStrikes[ni];
    const uint8_t *nfntBytes = _nfntBytePtrs[ni];
    CGFloat lineHeight = s->ascent + s->descent;
    uint32_t rowBytes = s->rowWords * 2;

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

        // Look up character index
        uint32_t index;
        if (ch >= s->firstChar && ch <= s->lastChar) {
            index = ch - s->firstChar;
        } else {
            index = s->lastChar - s->firstChar + 1; // missing char
        }

        // Width/offset table: byte 0 = bitmap x offset, byte 1 = advance width
        uint32_t woOff = s->widOffTableStart + index * 2;
        uint8_t charOffset = nfntBytes[woOff];
        uint8_t charWidth = nfntBytes[woOff + 1];
        if (charOffset == 0xFF && charWidth == 0xFF) {
            // Undefined character — skip
            continue;
        }

        CGFloat advance = charWidth + kernExtra;

        // Word wrap
        if (maxWidth > 0 && penX - origin.x + advance > maxWidth && penX > origin.x) {
            if (penX > maxPenX) maxPenX = penX;
            penX = origin.x;
            penY += lineHeight;
        }

        // Location table: pixel column in the bitmap where this char starts/ends
        uint32_t locOff = s->locTableStart + index * 2;
        uint16_t locStart = readU16(nfntBytes + locOff);
        uint16_t locEnd = readU16(nfntBytes + locOff + 2);
        uint16_t glyphPixelWidth = locEnd - locStart;

        if (glyphPixelWidth > 0 && s->rectHeight > 0) {
            // Draw position: pen + charOffset for x, pen for y (top of glyph rect)
            NSInteger drawX = (NSInteger)penX + (int8_t)charOffset;
            NSInteger drawY = (NSInteger)(penY);

            // Blit pixels from the NFNT bitmap strike
            for (NSInteger row = 0; row < s->rectHeight; row++) {
                for (uint16_t col = 0; col < glyphPixelWidth; col++) {
                    uint16_t bitmapCol = locStart + col;
                    uint32_t byteOff = s->bitmapStart + (uint32_t)row * rowBytes + bitmapCol / 8;
                    uint8_t bit = (nfntBytes[byteOff] >> (7 - (bitmapCol % 8))) & 1;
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

- (uint8_t)bitDepthForPPEM:(NSInteger)ppem {
    for (NSInteger i = 0; i < _strikeCount; i++) {
        if (_strikes[i].ppem == ppem) return _strikes[i].bitDepth;
    }
    return 0;
}

- (const uint8_t *)bitmapForCharacter:(unichar)ch
                                 ppem:(NSInteger)ppem
                              metrics:(BigGlyphMetrics *)outMetrics
                             dataSize:(uint32_t *)outSize {
    if (_useNFNT) return NULL; // NFNT doesn't use BigGlyphMetrics

    uint32_t glyphID = [self glyphIDForCharacter:(uint32_t)ch];
    if (glyphID == 0 && ch != 0) return NULL;

    NSInteger si = [self strikeIndexForPPEM:ppem];
    if (si < 0) return NULL;

    return [self bitmapForGlyph:glyphID strikeIndex:si metrics:outMetrics dataSize:outSize];
}

- (NSString *)diagnosticInfoForPPEM:(NSInteger)ppem {
    NSMutableString *info = [NSMutableString string];
    if (_useNFNT) {
        [info appendFormat:@"NFNT: %ld sizes [", (long)_nfntStrikeCount];
        for (NSInteger i = 0; i < _nfntStrikeCount; i++) {
            if (i > 0) [info appendString:@","];
            [info appendFormat:@"%ld", (long)_nfntStrikes[i].ppem];
        }
        [info appendString:@"]"];
        NSInteger ni = [self nfntStrikeIndexForPPEM:ppem];
        if (ni >= 0) {
            NFNTStrike *s = &_nfntStrikes[ni];
            const uint8_t *nb = _nfntBytePtrs[ni];
            [info appendFormat:@" ppem=%ld fc=%d lc=%d h=%d rw=%d",
             (long)s->ppem, s->firstChar, s->lastChar,
             s->rectHeight, s->rowWords];
            // Show space (32) and 'T' (84) width/offset entries
            if (32 >= s->firstChar && 32 <= s->lastChar) {
                uint32_t idx = 32 - s->firstChar;
                uint32_t wo = s->widOffTableStart + idx * 2;
                [info appendFormat:@" sp=%d/%d", nb[wo], nb[wo+1]];
            } else {
                [info appendString:@" sp=OOR"];
            }
            if (84 >= s->firstChar && 84 <= s->lastChar) {
                uint32_t idx = 84 - s->firstChar;
                uint32_t wo = s->widOffTableStart + idx * 2;
                uint32_t lo = s->locTableStart + idx * 2;
                uint16_t ls = readU16(nb + lo);
                uint16_t le = readU16(nb + lo + 2);
                [info appendFormat:@" T=%d/%d loc=%d-%d", nb[wo], nb[wo+1], ls, le];
            }
            // Show calculated vs expected widOff table start
            uint32_t numChars = s->lastChar - s->firstChar + 2;
            uint32_t expectedWO = s->locTableStart + (numChars + 1) * 2;
            [info appendFormat:@"\nWO=%d exp=%d loc=%d ft=0x%04X",
             s->widOffTableStart, expectedWO, s->locTableStart,
             readU16(nb)];  // fontType
        } else {
            [info appendFormat:@" NO MATCH for ppem=%ld", (long)ppem];
        }
    } else {
        [info appendFormat:@"bloc/bdat: %ld strikes [", (long)_strikeCount];
        for (NSInteger i = 0; i < _strikeCount; i++) {
            if (i > 0) [info appendString:@","];
            [info appendFormat:@"%ld(%dbit)", (long)_strikes[i].ppem, _strikes[i].bitDepth];
        }
        [info appendString:@"]"];
    }
    return info;
}

@end
