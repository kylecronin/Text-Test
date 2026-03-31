# Font File Patching

## Overview

Charcoal.ttf is a standard TrueType font extracted from Mac OS 9. We patch it with additional `bloc` and `bdat` tables containing pre-rendered grayscale bitmap strikes. This is done via a Python script that:

1. Renders glyphs using FreeType with the OS9 algorithm
2. Builds binary `bloc`/`bdat` table data
3. Rewrites the font file with the new tables added

The script lives at `/tmp/gen_multi_strikes.py`. It requires the `freetype-py` Python package (`pip install freetype-py`).

## Running the Script

```bash
cd ~/Projects/Text\ Test
python3 /tmp/gen_multi_strikes.py
```

This reads `Text Test/Charcoal.ttf`, generates bitmap strikes for ppem sizes [9, 10, 12, 14], and overwrites the file in place. Back up the original if needed.

Expected output:
```
Reading font: .../Charcoal.ttf
  cmap: 423 entries

Rendering ppem=9...
  ascender=9 descender=-3 lineHeight=12
  94 non-empty glyphs, 2366 pixel bytes

Rendering ppem=10...
  ...

Building bloc/bdat...
  ppem=9: 95 glyphs, 3126 bytes, widthMax=9
  ppem=10: 95 glyphs, 3325 bytes, widthMax=9
  ppem=12: 95 glyphs, 5359 bytes, widthMax=13
  ppem=14: 95 glyphs, 6343 bytes, widthMax=13
  bloc: 1032 bytes, bdat: 18160 bytes

Writing: .../Charcoal.ttf (89768 -> 104884 bytes)
Done!
```

## To add more ppem sizes

Edit the `PPEM_SIZES` list near the top of the script:
```python
PPEM_SIZES = [9, 10, 12, 14]  # add more here, e.g. [9, 10, 11, 12, 13, 14, 18, 24]
```

Then re-run. The script replaces any existing bloc/bdat tables.

After regenerating, also update `ViewController.m`'s OS9 renderer if needed — it currently falls back to CoreText for sizes without an exact match, so adding more strikes automatically makes more sizes work.

## To add more characters

Edit `CHAR_RANGE`:
```python
CHAR_RANGE = range(32, 127)  # currently ASCII 32-126
```

Extend to cover more Unicode, e.g. `range(32, 256)` for Latin-1. Make sure the font's cmap covers these codepoints.

## Changing the font's internal name

To rename the font (e.g., if "Charcoal OS9" needs to become "Charcoal"), use a separate script that rebuilds the `name` table. The name table contains:

| nameID | Field | Current value |
|--------|-------|---------------|
| 0 | Copyright | (unchanged) |
| 1 | Font Family | "Charcoal" |
| 4 | Full Name | "Charcoal" |
| 6 | PostScript Name | "Charcoal" |

A name table rebuild script was used previously (not preserved). The approach: read all existing name records, replace target strings, rebuild the table bytes, replace in font tables dict, rewrite font.

## bloc/bdat Table Binary Format

### bloc table layout

```
Offset  Size  Field
0       4     version (2.0 = 0x00020000 as two uint16: major=2, minor=0)
4       4     numSizes (uint32)
8       48*N  bitmapSizeTable[numSizes]
8+48*N  var   indexSubTableArrays and indexSubTables
```

### bitmapSizeTable (48 bytes each)

```
Offset  Size  Type    Field
0       4     uint32  indexSubTableArrayOffset (relative to bloc start)
4       4     uint32  indexTablesSize
8       4     uint32  numberOfIndexSubTables
12      4     uint32  colorRef (unused, 0)
16      12    struct  hori sbitLineMetrics
28      12    struct  vert sbitLineMetrics
40      2     uint16  startGlyphIndex
42      2     uint16  endGlyphIndex
44      1     uint8   ppemX
45      1     uint8   ppemY
46      1     uint8   bitDepth (1=mono, 8=grayscale)
47      1     int8    flags (1=horizontal, 2=vertical)
```

### sbitLineMetrics (12 bytes)

```
Offset  Size  Type   Field
0       1     int8   ascender
1       1     int8   descender (negative)
2       1     uint8  widthMax
3-11    9     -      caret/padding (all zero)
```

### indexSubTableArray entry (8 bytes)

```
Offset  Size  Type    Field
0       2     uint16  firstGlyphIndex
2       2     uint16  lastGlyphIndex
4       4     uint32  additionalOffsetToIndexSubtable (from array start)
```

### indexSubTable (format 3 — short offsets)

```
Offset  Size  Type    Field
0       2     uint16  indexFormat (= 3)
2       2     uint16  imageFormat (= 6)
4       4     uint32  imageDataOffset (absolute offset into bdat)
8       var   uint16  offsetArray[numGlyphs + 1]
```

Each offset is relative to imageDataOffset. `offset[i+1] - offset[i]` gives the size of glyph i's data. If equal, glyph has no bitmap.

### bdat table layout

```
Offset  Size  Field
0       4     version (2.0)
4       var   glyph data (one entry per glyph, packed sequentially)
```

### Glyph data (imageFormat 6 — BigGlyphMetrics + byte-aligned)

```
Offset  Size  Type   Field
0       1     uint8  height
1       1     uint8  width
2       1     int8   horiBearingX
3       1     int8   horiBearingY (distance from baseline to top of glyph)
4       1     uint8  horiAdvance
5       1     int8   vertBearingX (unused, 0)
6       1     int8   vertBearingY (unused, 0)
7       1     uint8  vertAdvance (unused, 0)
8       var   uint8  pixelData[width * height] (when bitDepth=8)
```

For bitDepth=8: each byte is a grayscale alpha value (0=transparent, 255=opaque).
For bitDepth=1: pixel data would be bit-packed, but we always use 8.

## TrueType Font File Structure

### Font header (12 bytes)

```
Offset  Size  Field
0       4     sfVersion (0x00010000 for TrueType)
4       2     numTables
6       2     searchRange
8       2     entrySelector
10      2     rangeShift
```

### Table directory (16 bytes per table)

```
Offset  Size  Type    Field
0       4     char[4] tag (e.g., 'cmap', 'bloc', 'bdat')
4       4     uint32  checksum
8       4     uint32  offset (from file start)
12      4     uint32  length
```

### Writing a new font file

The script's `write_font()` function:
1. Preserves the original sfVersion (first 4 bytes)
2. Sorts tables alphabetically by tag
3. Computes searchRange/entrySelector/rangeShift from numTables
4. Lays out table directory (12 + numTables*16 bytes)
5. Appends each table's data, padded to 4-byte alignment
6. Computes checksums per table
7. Fixes `head.checksumAdjustment` (offset 8 within head table):
   - Zero it out
   - Compute whole-file checksum
   - Set adjustment = `0xB1B0AFBA - fileChecksum`

## cmap Table Parsing

The script needs to map Unicode codepoints to glyph IDs to know where in the glyph ID space to store bitmap data.

### Format 4 (Charcoal uses this)

```
Offset  Size  Field
0       2     format (= 4)
2       2     length
4       2     language
6       2     segCountX2 (segCount * 2)
8       2     searchRange
10      2     entrySelector
12      2     rangeShift
14      var   endCode[segCount]        (uint16 each)
+2      2     reservedPad (= 0)
+2      var   startCode[segCount]      (uint16 each)
        var   idDelta[segCount]        (int16 each)
        var   idRangeOffset[segCount]  (uint16 each)
        var   glyphIdArray[]           (uint16, variable)
```

For each segment:
- If `idRangeOffset == 0`: `glyphID = (codepoint + idDelta) & 0xFFFF`
- If `idRangeOffset != 0`: look up in glyphIdArray at computed offset, then add idDelta

### Format 12

```
Offset  Size  Field
0       2     format (= 12)
2       2     reserved
4       4     length
8       4     language
12      4     numGroups
16      var   groups[numGroups], each 12 bytes:
              startCharCode(4), endCharCode(4), startGlyphID(4)
```

Simpler: `glyphID = startGlyphID + (codepoint - startCharCode)`

## The Complete gen_multi_strikes.py Script

Below is the complete script for reference. If the file at `/tmp/gen_multi_strikes.py` is lost, recreate it from this:

```python
#!/usr/bin/env python3
"""
Generate grayscale bitmap strikes for Charcoal at multiple ppem sizes
using the Mac OS 9 algorithm, then embed them as bloc/bdat tables.

Algorithm: hint at target ppem (FreeType v35 interpreter), scale hinted
outline by 4x via FT_Outline_Transform, mono rasterize at 4x resolution,
4x4 box-filter downsample.
"""

import struct
import math
import os
import ctypes
import freetype
from freetype.raw import FT_Vector, FT_Matrix, FT_Bitmap, FT_Outline_Get_Bitmap

FONT_PATH = os.path.expanduser("~/Projects/Text Test/Text Test/Charcoal.ttf")
OUTPUT_PATH = FONT_PATH
PPEM_SIZES = [9, 10, 12, 14]
OVERSAMPLE = 4
CHAR_RANGE = range(32, 127)  # ASCII 32-126


# ── FreeType rendering ──

def render_glyphs_for_ppem(font_path, ppem):
    """Render all ASCII glyphs at given ppem using OS9 algorithm."""

    lib = freetype.get_handle()

    # Set interpreter to v35 (Apple-compatible)
    v35 = ctypes.c_uint(35)
    freetype.FT_Property_Set(lib, b"truetype", b"interpreter-version", ctypes.byref(v35))

    face = freetype.Face(font_path)
    face.set_pixel_sizes(0, ppem)

    N = OVERSAMPLE
    glyphs = []

    for code in CHAR_RANGE:
        face.load_char(chr(code), freetype.FT_LOAD_DEFAULT | freetype.FT_LOAD_NO_BITMAP)
        slot = face.glyph
        advance = int(round(slot.advance.x / 64.0))

        outline = slot.outline
        if outline.n_points == 0:
            glyphs.append({
                'code': code, 'bearing_x': 0, 'bearing_y': 0,
                'width': 0, 'height': 0, 'advance': advance, 'pixels': b'',
            })
            continue

        # Scale hinted outline by Nx using FT_Outline_Transform
        matrix = FT_Matrix()
        matrix.xx = N * 0x10000  # 16.16 fixed point
        matrix.xy = 0
        matrix.yx = 0
        matrix.yy = N * 0x10000
        freetype.FT_Outline_Transform(ctypes.byref(outline._FT_Outline), ctypes.byref(matrix))

        # Get bbox of scaled outline
        from freetype.raw import FT_BBox
        bbox = FT_BBox()
        freetype.FT_Outline_Get_BBox(ctypes.byref(outline._FT_Outline), ctypes.byref(bbox))

        bmp_left_Nx = bbox.xMin >> 6
        bmp_right_Nx = (bbox.xMax + 63) >> 6  # ceil
        bmp_bottom_Nx = bbox.yMin >> 6
        bmp_top_Nx = (bbox.yMax + 63) >> 6  # ceil
        bmp_width_Nx = bmp_right_Nx - bmp_left_Nx
        bmp_height_Nx = bmp_top_Nx - bmp_bottom_Nx

        if bmp_width_Nx <= 0 or bmp_height_Nx <= 0:
            # Reverse the transform before continuing
            inv_matrix = FT_Matrix()
            inv_matrix.xx = 0x10000 // N
            inv_matrix.xy = 0
            inv_matrix.yx = 0
            inv_matrix.yy = 0x10000 // N
            freetype.FT_Outline_Transform(ctypes.byref(outline._FT_Outline), ctypes.byref(inv_matrix))
            glyphs.append({
                'code': code, 'bearing_x': 0, 'bearing_y': 0,
                'width': 0, 'height': 0, 'advance': advance, 'pixels': b'',
            })
            continue

        # Grid-align to Nx boundaries
        left_pad = bmp_left_Nx % N
        if left_pad < 0: left_pad += N
        aligned_left = bmp_left_Nx - left_pad
        aligned_width = bmp_width_Nx + left_pad
        right_pad = (N - aligned_width % N) % N
        aligned_width += right_pad

        bottom_pad = bmp_bottom_Nx % N
        if bottom_pad < 0: bottom_pad += N
        aligned_bottom = bmp_bottom_Nx - bottom_pad
        aligned_height = bmp_top_Nx - aligned_bottom
        top_pad = (N - aligned_height % N) % N
        aligned_height += top_pad

        # Render mono bitmap at Nx resolution
        bmp = FT_Bitmap()
        bmp.rows = aligned_height
        bmp.width = aligned_width
        bmp.pitch = (aligned_width + 7) // 8
        bmp.pixel_mode = 1  # FT_PIXEL_MODE_MONO
        bmp.num_grays = 1
        buf_size = bmp.pitch * bmp.rows
        buf = (ctypes.c_ubyte * buf_size)()
        bmp.buffer = ctypes.cast(buf, ctypes.POINTER(ctypes.c_ubyte))

        # Translate outline so xMin->0, yMin->0
        # FT_Outline_Get_Bitmap handles y-inversion internally
        x_off = -(aligned_left * 64)
        y_off = -(aligned_bottom * 64)
        freetype.FT_Outline_Translate(ctypes.byref(outline._FT_Outline), x_off, y_off)

        FT_Outline_Get_Bitmap(lib, ctypes.byref(outline._FT_Outline), ctypes.byref(bmp))

        # Read mono bitmap
        mono = []
        for row in range(bmp.rows):
            row_pixels = []
            for col in range(bmp.width):
                byte_idx = row * bmp.pitch + col // 8
                bit = (buf[byte_idx] >> (7 - (col % 8))) & 1
                row_pixels.append(bit)
            mono.append(row_pixels)

        # Undo translation and scaling
        freetype.FT_Outline_Translate(ctypes.byref(outline._FT_Outline), -x_off, -y_off)
        inv_matrix = FT_Matrix()
        inv_matrix.xx = 0x10000 // N
        inv_matrix.xy = 0
        inv_matrix.yx = 0
        inv_matrix.yy = 0x10000 // N
        freetype.FT_Outline_Transform(ctypes.byref(outline._FT_Outline), ctypes.byref(inv_matrix))

        # NxN box-filter downsample
        w1x = aligned_width // N
        h1x = aligned_height // N
        gray = []
        for by in range(h1x):
            row = []
            for bx in range(w1x):
                total = sum(mono[by*N + sy][bx*N + sx]
                           for sy in range(N) for sx in range(N)
                           if by*N+sy < len(mono) and bx*N+sx < len(mono[0]))
                row.append(int(round(total * 255.0 / (N * N))))
            gray.append(row)

        # Trim empty rows/cols
        top_trim = 0
        while top_trim < h1x and all(p == 0 for p in gray[top_trim]):
            top_trim += 1
        bottom_trim = h1x
        while bottom_trim > top_trim and all(p == 0 for p in gray[bottom_trim - 1]):
            bottom_trim -= 1
        left_trim = w1x
        right_trim = 0
        for row in gray[top_trim:bottom_trim]:
            for c in range(len(row)):
                if row[c] != 0:
                    left_trim = min(left_trim, c)
                    right_trim = max(right_trim, c + 1)

        if left_trim >= right_trim or top_trim >= bottom_trim:
            glyphs.append({
                'code': code, 'bearing_x': 0, 'bearing_y': 0,
                'width': 0, 'height': 0, 'advance': advance, 'pixels': b'',
            })
        else:
            trimmed_w = right_trim - left_trim
            trimmed_h = bottom_trim - top_trim
            pixels = bytearray()
            for r in range(top_trim, bottom_trim):
                for c in range(left_trim, right_trim):
                    pixels.append(gray[r][c])

            bearing_x = aligned_left // N + left_trim
            bearing_y = (aligned_bottom + aligned_height) // N - top_trim
            glyphs.append({
                'code': code,
                'bearing_x': bearing_x,
                'bearing_y': bearing_y,
                'width': trimmed_w,
                'height': trimmed_h,
                'advance': advance,
                'pixels': bytes(pixels),
            })

    return glyphs


# ── Font table helpers ──

def read_u16(d, o): return struct.unpack('>H', d[o:o+2])[0]
def read_u32(d, o): return struct.unpack('>I', d[o:o+4])[0]
def read_s16(d, o): return struct.unpack('>h', d[o:o+2])[0]

def read_font_tables(font_data):
    num_tables = read_u16(font_data, 4)
    tables = {}
    for i in range(num_tables):
        off = 12 + i * 16
        tag = font_data[off:off+4]
        tbl_off = read_u32(font_data, off + 8)
        tbl_len = read_u32(font_data, off + 12)
        tables[tag] = font_data[tbl_off:tbl_off + tbl_len]
    return tables

def find_table_offset(font_data, tag_bytes):
    num_tables = read_u16(font_data, 4)
    for i in range(num_tables):
        off = 12 + i * 16
        if font_data[off:off+4] == tag_bytes:
            return read_u32(font_data, off + 8)
    return None

def get_cmap(font_data, cmap_offset):
    num_subtables = read_u16(font_data, cmap_offset + 2)
    fmt12_off = fmt4_off = None
    for i in range(num_subtables):
        rec = cmap_offset + 4 + i * 8
        sub_offset = cmap_offset + read_u32(font_data, rec + 4)
        fmt = read_u16(font_data, sub_offset)
        if fmt == 12: fmt12_off = sub_offset
        elif fmt == 4 and fmt4_off is None: fmt4_off = sub_offset
    if fmt12_off: return parse_cmap12(font_data, fmt12_off)
    elif fmt4_off: return parse_cmap4(font_data, fmt4_off)
    raise ValueError("No usable cmap")

def parse_cmap12(data, offset):
    ngroups = read_u32(data, offset + 12)
    m = {}
    for i in range(ngroups):
        g = offset + 16 + i * 12
        sc, ec, sg = read_u32(data,g), read_u32(data,g+4), read_u32(data,g+8)
        for c in range(sc, ec+1): m[c] = sg + (c - sc)
    return m

def parse_cmap4(data, offset):
    seg_count = read_u16(data, offset + 6) // 2
    end_off = offset + 14
    start_off = end_off + seg_count * 2 + 2
    delta_off = start_off + seg_count * 2
    range_off = delta_off + seg_count * 2
    m = {}
    for s in range(seg_count):
        ec = read_u16(data, end_off + s*2)
        sc = read_u16(data, start_off + s*2)
        delta = read_s16(data, delta_off + s*2)
        roff = read_u16(data, range_off + s*2)
        if sc == 0xFFFF: break
        for c in range(sc, ec+1):
            if roff == 0: gid = (c + delta) & 0xFFFF
            else:
                idx = range_off + s*2 + roff + (c - sc)*2
                gid = read_u16(data, idx) if idx+2 <= len(data) else 0
                if gid: gid = (gid + delta) & 0xFFFF
            if gid: m[c] = gid
    return m


# ── Build multi-strike bloc/bdat ──

def build_sbit_line_metrics(ascender, descender, width_max):
    return struct.pack('bbBbbbbbbbbb',
        ascender, descender, width_max,
        0, 0, 0, 0, 0, 0, 0, 0, 0)

def build_bloc_bdat(all_strikes, cmap_mapping):
    """all_strikes: list of (ppem, ascender, descender, glyphs_list)"""

    # Map glyphs to glyph IDs per strike
    strike_info = []
    for ppem, asc, desc, glyphs in all_strikes:
        gid_map = {}
        for g in glyphs:
            gid = cmap_mapping.get(g['code'])
            if gid is not None:
                gid_map[gid] = g
        if not gid_map:
            print(f"  WARNING: no glyphs for ppem={ppem}")
            continue
        first_g = min(gid_map.keys())
        last_g = max(gid_map.keys())
        strike_info.append((ppem, asc, desc, gid_map, first_g, last_g))

    num_sizes = len(strike_info)

    # ── Build bdat ──
    bdat = bytearray(struct.pack('>HH', 2, 0))  # 4-byte header

    strike_bdat = []  # (image_data_offset, glyph_offsets, first_g, last_g, width_max)
    for ppem, asc, desc, gid_map, first_g, last_g in strike_info:
        img_off = len(bdat)
        offsets = []
        cur = 0
        wmax = 0
        for gid in range(first_g, last_g + 1):
            offsets.append(cur)
            if gid in gid_map:
                g = gid_map[gid]
                wmax = max(wmax, g['width'])
                metrics = struct.pack('BBbbBbbB',
                    g['height'], g['width'], g['bearing_x'], g['bearing_y'],
                    g['advance'], 0, 0, 0)
                entry = metrics + g['pixels']
                bdat.extend(entry)
                cur += len(entry)
        offsets.append(cur)
        strike_bdat.append((img_off, offsets, first_g, last_g, wmax))

        mapped = sum(1 for gid in range(first_g, last_g+1) if gid in gid_map)
        data_bytes = sum(8 + len(gid_map[gid]['pixels']) for gid in range(first_g, last_g+1) if gid in gid_map)
        print(f"  ppem={ppem}: {mapped} glyphs, {data_bytes} bytes, widthMax={wmax}")

    while len(bdat) % 4: bdat.append(0)

    # ── Build bloc ──
    bloc = bytearray(struct.pack('>HHI', 2, 0, num_sizes))  # 8-byte header

    # Calculate index data offsets
    idx_area_start = 8 + 48 * num_sizes
    idx_offsets = []
    cur_idx = idx_area_start
    for _, offsets, first_g, last_g, _ in strike_bdat:
        num_range = last_g - first_g + 1
        size = 8 + 8 + (num_range + 1) * 2
        idx_offsets.append((cur_idx, size))
        cur_idx += size

    # bitmapSizeTables
    for i, (ppem, asc, desc, _, first_g, last_g) in enumerate(strike_info):
        idx_off, idx_size = idx_offsets[i]
        _, _, _, _, wmax = strike_bdat[i]
        hori = build_sbit_line_metrics(asc, desc, wmax)
        vert = build_sbit_line_metrics(asc, desc, wmax)
        bst = struct.pack('>IIII', idx_off, idx_size, 1, 0)
        bst += hori + vert
        bst += struct.pack('>HH', first_g, last_g)
        bst += struct.pack('BBBb', ppem, ppem, 8, 1)
        bloc.extend(bst)

    # Index data per strike
    for i, (img_off, offsets, first_g, last_g, _) in enumerate(strike_bdat):
        bloc.extend(struct.pack('>HHI', first_g, last_g, 8))
        bloc.extend(struct.pack('>HHI', 3, 6, img_off))
        for off in offsets:
            if off > 65535: raise ValueError(f"Offset {off} > uint16")
            bloc.extend(struct.pack('>H', off))

    while len(bloc) % 4: bloc.append(0)
    print(f"  bloc: {len(bloc)} bytes, bdat: {len(bdat)} bytes")
    return bytes(bloc), bytes(bdat)


# ── Write font ──

def calc_checksum(data):
    padded = data + b'\x00' * ((4 - len(data) % 4) % 4)
    total = 0
    for i in range(0, len(padded), 4):
        total += struct.unpack('>I', padded[i:i+4])[0]
    return total & 0xFFFFFFFF

def write_font(original_data, tables_dict):
    tags = sorted(tables_dict.keys())
    nt = len(tags)
    es = int(math.floor(math.log2(nt)))
    sr = (2**es) * 16
    rs = nt * 16 - sr
    header = original_data[:4] + struct.pack('>HHHH', nt, sr, es, rs)
    dir_size = 12 + nt * 16
    cur_off = dir_size
    entries, parts = [], []
    for tag in tags:
        d = tables_dict[tag]
        entries.append(struct.pack('>4sIII', tag, calc_checksum(d), cur_off, len(d)))
        padded = d + b'\x00' * ((4 - len(d) % 4) % 4)
        parts.append(padded)
        cur_off += len(padded)
    font = bytearray(header)
    for e in entries: font.extend(e)
    for p in parts: font.extend(p)
    for i, tag in enumerate(tags):
        if tag == b'head':
            ho = struct.unpack('>I', entries[i][8:12])[0]
            font[ho+8:ho+12] = b'\x00\x00\x00\x00'
            fc = calc_checksum(bytes(font))
            adj = (0xB1B0AFBA - fc) & 0xFFFFFFFF
            font[ho+8:ho+12] = struct.pack('>I', adj)
            break
    return bytes(font)


def main():
    print(f"Reading font: {FONT_PATH}")
    with open(FONT_PATH, 'rb') as f:
        font_data = f.read()
    tables = read_font_tables(font_data)
    cmap_off = find_table_offset(font_data, b'cmap')
    cmap = get_cmap(font_data, cmap_off)
    print(f"  cmap: {len(cmap)} entries")

    all_strikes = []
    for ppem in PPEM_SIZES:
        print(f"\nRendering ppem={ppem}...")
        glyphs = render_glyphs_for_ppem(FONT_PATH, ppem)

        face = freetype.Face(FONT_PATH)
        face.set_pixel_sizes(0, ppem)
        asc = int(round(face.size.ascender / 64.0))
        desc = int(round(face.size.descender / 64.0))
        print(f"  ascender={asc} descender={desc} lineHeight={asc - desc}")

        non_empty = sum(1 for g in glyphs if g['width'] > 0)
        total_pixels = sum(len(g['pixels']) for g in glyphs)
        print(f"  {non_empty} non-empty glyphs, {total_pixels} pixel bytes")

        for g in glyphs:
            if g['code'] in (72, 84, 100):
                print(f"    '{chr(g['code'])}': {g['width']}x{g['height']} "
                      f"bearing=({g['bearing_x']},{g['bearing_y']}) adv={g['advance']}")

        all_strikes.append((ppem, asc, desc, glyphs))

    print(f"\nBuilding bloc/bdat...")
    tables.pop(b'bloc', None)
    tables.pop(b'bdat', None)
    bloc, bdat = build_bloc_bdat(all_strikes, cmap)
    tables[b'bloc'] = bloc
    tables[b'bdat'] = bdat

    new_font = write_font(font_data, tables)
    print(f"\nWriting: {OUTPUT_PATH} ({len(font_data)} -> {len(new_font)} bytes)")
    with open(OUTPUT_PATH, 'wb') as f:
        f.write(new_font)
    print("Done!")

if __name__ == '__main__':
    main()
```

## Pitfalls and Debugging Notes

### FT_Outline_Get_Bitmap y-translation

The correct translation before calling `FT_Outline_Get_Bitmap` is:
- x: `-(aligned_left * 64)` — shift xMin to 0
- y: `-(aligned_bottom * 64)` — shift yMin to 0

FT_Outline_Get_Bitmap handles y-inversion (outline y-up, bitmap y-down) internally. A previous bug used `-(aligned_bottom + aligned_height) * 64` for y, which pushed the entire outline below the bitmap, resulting in all-zero output (0x0 glyphs).

### FT_Outline_Transform vs manual point manipulation

An earlier version tried to scale outline points manually via ctypes assignment to `outline._FT_Outline.points`. This silently failed — the assignment didn't take effect. Always use `FT_Outline_Transform` with an `FT_Matrix` for scaling.

### Inverse transform precision

When undoing the 4x scale, `0x10000 // 4 = 0x4000` in 16.16 fixed point. This is exact for power-of-2 oversample factors. For non-power-of-2, use `round(0x10000 / N)`.

### cmap format

Charcoal.ttf only has cmap format 4 (no format 12). Both the Python script and BitmapFontRenderer handle this. If you see `cmapGroupCount = 0` or `cmap: 0 entries`, the cmap parser isn't finding or correctly parsing the format 4 subtable.

### Font name table

The font's internal name (what appears in font selectors) comes from the `name` table, not the filename. If you rename the file but not the name table, the old name still appears. Name IDs 1 (Family), 4 (Full), and 6 (PostScript) are the important ones.
