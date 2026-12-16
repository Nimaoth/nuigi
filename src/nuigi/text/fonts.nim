import std/[os, syncio, tables, unicode, strutils, math, hashes, assertions, algorithm]
import nuigi/debug/profiler, nuigi/core/[timer, vecmath]
import nuigi/text/text, nuigi/rendering/mesh
export text

include nuigi/util/compat2
import freetype/[
  freetype, ftadvanc,
  ftautoh, ftbbox,
  ftbdf, ftbitmap,
  ftbzip2, ftcache,
  ftcid,
  ftfntfmt,
  ftgasp, ftglyph,
  ftgxval, ftgzip,
  ftimage, ftimport,
  ftincrem, ftlcdfil,
  ftlist, ftlzw,
  ftmac, ftmm,
  ftmodapi,
  ftotval, ftoutln,
  ftpfr, ftsizes,
  ftsnames, ftstroke,
  ftsynth, ftsystem,
  fttrigon,
  fttypes, ftwinfnt,
  otsvg,
  t1tables,
  tttables,
  ]

when not defined(nimony):
  const useHarfbuzz = not defined(wasm) and not defined(nuiNoHarfbuzz)
else:
  const useHarfbuzz = false

when not defined(nimony):
  when useHarfbuzz:
    import harfbuzzy as hb

const
  defaultFontAtlasSize* = 2048
  defaultFontAtlasHeight* = 128
  defaultMaxFontAtlasSize* = 8192
  defaultGlyphPackingBudgetNs* = 4_000_000'u64
  defaultTextMeshCacheCapacity* = 2048
  glyphSubpixelPhases = 4
  glyphSubpixelPhasesY = 1
  glyphMaxSubpixelSteps = 64
  # FreeType's default LCD filter weights (ft_lcd_default_weights, sum = 256),
  # used when the library was built without FT_CONFIG_OPTION_SUBPIXEL_RENDERING
  # and cannot filter. The sum must stay 256: `acc shr 8` would otherwise
  # exceed 255 and wrap around when stored as uint8.
  lcdSoftwareFilterWeights = [0x08'u8, 0x4D'u8, 0x56'u8, 0x4D'u8, 0x08'u8]

type
  FontRenderFlag* {.pure.} = enum
    SubpixelPhasing
    PixelSnapping
    LcdSubpixel ## Rasterize glyphs with per-channel RGB coverage for striped
      ## RGB subpixel displays (FT_RENDER_MODE_LCD). Opt-in: assumes the
      ## target display has horizontal RGB subpixels.

  FontRenderFlags* = set[FontRenderFlag]

  FontHinting* {.pure.} = enum
    None ## No hinting: stroke weight scales smoothly with size.
    Light ## FreeType light autohinter (vertical snapping only).
    Full ## Font's native hinting (bytecode) / default FreeType behaviour.

  FontId* = int16

  TextMetrics* = object
    width*: cfloat
    height*: cfloat
    ascent*: cfloat
    descent*: cfloat

  PackedChar = object
    x0*, y0*, x1*, y1*: int       # atlas rect (pixels)
    xoff*, yoff*, xadvance*: cfloat
    xoff2*, yoff2*: cfloat

  FontDataSized = object
    fontPackedChars: array[128, PackedChar]  # ASCII 0-127
    packedAscii: array[128, bool]
    unicodeChars: Table[uint32, PackedChar]  # Unicode > 127
    glyphIndexChars: Table[uint64, PackedChar] # Glyph index and horizontal raster phase cache

  FontData = object
    sizedData: seq[FontDataSized] # One per integer font size, slots maybe empty

  LoadedFont = object
    name: string
    family: string
    style: int # bit 0: bold, bit 1: italic
    weight: int
    styleVariants: array[4, FontId] # groups only: cached styled groups, indexed by style
    children: seq[FontId]
    data: seq[uint8]
    face: FT_Face
    sized: FontData
    activePixelSize: int
    hasColor: bool
    when useHarfbuzz:
      hbTypeface: hb.Typeface
      hbReady: bool

  TextMeshVertex* = object
    pos*: Vec2
    uv*: Vec2
    color*: UiColor

  TextMesh* = object
    data*: ptr UncheckedArray[TextMeshVertex]
    count*: int
    mode*: UiTextRenderMode
      ## Effective compositing mode of the emitted vertices. May differ from
      ## the requested mode when a fallback applied (transform, color glyphs).

  TextMeshCacheEntry {.acyclic.} = ref object
    key: uint64
    arrangement: UiTextArrangement
    pos: Vec2
    screenOffset: Vec2
    color: UiColor
    transform: UiAffine2
    flags: FontRenderFlags
    vertices: seq[TextMeshVertex]
    lastUsedTick: uint64
    complete: bool
    prev {.cursor.}: TextMeshCacheEntry
    next {.cursor.}: TextMeshCacheEntry

  FontRender* = object
    flags*: FontRenderFlags
    hinting: FontHinting # change via setHinting so caches get invalidated
    fonts*: seq[LoadedFont]
    fontAtlasWidth*: int
    fontAtlasHeight*: int
    maxFontAtlasSize*: int
    fontAtlasPixels*: seq[uint8]
    fontAtlasNeedsReset*: bool
    fontAtlasNeedsResize*: bool
    atlasPackX*: int
    atlasPackY*: int
    atlasPackRowH*: int
    fontAtlasDirty*: bool
    fontAtlasDirtyMinX*: int
    fontAtlasDirtyMinY*: int
    fontAtlasDirtyMaxX*: int
    fontAtlasDirtyMaxY*: int
    glyphPackingBudgetNs*: uint64
    glyphPackingTimeNs*: uint64
    glyphPackingDeferredCount*: uint32
    textMeshCacheCapacity*: int
    textMeshCache: Table[uint64, TextMeshCacheEntry]
    textMeshLruHead: TextMeshCacheEntry
    textMeshCacheTick: uint64
    glyphAdvanceCache: Table[(int, int, FT_UInt), cfloat] # (fontIndex, sizeIdx, glyphIndex) -> advance
    fontFamilies: Table[string, array[4, FontId]] # normalized family name -> font per style
    lcdFilterInFreeType: bool # FreeType applies the LCD filter itself when true
    fontLibrary*: FT_Library

const noFontStyleVariants = [-1'i16, -1'i16, -1'i16, -1'i16]

func fontStyleIndex(flags: UiTextFlags): int {.inline.} =
  result = 0
  if UiTextFlag.Bold in flags:
    result = result or 1
  if UiTextFlag.Italic in flags:
    result = result or 2

func normalizedFontName(name: string): string =
  result = ""
  for c in name:
    if c in {'a'..'z', '0'..'9'}:
      result.add c
    elif c in {'A'..'Z'}:
      result.add char(uint8(c) + 32'u8)

proc fontCString(value: cstring): string =
  when defined(nimony):
    fromCString(value)
  else:
    $value

proc markFontAtlasDirty*(r: var FontRender, x, y, w, h: int) {.raises: [].} =
  if w <= 0 or h <= 0:
    return
  let minX = clamp(x, 0, r.fontAtlasWidth)
  let minY = clamp(y, 0, r.fontAtlasHeight)
  let maxX = clamp(x + w, 0, r.fontAtlasWidth)
  let maxY = clamp(y + h, 0, r.fontAtlasHeight)
  if minX >= maxX or minY >= maxY:
    return

  if not r.fontAtlasDirty:
    r.fontAtlasDirtyMinX = minX
    r.fontAtlasDirtyMinY = minY
    r.fontAtlasDirtyMaxX = maxX
    r.fontAtlasDirtyMaxY = maxY
    r.fontAtlasDirty = true
  else:
    r.fontAtlasDirtyMinX = min(r.fontAtlasDirtyMinX, minX)
    r.fontAtlasDirtyMinY = min(r.fontAtlasDirtyMinY, minY)
    r.fontAtlasDirtyMaxX = max(r.fontAtlasDirtyMaxX, maxX)
    r.fontAtlasDirtyMaxY = max(r.fontAtlasDirtyMaxY, maxY)

proc markFullFontAtlasDirty*(r: var FontRender) {.raises: [].} =
  r.fontAtlasDirty = false
  r.markFontAtlasDirty(0, 0, r.fontAtlasWidth, r.fontAtlasHeight)

proc clearFontAtlasDirty*(r: var FontRender) {.raises: [].} =
  r.fontAtlasDirty = false
  r.fontAtlasDirtyMinX = 0
  r.fontAtlasDirtyMinY = 0
  r.fontAtlasDirtyMaxX = 0
  r.fontAtlasDirtyMaxY = 0

func canGrowFontAtlas*(r: FontRender): bool {.inline.} =
  r.fontAtlasHeight < r.maxFontAtlasSize

func nextFontAtlasSize*(r: FontRender): tuple[width, height: int] {.inline.} =
  (r.fontAtlasWidth, r.fontAtlasHeight + min(r.fontAtlasHeight, r.maxFontAtlasSize - r.fontAtlasHeight))

func glyphCacheKey(glyphIndex: FT_UInt, shiftX, shiftY: int, textFlags: UiTextFlags = {}, lcd: bool = false): uint64 {.inline.} =
  ## Raster shifts are in 26.6 pixels (0..63), so equivalent phases share glyphs across step counts.
  (glyphIndex.uint64 shl 17) or (if lcd: 1'u64 shl 16 else: 0'u64) or
    (shiftY.uint64 shl 10) or (shiftX.uint64 shl 4) or textFlagBits(textFlags)

proc beginFontRenderFrame*(r: var FontRender) {.inline, raises: [].} =
  r.glyphPackingTimeNs = 0
  r.glyphPackingDeferredCount = 0
  let cacheCapacity = max(1, r.textMeshCacheCapacity)
  # LRU eviction: head.next is the least-recently-used node.
  for _ in 0 ..< (r.textMeshCache.len - cacheCapacity):
    let head = r.textMeshLruHead
    if head != nil:
      var oldest = head.next
      oldest.prev.next = oldest.next   # unlink oldest from the ring
      oldest.next.prev = oldest.prev
      oldest.next = nil
      oldest.prev = nil
      oldest.vertices.setLen(0)
      r.textMeshCache.del(oldest.key)
  inc r.textMeshCacheTick

func glyphPackingBudgetExhausted(r: FontRender): bool {.inline.} =
  r.glyphPackingBudgetNs > 0 and r.glyphPackingTimeNs >= r.glyphPackingBudgetNs

proc ensureFtPixelSize(r: var FontRender, fontIndex, fontSize: int): bool {.raises: [].} =
  if fontIndex < 0 or fontIndex >= r.fonts.len:
    return false
  if r.fonts[fontIndex].children.len > 0:
    for childIndex in 0 ..< r.fonts[fontIndex].children.len:
      let c = r.fonts[fontIndex].children[childIndex]
      discard r.ensureFtPixelSize(c, fontSize)
    r.fonts[fontIndex].activePixelSize = fontSize
    return true
  let face = r.fonts[fontIndex].face
  if face == nil:
    return false
  if r.fonts[fontIndex].activePixelSize == fontSize:
    return true
  if FT_Set_Pixel_Sizes(face, fontSize.cuint, fontSize.cuint) != 0:
    return false
  r.fonts[fontIndex].activePixelSize = fontSize
  true

func glyphLoadFlags(r: FontRender, font: LoadedFont): FT_Int32 {.inline.} =
  if font.hasColor:
    FT_Int32(FT_LOAD_COLOR)
  else:
    case r.hinting
    of FontHinting.None: FT_Int32(FT_LOAD_NO_HINTING)
    of FontHinting.Light: FT_Int32(FT_LOAD_TARGET_LIGHT)
    of FontHinting.Full: FT_Int32(FT_LOAD_DEFAULT)

proc ftSetupSize(r: var FontRender, fontSize: int) {.raises: [].} =
  for i in 0 ..< r.fonts.len:
    discard r.ensureFtPixelSize(i, fontSize)

proc ftAscentDescent(r: var FontRender, primaryFont: int = 0): tuple[asc: cfloat, desc: cfloat] {.raises: [].} =
  if r.fonts.len == 0:
    return (0, 0)
  let faceIdx = if primaryFont >= 0 and primaryFont < r.fonts.len: primaryFont else: 0
  if r.fonts[faceIdx].children.len > 0:
    return r.ftAscentDescent(r.fonts[faceIdx].children[0])
  let face = r.fonts[faceIdx].face
  if face == nil or face.size == nil:
    return (0, 0)
  let m = face.size.metrics
  return (m.ascender.cfloat / 64.0, m.descender.cfloat / 64.0)

proc registerFontFamilyMember(r: var FontRender, fontId: FontId) {.raises: [].} =
  let key = normalizedFontName(r.fonts[fontId].family)
  if key.len == 0:
    return
  var variants = noFontStyleVariants
  if r.fontFamilies.hasKey(key):
    variants = r.fontFamilies.getOrQuit(key)
  let style = r.fonts[fontId].style
  # Prefer the face closest to the canonical weight, e.g. Regular over Light/Medium.
  let targetWeight = if (style and 1) != 0: 700 else: 400
  let existing = variants[style]
  if existing < 0 or abs(r.fonts[fontId].weight - targetWeight) < abs(r.fonts[existing].weight - targetWeight):
    variants[style] = fontId
  r.fontFamilies[key] = variants

proc styledFontId*(r: var FontRender, fontId: FontId, flags: UiTextFlags): FontId {.raises: [].} =
  ## Returns the loaded variant of `fontId` (same family) whose style is the
  ## font's own style plus the bold/italic `flags`. Font groups map each child.
  ## Returns `fontId` when no matching variant is loaded.
  if fontId < 0 or fontId.int >= r.fonts.len:
    return fontId
  let requested = fontStyleIndex(flags)
  if requested == 0:
    return fontId

  if r.fonts[fontId].children.len > 0:
    let cached = r.fonts[fontId].styleVariants[requested]
    if cached >= 0:
      return cached
    var styledChildren: seq[FontId] = @[]
    var changed = false
    for childIndex in 0 ..< r.fonts[fontId].children.len:
      let child = r.fonts[fontId].children[childIndex]
      let styled = r.styledFontId(child, flags)
      if styled != child:
        changed = true
      styledChildren.add styled
    var styledGroup = fontId
    if changed:
      r.fonts.add(LoadedFont(children: styledChildren, styleVariants: noFontStyleVariants, activePixelSize: -1))
      styledGroup = r.fonts.high.FontId
    r.fonts[fontId].styleVariants[requested] = styledGroup
    return styledGroup

  let ownStyle = r.fonts[fontId].style
  let desired = ownStyle or requested
  if desired == ownStyle:
    return fontId
  let key = normalizedFontName(r.fonts[fontId].family)
  if key.len == 0 or not r.fontFamilies.hasKey(key):
    return fontId
  let variants = r.fontFamilies.getOrQuit(key)
  # Fall back to bold-only / italic-only when bold italic isn't loaded.
  for candidate in [desired, desired and 1, desired and 2]:
    if candidate != ownStyle and (candidate and ownStyle) == ownStyle and variants[candidate] >= 0:
      return variants[candidate]
  return fontId

# Returns the index of the first loaded font that can render `codepoint`.
# The requested `primaryFont` is checked first (so it acts as the main font),
# then every other loaded font is used as a fallback. Returns `primaryFont`
# when no font has the glyph (so the main face is still used).
proc resolveFontIndex(r: var FontRender, codepoint: int, sizeIdx: int, primaryFont: int): int {.raises: [].} =
  result = 0
  if r.fonts.len == 0:
    return
  if primaryFont >= 0 and primaryFont < r.fonts.len:
    let face = r.fonts[primaryFont].face
    if face != nil:
      if r.ensureFtPixelSize(primaryFont, sizeIdx) and
          FT_Get_Char_Index(face, codepoint.culong) != 0:
        return primaryFont
  for i in 0 ..< r.fonts.len:
    if i == primaryFont:
      continue
    let face = r.fonts[i].face
    if face == nil:
      continue
    if not r.ensureFtPixelSize(i, sizeIdx):
      continue
    if FT_Get_Char_Index(face, codepoint.culong) != 0:
      return i
  if primaryFont >= 0 and primaryFont < r.fonts.len:
    result = primaryFont

when useHarfbuzz:
  proc hbPixelScale(typeface: hb.Typeface, fontSize: float32): float32 {.inline, raises: [].} =
    try:
      let upem = typeface.face.upem
      if upem <= 0:
        return 1.0'f32
      fontSize / upem.float32
    except CatchableError:
      1.0'f32

when useHarfbuzz:
  func isEmojiSequenceCodepoint(cp: uint32): bool {.inline, raises: [].} =
    cp == 0x200D'u32 or  # ZWJ
    cp == 0xFE0F'u32 or  # VS16
    cp == 0x20E3'u32 or  # keycap combining mark
    cp in 0x1F1E6'u32 .. 0x1F1FF'u32 or  # regional indicators
    cp in 0x1F3FB'u32 .. 0x1F3FF'u32 or  # skin tone modifiers
    cp in 0xE0020'u32 .. 0xE007F'u32 or  # tag chars
    cp in 0x1F300'u32 .. 0x1FAFF'u32 or
    cp in 0x2600'u32 .. 0x27BF'u32

  func isEmojiBaseCodepoint(cp: uint32): bool {.inline, raises: [].} =
    cp in 0x1F300'u32 .. 0x1FAFF'u32 or
    cp in 0x2600'u32 .. 0x27BF'u32 or
    cp in 0x1F1E6'u32 .. 0x1F1FF'u32

  func isUnicodeFallbackCodepoint(cp: uint32): bool {.inline, raises: [].} =
    cp > 0x7F'u32 or cp.isEmojiSequenceCodepoint or cp.isEmojiBaseCodepoint

  proc unicodeTypefaceFallback(text: string, run: hb.TextRun, typefaces: seq[hb.Typeface]): int {.nimcall, raises: [].} =
    if typefaces.len <= 1:
      return 0
    if run.byteStart < 0 or run.byteEnd < run.byteStart or run.byteEnd > text.len:
      return 0

    let runText = text[run.byteStart ..< run.byteEnd]
    for rune in runText.runes:
      let cp = rune.uint32
      if not cp.isUnicodeFallbackCodepoint:
        continue

      try:
        if typefaces[0].font.hasGlyph(cp):
          continue
      except CatchableError:
        discard

      for i in 1 ..< typefaces.len:
        try:
          if typefaces[i].font.hasGlyph(cp):
            # echo "HarfBuzz fallback used: selecting typeface index ", i, " text=\"", runText, "\" for U+", cp.toHex
            return i
        except CatchableError:
          discard

    0

func fontUsesLcd(r: FontRender, fontIndex: int, lcd: bool): bool {.inline, raises: [].} =
  lcd and not r.fonts[fontIndex].hasColor

func fontHasColor*(r: FontRender, fontIndex: int): bool {.inline, raises: [].} =
  ## Whether the loaded face carries color (e.g. emoji) glyphs.
  fontIndex >= 0 and fontIndex < r.fonts.len and r.fonts[fontIndex].hasColor

proc getPackedGlyphPtr(r: var FontRender, fontIndex: int, glyphIndex: FT_UInt, fontSize, shiftX, shiftY: int, textFlags: UiTextFlags = {}, lcd: bool = false): ptr PackedChar {.raises: [].} =
  if fontIndex < 0 or fontIndex >= r.fonts.len:
    return nil
  assert r.fonts[fontIndex].children.len == 0
  if fontSize < 0 or fontSize >= r.fonts[fontIndex].sized.sizedData.len:
    return nil
  let slot = r.fonts[fontIndex].sized.sizedData[fontSize].addr
  let key = glyphCacheKey(glyphIndex, shiftX, shiftY, textFlags, r.fontUsesLcd(fontIndex, lcd))
  if not onRaiseQuit(slot.glyphIndexChars.hasKey(key)):
    return nil
  try:
    return slot.glyphIndexChars[key].addr
  except:
    return nil

func ftBitmapPixelWidth(bm: FT_Bitmap): int {.inline, raises: [].} =
  # LCD bitmaps carry one coverage byte per subpixel (3 bytes per pixel).
  if bm.pixel_mode == uint8(FT_PIXEL_MODE_LCD): bm.width.int div 3
  else: bm.width.int

proc packFtGlyph(r: var FontRender, bm: FT_Bitmap, outX, outY: var int): bool {.raises: [].} =
  let pad: int = 1
  let w = ftBitmapPixelWidth(bm) + pad
  let h = bm.rows.int + pad
  if w <= 0 or h <= 0:
    return false
  if w > r.fontAtlasWidth:
    echo "Glyph width ", w, " exceeds font atlas width ", r.fontAtlasWidth
    return false
  if h > r.fontAtlasHeight:
    if r.canGrowFontAtlas():
      r.fontAtlasNeedsResize = true
      r.fontAtlasNeedsReset = true
    return false
  if r.atlasPackX + w > r.fontAtlasWidth:
    r.atlasPackX = 1
    r.atlasPackY += r.atlasPackRowH + pad
    r.atlasPackRowH = 0
  if r.atlasPackY + h > r.fontAtlasHeight:
    r.fontAtlasNeedsReset = true
    r.fontAtlasNeedsResize = r.canGrowFontAtlas()
    return false
  outX = r.atlasPackX
  outY = r.atlasPackY
  r.atlasPackX += w
  if h > r.atlasPackRowH:
    r.atlasPackRowH = h
  true

proc ftBitmapRgbaAt(bm: FT_Bitmap, x, y: int): array[4, uint8] {.raises: [].} =
  if bm.buffer == nil:
    return [0'u8, 0'u8, 0'u8, 0'u8]
  if x < 0 or x >= bm.width.int or y < 0 or y >= bm.rows.int:
    return [0'u8, 0'u8, 0'u8, 0'u8]

  let src = cast[ptr UncheckedArray[uint8]](bm.buffer)
  let rowOffset = y * bm.pitch.int
  let pixelMode = bm.pixel_mode

  case pixelMode
  of uint8(FT_PIXEL_MODE_GRAY):
    let a = src[rowOffset + x]
    result = [255'u8, 255'u8, 255'u8, a]
  of uint8(FT_PIXEL_MODE_BGRA):
    let b = src[rowOffset + x * 4 + 0]
    let g = src[rowOffset + x * 4 + 1]
    let r = src[rowOffset + x * 4 + 2]
    let a = src[rowOffset + x * 4 + 3]
    result = [r, g, b, a]
  of uint8(FT_PIXEL_MODE_MONO):
    let byteIndex = rowOffset + (x div 8)
    let bit = 7 - (x and 7)
    let byte = src[byteIndex]
    let a = if ((byte shr bit) and 1) != 0: 255'u8 else: 0'u8
    result = [255'u8, 255'u8, 255'u8, a]
  else:
    let a = src[rowOffset + x]
    result = [255'u8, 255'u8, 255'u8, a]

proc blitFtLcdGlyph(r: var FontRender, px, py: int, bm: FT_Bitmap) {.raises: [].} =
  # FT_PIXEL_MODE_LCD: the bitmap is 3x wider than the glyph, one coverage
  # byte per RGB subpixel. Store the coverage in the atlas RGB channels and
  # the max coverage in alpha so component-wise color modulation keeps the
  # subpixel detail.
  let src = cast[ptr UncheckedArray[uint8]](bm.buffer)
  let width = bm.width.int
  let logicalWidth = width div 3
  for row in 0 ..< bm.rows.int:
    let rowOffset = row * bm.pitch.int
    for col in 0 ..< logicalWidth:
      var coverage = [0'u8, 0'u8, 0'u8]
      for channel in 0 ..< 3:
        let center = col * 3 + channel
        var value: int
        if r.lcdFilterInFreeType:
          value = src[rowOffset + center].int
        else:
          # Apply FreeType's default 5-tap LCD filter across the interleaved
          # subpixel samples; coverage outside the bitmap is zero.
          var acc = 0
          for k in 0 ..< 5:
            let sx = center + k - 2
            if sx >= 0 and sx < width:
              acc += lcdSoftwareFilterWeights[k].int * src[rowOffset + sx].int
          value = min(255, acc shr 8)
        coverage[channel] = value.uint8
      let alpha = max(coverage[0], max(coverage[1], coverage[2]))
      let dstIdx = ((py + row) * r.fontAtlasWidth + (px + col)) * 4
      if dstIdx >= 0 and dstIdx + 3 < r.fontAtlasPixels.len:
        r.fontAtlasPixels[dstIdx + 0] = coverage[0]
        r.fontAtlasPixels[dstIdx + 1] = coverage[1]
        r.fontAtlasPixels[dstIdx + 2] = coverage[2]
        r.fontAtlasPixels[dstIdx + 3] = alpha

proc blitFtGlyph(r: var FontRender, px, py: int, bm: FT_Bitmap) {.raises: [].} =
  if bm.buffer == nil:
    return
  if bm.pixel_mode == uint8(FT_PIXEL_MODE_LCD):
    r.blitFtLcdGlyph(px, py, bm)
    return
  for row in 0 ..< bm.rows.int:
    for col in 0 ..< bm.width.int:
      let dstIdx = ((py + row) * r.fontAtlasWidth + (px + col)) * 4
      if dstIdx >= 0 and dstIdx + 3 < r.fontAtlasPixels.len:
        let rgba = ftBitmapRgbaAt(bm, col, row)
        r.fontAtlasPixels[dstIdx + 0] = rgba[0]
        r.fontAtlasPixels[dstIdx + 1] = rgba[1]
        r.fontAtlasPixels[dstIdx + 2] = rgba[2]
        r.fontAtlasPixels[dstIdx + 3] = rgba[3]

proc ensureSizedSlot(fd: var FontData, fontSize: int) {.raises: [].} =
  while fd.sizedData.len <= fontSize:
    fd.sizedData.add(FontDataSized())

proc packFontGlyphOnDemand(r: var FontRender, fontIndex: int, glyphIndex: FT_UInt, fontSize, shiftX, shiftY: int, textFlags: UiTextFlags = {}, lcd: bool = false) {.raises: [].} =
  if r.fontAtlasPixels.len == 0:
    return
  if fontIndex < 0 or fontIndex >= r.fonts.len:
    return
  assert r.fonts[fontIndex].children.len == 0
  let face = r.fonts[fontIndex].face
  if face == nil or glyphIndex == 0:
    return

  r.fonts[fontIndex].sized.ensureSizedSlot(fontSize)
  let slot = r.fonts[fontIndex].sized.sizedData[fontSize].addr
  let useLcd = r.fontUsesLcd(fontIndex, lcd)
  let key = glyphCacheKey(glyphIndex, shiftX, shiftY, textFlags, useLcd)
  if onRaiseQuit(slot.glyphIndexChars.hasKey(key)):
    return
  if r.glyphPackingBudgetExhausted():
    inc r.glyphPackingDeferredCount
    return

  prof("packFontGlyphOnDemand")
  let packingStart = timer.getTicksNS()
  if not r.ensureFtPixelSize(fontIndex, fontSize):
    r.glyphPackingTimeNs += timer.getTicksNS() - packingStart
    return
  # FreeType's y axis points up, while the glyph is positioned shiftY below the integer pen.
  var delta = FT_Vector(x: shiftX.clong, y: -shiftY.clong)
  FT_Set_Transform(face, nil, delta)

  block:
    discard FT_Load_Glyph(face, glyphIndex, r.glyphLoadFlags(r.fonts[fontIndex]))
  var pc = PackedChar()
  pc.xadvance = face.glyph.advance.x.cfloat / 64.0
  block:
    prof("FT_Render_Glyph")
    let renderMode = if useLcd: FT_RENDER_MODE_LCD else: FT_RENDER_MODE_NORMAL
    discard FT_Render_Glyph(face.glyph, renderMode)
  let bm = face.glyph.bitmap
  # LCD bitmaps are 3x wider (one byte per subpixel); the atlas stores one
  # RGBA texel per pixel with the subpixel coverage in RGB, so glyph geometry
  # and UVs stay 1:1 with screen pixels.
  let logicalWidth = ftBitmapPixelWidth(bm)
  pc.xoff = face.glyph.bitmap_left.cfloat
  pc.yoff = -face.glyph.bitmap_top.cfloat
  pc.xoff2 = pc.xoff + logicalWidth.cfloat
  pc.yoff2 = pc.yoff + bm.rows.cfloat
  if bm.width > 0 and bm.rows > 0:
    var ax = 0
    var ay = 0
    if r.packFtGlyph(bm, ax, ay):
      blitFtGlyph(r, ax, ay, bm)
      pc.x0 = ax
      pc.y0 = ay
      pc.x1 = ax + logicalWidth
      pc.y1 = ay + bm.rows.int
      r.markFontAtlasDirty(ax, ay, logicalWidth, bm.rows.int)

  slot.glyphIndexChars[key] = pc

  var resetDelta = FT_Vector()
  FT_Set_Transform(face, nil, resetDelta)
  r.glyphPackingTimeNs += timer.getTicksNS() - packingStart

when useHarfbuzz:
  proc tryBuildArrangementWithHarfBuzz(r: var FontRender, text: string, fontSize: float32, sizeIdx: int, asc: cfloat, desc: cfloat, arrangement: var UiTextArrangement, primaryFont: int, maxWidth: float32 = -1.0'f32, firstLineOffset: float32 = 0.0'f32): bool {.raises: [].} =
    if r.fonts.len == 0:
      return false

    var typefaces: seq[hb.Typeface] = @[]
    var fontIndices: seq[int] = @[]
    if r.fonts[primaryFont].children.len > 0:
      for i in r.fonts[primaryFont].children:
        if r.fonts[i].hbReady:
          fontIndices.add(i)
    else:
      for i in 0 ..< r.fonts.len:
        if r.fonts[i].hbReady:
          fontIndices.add(i)

      # Move the requested main font to the front so it is the primary typeface;
      # every other font then acts as a (searchable) fallback.
      if primaryFont >= 0 and primaryFont < r.fonts.len and r.fonts[primaryFont].hbReady:
        let pos = fontIndices.find(primaryFont)
        if pos > 0:
          swap(fontIndices[pos], fontIndices[0])
        elif pos < 0:
          fontIndices.insert(primaryFont, 0)

    for fi in fontIndices:
      typefaces.add(r.fonts[fi].hbTypeface)

    if typefaces.len == 0:
      return false

    try:
      let context = hb.initShapeContext(
        typefaces,
        hb.ParagraphOptions(
          flags: {hb.beginningOfText, hb.endOfText},
        ),
        unicodeTypefaceFallback,
      )

      const hbGlyphFlagUnsafeToBreak = 0x00000001'u32

      type HbGlyphPlacement = object
        fi: int
        gi: FT_UInt
        xAdvance: float32
        xOffset: float32
        yOffset: float32
        sourceStart: int
        sourceEnd: int
        flags: uint32

      type HbLineLayout = object
        glyphs: seq[HbGlyphPlacement]
        runes: seq[Rune]
        byteStarts: seq[int]
        byteEnds: seq[int]

      proc decodeLineRunes(lineText: string): tuple[runes: seq[Rune], byteStarts: seq[int], byteEnds: seq[int]] =
        var byteOffset = 0
        for rune in lineText.runes:
          result.runes.add(rune)
          result.byteStarts.add(byteOffset)
          byteOffset += ($rune).len
          result.byteEnds.add(byteOffset)

      proc isCjkLineBreakRune(rune: Rune): bool =
        let cp = rune.uint32
        cp in 0x1100'u32 .. 0x11ff'u32 or cp in 0x2e80'u32 .. 0x30ff'u32 or
          cp in 0x3400'u32 .. 0x4dbf'u32 or cp in 0x4e00'u32 .. 0x9fff'u32 or
          cp in 0xac00'u32 .. 0xd7af'u32 or cp in 0xf900'u32 .. 0xfaff'u32 or
          cp in 0xff65'u32 .. 0xff9f'u32

      proc canBreakAfterRune(rune: Rune): bool =
        if rune.isWhiteSpace:
          return true
        case rune.uint32
        of 0x002d'u32, 0x002f'u32, 0x00ad'u32, 0x058a'u32, 0x05be'u32, 0x1400'u32,
            0x1806'u32, 0x200b'u32, 0x2053'u32, 0x207b'u32, 0x208b'u32, 0x2212'u32,
            0x2e17'u32, 0x2e1a'u32, 0x301c'u32, 0x3030'u32, 0x30a0'u32, 0xfe58'u32,
            0xfe63'u32, 0xff0d'u32:
          true
        of 0x2010'u32 .. 0x2015'u32, 0xfe31'u32 .. 0xfe32'u32:
          true
        else:
          false

      proc nextClusterBoundary(run: hb.ShapedRun, cluster: int): int =
        result = run.textRun.byteEnd
        for shapedGlyph in run.glyphRun.glyphs:
          let glyphCluster = int(shapedGlyph.cluster)
          if glyphCluster > cluster and glyphCluster < result:
            result = glyphCluster

      proc firstRuneIndexInRange(layout: HbLineLayout, startByte, endByte: int): int =
        for i in 0 ..< layout.byteStarts.len:
          if layout.byteEnds[i] > startByte and layout.byteStarts[i] < endByte:
            return i
        return -1

      proc lastRuneIndexInRange(layout: HbLineLayout, startByte, endByte: int): int =
        var i = layout.byteStarts.len - 1
        while i >= 0:
          if layout.byteEnds[i] > startByte and layout.byteStarts[i] < endByte:
            return i
          dec i
        return -1

      proc sourceIsWhitespace(layout: HbLineLayout, startByte, endByte: int): bool =
        let first = firstRuneIndexInRange(layout, startByte, endByte)
        if first < 0:
          return false
        let last = lastRuneIndexInRange(layout, startByte, endByte)
        if last < first:
          return false
        for i in first .. last:
          if not layout.runes[i].isWhiteSpace:
            return false
        true

      proc preferredBreakAfter(layout: HbLineLayout, glyphIndex: int): bool =
        if glyphIndex < 0 or glyphIndex >= layout.glyphs.len:
          return false
        let glyph = layout.glyphs[glyphIndex]
        if layout.sourceIsWhitespace(glyph.sourceStart, glyph.sourceEnd):
          return true

        let lastIdx = lastRuneIndexInRange(layout, glyph.sourceStart, glyph.sourceEnd)
        if lastIdx >= 0:
          let lastRune = layout.runes[lastIdx]
          if canBreakAfterRune(lastRune):
            return true
          if glyphIndex + 1 < layout.glyphs.len:
            let nextGlyph = layout.glyphs[glyphIndex + 1]
            if glyph.sourceEnd == nextGlyph.sourceStart:
              let nextIdx = firstRuneIndexInRange(layout, nextGlyph.sourceStart, nextGlyph.sourceEnd)
              if nextIdx >= 0:
                let nextRune = layout.runes[nextIdx]
                if isCjkLineBreakRune(lastRune) and isCjkLineBreakRune(nextRune):
                  return true
        false

      proc shapeLine(lineText: string): HbLineLayout =
        let decoded = decodeLineRunes(lineText)
        result.runes = decoded.runes
        result.byteStarts = decoded.byteStarts
        result.byteEnds = decoded.byteEnds

        let paragraph = hb.shapeParagraph(context, lineText)
        for run in paragraph.visualRuns:
          if run.typefaceIndex < 0 or run.typefaceIndex >= fontIndices.len:
            continue

          let fi = fontIndices[run.typefaceIndex]
          let scale = hbPixelScale(typefaces[run.typefaceIndex], fontSize)
          for glyph in run.glyphRun.glyphs:
            let cluster = int(glyph.cluster)
            let nextCluster = nextClusterBoundary(run, cluster)
            result.glyphs.add HbGlyphPlacement(
              fi: fi,
              gi: FT_UInt(glyph.codepoint),
              xAdvance: glyph.xAdvance.float32 * scale,
              xOffset: glyph.xOffset.float32 * scale,
              yOffset: -glyph.yOffset.float32 * scale,
              sourceStart: cluster,
              sourceEnd: nextCluster,
              flags: glyph.flags,
            )

      proc buildWrappedLines(layout: HbLineLayout, boxWidth: float32, offset: float32): seq[Slice[int]] =
        ## `offset` is the start of the first line. If nothing fits next to it the first line
        ## is left empty (an empty slice).
        if layout.glyphs.len == 0:
          return
        if boxWidth <= 0.0'f32:
          result.add 0 .. layout.glyphs.high
          return

        var lineStart = 0
        var lineWidth = offset
        var lastBreak = -1
        var lastSafeBreak = -1
        var glyphIndex = 0

        while glyphIndex < layout.glyphs.len:
          let width = abs(layout.glyphs[glyphIndex].xAdvance)
          if (glyphIndex > lineStart or (offset > 0.0'f32 and result.len == 0)) and
              lineWidth + width > boxWidth:
            if offset > 0.0'f32 and result.len == 0 and lastBreak < lineStart and
                not layout.sourceIsWhitespace(layout.glyphs[glyphIndex].sourceStart,
                  layout.glyphs[glyphIndex].sourceEnd):
              # Nothing fits next to the offset, leave the first line empty.
              result.add lineStart .. lineStart - 1
              lineWidth = 0.0'f32
              lastBreak = -1
              lastSafeBreak = -1
              glyphIndex = lineStart
              continue
            let breakIndex =
              if lastBreak >= lineStart and lastBreak < glyphIndex:
                lastBreak
              elif lastSafeBreak >= lineStart and lastSafeBreak < glyphIndex:
                lastSafeBreak
              else:
                glyphIndex - 1

            result.add lineStart .. breakIndex
            lineStart = breakIndex + 1
            lineWidth = 0.0'f32
            lastBreak = -1
            lastSafeBreak = -1
            glyphIndex = lineStart
            continue

          lineWidth += width
          let nextGlyphUnsafeToBreak =
            glyphIndex + 1 < layout.glyphs.len and
            (layout.glyphs[glyphIndex + 1].flags and hbGlyphFlagUnsafeToBreak) != 0'u32
          let breakAfter = not nextGlyphUnsafeToBreak
          let preferredBreak = layout.preferredBreakAfter(glyphIndex)
          let clusterBoundary =
            glyphIndex == layout.glyphs.high or
            layout.glyphs[glyphIndex].sourceStart != layout.glyphs[glyphIndex + 1].sourceStart or
            layout.glyphs[glyphIndex].sourceEnd != layout.glyphs[glyphIndex + 1].sourceEnd

          if breakAfter and clusterBoundary:
            lastSafeBreak = glyphIndex
          if preferredBreak and breakAfter and clusterBoundary:
            lastBreak = glyphIndex
          inc glyphIndex

        if lineStart <= layout.glyphs.high:
          result.add lineStart .. layout.glyphs.high

      var inputLines = text.splitLines()
      if inputLines.len == 0:
        inputLines.add("")

      var lineY: float32 = 0.0'f32
      var maxLineWidth: float32 = 0.0'f32
      var lastLineWidth: float32 = 0.0'f32
      var numLines = 0
      var pendingOffset = max(0.0'f32, firstLineOffset)
      let lineHeight = (asc - desc).float32

      for rawLine in inputLines:
        let layout = shapeLine(rawLine)
        let wrapped = layout.buildWrappedLines(maxWidth, pendingOffset)

        if wrapped.len == 0:
          lineY += lineHeight
          inc numLines
          lastLineWidth = pendingOffset
          arrangement.lineEnds.add pendingOffset
          maxLineWidth = max(maxLineWidth, pendingOffset)
          pendingOffset = 0.0'f32
          continue

        for line in wrapped:
          var penX: float32 = pendingOffset
          pendingOffset = 0.0'f32
          for glyphIndex in line:
            let glyph = layout.glyphs[glyphIndex]
            if glyph.gi != 0:
              arrangement.glyphs.add UiTextArrangementGlyph(
                fontIndex: glyph.fi.int32,
                glyphIndex: glyph.gi.uint32,
                pos: vec2(penX + glyph.xOffset, lineY + asc.float32 + glyph.yOffset),
              )
            penX += glyph.xAdvance

          if penX > maxLineWidth:
            maxLineWidth = penX
          lastLineWidth = penX
          arrangement.lineEnds.add penX
          inc numLines
          lineY += lineHeight

      arrangement.size = vec2(max(0.0'f32, maxLineWidth), max(1.0'f32, lineY))
      arrangement.numLines = numLines.int32
      arrangement.lastLineWidth = lastLineWidth
      arrangement.contentHash = arrangement.glyphs.hash
      return true
    except Exception:
      echo "HarfBuzz shaping failed: ", getCurrentExceptionMsg(), " (textLen=", text.len, ", fontSize=", fontSize, ")"
      return false

proc ftGlyphAdvanceCached(r: var FontRender, fontIndex: int, glyphIndex: FT_UInt, sizeIdx: int): cfloat {.raises: [].} =
  let key = (fontIndex, sizeIdx, glyphIndex)
  if onRaiseQuit(r.glyphAdvanceCache.hasKey(key)):
    try:
      return r.glyphAdvanceCache[key]
    except:
      discard
  if fontIndex < 0 or fontIndex >= r.fonts.len:
    return 0
  let face = r.fonts[fontIndex].face
  if face == nil:
    return 0
  block:
    discard FT_Load_Glyph(face, glyphIndex, r.glyphLoadFlags(r.fonts[fontIndex]))
  let adv = face.glyph.advance.x.cfloat / 64.0
  try:
    r.glyphAdvanceCache[key] = adv
  except:
    discard
  adv

proc measureTextWidthLegacy(r: var FontRender, text: string, fontSize: float32, sizeIdx: int, primaryFont: int): float32 {.raises: [].} =
  prof("measureTextWidthLegacy")
  var widthAcc: cfloat = 0
  var prevGi: FT_UInt = 0
  var prevFi: int = 0
  for ch in text.runes:
    let codepoint = ch.int
    if codepoint < 0:
      prevGi = 0
      prevFi = 0
      continue
    let fi = r.resolveFontIndex(codepoint, sizeIdx, primaryFont)
    if fi < 0 or fi >= r.fonts.len:
      prevGi = 0
      prevFi = 0
      continue
    let face = r.fonts[fi].face
    if face == nil:
      prevGi = 0
      prevFi = 0
      continue
    let gi = FT_Get_Char_Index(face, codepoint.culong)
    if gi != 0:
      widthAcc += r.ftGlyphAdvanceCached(fi, gi, sizeIdx)
      if prevGi != 0 and prevFi == fi:
        var kern = FT_Vector()
        discard FT_Get_Kerning(face, prevGi, gi, FT_UInt(0), kern)
        widthAcc += kern.x.cfloat / 64.0
    prevGi = gi
    prevFi = fi
  widthAcc.float32

proc buildArrangementGlyphsAt(r: var FontRender, text: openArray[char], sizeIdx: int, asc: cfloat, offsetX, offsetY: cfloat, result: var UiTextArrangement, primaryFont: int) {.raises: [].} =
  prof("buildArrangementGlyphsAt")
  var xpos: cfloat = offsetX
  var prevGi: FT_UInt = 0
  var prevFi = -1
  for ch in text.runes:
    let codepoint = ch.int
    if codepoint < 0:
      prevGi = 0
      prevFi = -1
      continue
    let fi = r.resolveFontIndex(codepoint, sizeIdx, primaryFont)
    if fi < 0 or fi >= r.fonts.len:
      prevGi = 0
      prevFi = -1
      continue
    let face = r.fonts[fi].face
    if face == nil:
      prevGi = 0
      prevFi = -1
      continue
    let gi = FT_Get_Char_Index(face, codepoint.culong)
    if gi == 0:
      prevGi = 0
      prevFi = -1
      continue
    if prevGi != 0 and prevFi == fi:
      var kern = FT_Vector()
      discard FT_Get_Kerning(face, prevGi, gi, FT_UInt(0), kern)
      xpos += kern.x.cfloat / 64.0
    result.glyphs.add UiTextArrangementGlyph(
      fontIndex: fi.int32,
      glyphIndex: gi.uint32,
      pos: vec2(xpos.float32, (asc + offsetY).float32),
    )
    xpos += r.ftGlyphAdvanceCached(fi, gi, sizeIdx)
    prevGi = gi
    prevFi = fi

proc buildArrangementLegacy(r: var FontRender, text: string, sizeIdx: int,
    asc, desc: cfloat, maxWidth: float32, arrangement: var UiTextArrangement,
    primaryFont: int, firstLineOffset: float32 = 0.0'f32) {.raises: [].} =
  type LegacyGlyph = object
    rune: Rune
    fontIndex: int
    glyphIndex: FT_UInt
    advance: cfloat

  proc canBreakAfter(rune: Rune): bool {.inline.} =
    if rune.isWhiteSpace:
      return true
    case rune.uint32
    of 0x002d'u32, 0x002f'u32, 0x00ad'u32, 0x058a'u32, 0x05be'u32, 0x1400'u32,
        0x1806'u32, 0x200b'u32, 0x2053'u32, 0x207b'u32, 0x208b'u32, 0x2212'u32,
        0x2e17'u32, 0x2e1a'u32, 0x301c'u32, 0x3030'u32, 0x30a0'u32, 0xfe58'u32,
        0xfe63'u32, 0xff0d'u32:
      true
    of 0x2010'u32 .. 0x2015'u32, 0xfe31'u32 .. 0xfe32'u32:
      true
    else:
      false

  proc isCjk(rune: Rune): bool {.inline.} =
    let codepoint = rune.uint32
    codepoint in 0x1100'u32 .. 0x11ff'u32 or codepoint in 0x2e80'u32 .. 0x30ff'u32 or
      codepoint in 0x3400'u32 .. 0x4dbf'u32 or codepoint in 0x4e00'u32 .. 0x9fff'u32 or
      codepoint in 0xac00'u32 .. 0xd7af'u32 or codepoint in 0xf900'u32 .. 0xfaff'u32 or
      codepoint in 0xff65'u32 .. 0xff9f'u32

  proc kerning(renderer: var FontRender, left, right: LegacyGlyph): cfloat {.inline.} =
    if left.glyphIndex == 0 or right.glyphIndex == 0 or
        left.fontIndex != right.fontIndex or right.fontIndex < 0 or
        right.fontIndex >= renderer.fonts.len:
      return 0
    let face = renderer.fonts[right.fontIndex].face
    if face == nil:
      return 0
    var kern = FT_Vector()
    discard FT_Get_Kerning(face, left.glyphIndex,
      right.glyphIndex, FT_UInt(0), kern)
    kern.x.cfloat / 64.0

  proc emitLine(renderer: var FontRender, glyphs: seq[LegacyGlyph], first, last: int,
      baselineY, startX: cfloat, output: var UiTextArrangement): cfloat =
    var penX: cfloat = startX
    var previous = LegacyGlyph(fontIndex: -1)
    for glyphIndex in first .. last:
      let glyph = glyphs[glyphIndex]
      penX += kerning(renderer, previous, glyph)
      if glyph.glyphIndex != 0:
        output.glyphs.add UiTextArrangementGlyph(
          fontIndex: glyph.fontIndex.int32,
          glyphIndex: glyph.glyphIndex.uint32,
          pos: vec2(penX.float32, baselineY.float32),
        )
        penX += glyph.advance
      previous = glyph
    penX

  assert maxWidth == maxWidth, "legacy text maxWidth must not be NaN"
  let lineHeight = asc - desc
  var lineY: cfloat = 0
  var maxLineWidth: cfloat = 0
  var lastLineWidth: cfloat = 0
  var numLines = 0
  # Only the first line of the text starts at the offset.
  var pendingOffset: cfloat = max(0.0'f32, firstLineOffset).cfloat
  var hasOverwideGlyphLine = false
  var inputLines = text.splitLines()
  if inputLines.len == 0:
    inputLines.add("")

  for rawLine in inputLines:
    var glyphs: seq[LegacyGlyph] = @[]
    for rune in rawLine.runes:
      let fontIndex = r.resolveFontIndex(rune.int, sizeIdx, primaryFont)
      var glyphIndex: FT_UInt = 0
      if fontIndex >= 0 and fontIndex < r.fonts.len:
        let face = r.fonts[fontIndex].face
        if face != nil:
          glyphIndex = FT_Get_Char_Index(face, rune.int.culong)
      let advance =
        if glyphIndex != 0:
          r.ftGlyphAdvanceCached(fontIndex, glyphIndex, sizeIdx)
        else:
          0
      glyphs.add LegacyGlyph(
        rune: rune,
        fontIndex: fontIndex,
        glyphIndex: glyphIndex,
        advance: advance,
      )

    if glyphs.len == 0:
      lineY += lineHeight
      inc numLines
      lastLineWidth = pendingOffset
      arrangement.lineEnds.add pendingOffset.float32
      maxLineWidth = max(maxLineWidth, pendingOffset)
      pendingOffset = 0
      continue

    var lineStart = 0
    while lineStart < glyphs.len:
      var lineEnd = lineStart
      var lineWidth: cfloat = pendingOffset
      var lastBreak = -1
      var previous = LegacyGlyph(fontIndex: -1)

      while lineEnd < glyphs.len:
        let glyph = glyphs[lineEnd]
        let nextWidth = lineWidth + kerning(r, previous, glyph) + glyph.advance
        if maxWidth > 0.0'f32 and (lineEnd > lineStart or pendingOffset > 0) and nextWidth > maxWidth:
          break
        lineWidth = nextWidth
        if canBreakAfter(glyph.rune) or
            (lineEnd + 1 < glyphs.len and isCjk(glyph.rune) and isCjk(glyphs[lineEnd + 1].rune)):
          lastBreak = lineEnd
        previous = glyph
        inc lineEnd

      if pendingOffset > 0 and lineEnd < glyphs.len and lastBreak < lineStart and
          (lineEnd == lineStart or not glyphs[lineEnd].rune.isWhiteSpace):
        # Nothing fits next to the offset, leave the first line empty.
        lineY += lineHeight
        inc numLines
        lastLineWidth = 0
        arrangement.lineEnds.add pendingOffset.float32
        maxLineWidth = max(maxLineWidth, pendingOffset)
        pendingOffset = 0
        while lineStart < glyphs.len and glyphs[lineStart].rune.isWhiteSpace:
          inc lineStart
        continue

      var nextLineStart = lineEnd
      if lineEnd < glyphs.len:
        if lastBreak >= lineStart:
          assert lastBreak < lineEnd, "legacy text break must be inside the measured line"
          if glyphs[lastBreak].rune.isWhiteSpace and lastBreak > lineStart:
            lineEnd = lastBreak
          else:
            lineEnd = lastBreak + 1
          nextLineStart = lastBreak + 1
        elif lineEnd > lineStart and glyphs[lineEnd].rune.isWhiteSpace:
          nextLineStart = lineEnd + 1
        elif lineEnd == lineStart:
          inc lineEnd
          nextLineStart = lineEnd

        while nextLineStart < glyphs.len and glyphs[nextLineStart].rune.isWhiteSpace:
          inc nextLineStart

      assert lineEnd > lineStart and lineEnd <= glyphs.len,
        "legacy text wrapping must emit a non-empty in-bounds line"
      assert nextLineStart >= lineEnd and nextLineStart <= glyphs.len,
        "legacy text continuation must advance past the emitted line"
      let width = emitLine(r, glyphs, lineStart, lineEnd - 1, lineY + asc, pendingOffset, arrangement)
      pendingOffset = 0
      let singleOverwideGlyph =
        lineEnd == lineStart + 1 and glyphs[lineStart].advance > maxWidth
      hasOverwideGlyphLine = hasOverwideGlyphLine or singleOverwideGlyph
      assert maxWidth <= 0.0'f32 or width <= maxWidth + 0.01'f32 or singleOverwideGlyph,
        "legacy text line exceeds maxWidth without an overwide glyph"
      maxLineWidth = max(maxLineWidth, width)
      lastLineWidth = width
      arrangement.lineEnds.add width.float32
      inc numLines
      lineY += lineHeight
      lineStart = nextLineStart

  arrangement.size = vec2(max(0.0'f32, maxLineWidth.float32), max(1.0'f32, lineY.float32))
  arrangement.numLines = numLines.int32
  arrangement.lastLineWidth = lastLineWidth.float32
  assert maxWidth <= 0.0'f32 or arrangement.size.x <= maxWidth + 0.01'f32 or
    hasOverwideGlyphLine,
    "legacy text arrangement width must reflect its emitted lines"
  arrangement.contentHash = arrangement.glyphs.hash

proc mixTextMeshHash(state: var uint64, value: uint64) {.inline, raises: [].} =
  state = (state xor value) * 1099511628211'u64

proc mixTextMeshHash(state: var uint64, value: float32) {.inline, raises: [].} =
  state.mixTextMeshHash(cast[uint32](value).uint64)

proc textMeshFlagsBits(flags: FontRenderFlags): uint64 {.inline, raises: [].} =
  result = 0
  if FontRenderFlag.SubpixelPhasing in flags:
    result = result or 1'u64
  if FontRenderFlag.PixelSnapping in flags:
    result = result or 2'u64
  if FontRenderFlag.LcdSubpixel in flags:
    result = result or 4'u64

proc textMeshCacheKey(arrangement: UiTextArrangement, pos, screenOffset: Vec2,
    color: UiColor, transform: UiAffine2, flags: FontRenderFlags,
    mode: UiTextRenderMode, snap: UiTextSnap): uint64 {.raises: [].} =
  result = 14695981039346656037'u64
  result.mixTextMeshHash(snap.x.uint64 * 4 + snap.y.uint64)
  result.mixTextMeshHash(snap.xSteps.uint64 * 256 + snap.ySteps.uint64)
  result.mixTextMeshHash(arrangement.fontSize)
  result.mixTextMeshHash(arrangement.contentHash.uint64)
  result.mixTextMeshHash(textFlagBits(arrangement.textFlags))
  result.mixTextMeshHash(pos.x)
  result.mixTextMeshHash(pos.y)
  result.mixTextMeshHash(screenOffset.x)
  result.mixTextMeshHash(screenOffset.y)
  if mode == UiTextRenderMode.Gray:
    result.mixTextMeshHash(color.r)
    result.mixTextMeshHash(color.g)
    result.mixTextMeshHash(color.b)
  # LCD meshes carry coverage scaled by the text alpha; the RGB color moves
  # to per-draw blend constants, so meshes are shared across text colors.
  result.mixTextMeshHash(color.a)
  result.mixTextMeshHash(transform.m00)
  result.mixTextMeshHash(transform.m01)
  result.mixTextMeshHash(transform.m10)
  result.mixTextMeshHash(transform.m11)
  result.mixTextMeshHash(transform.tx)
  result.mixTextMeshHash(transform.ty)
  result.mixTextMeshHash(flags.textMeshFlagsBits)
  result.mixTextMeshHash(mode.uint64)
  result.mixTextMeshHash(arrangement.glyphs.len.uint64)

proc cachedTextMesh(r: var FontRender, key: uint64, arrangement: UiTextArrangement,
    pos, screenOffset: Vec2, color: UiColor, transform: UiAffine2): TextMesh {.raises: [].} =
  prof("cachedTextMesh")
  result = TextMesh()
  if r.textMeshCache.hasKey(key):
    let entry = r.textMeshCache.getOrQuit(key)
    if entry.complete or entry.lastUsedTick == r.textMeshCacheTick:
      entry.lastUsedTick = r.textMeshCacheTick
      # Move-to-front: unlink entry, then reinsert it right after head
      # (head = MRU, so the touched entry becomes the new MRU).
      if entry != r.textMeshLruHead:
        let head = r.textMeshLruHead
        if head != nil:
          entry.next.prev = entry.prev
          entry.prev.next = entry.next
          entry.next = head.next
          entry.prev = head
          head.next.prev = entry
          head.next = entry
          r.textMeshLruHead = entry
      if entry.vertices.len > 0:
        result.data = cast[ptr UncheckedArray[TextMeshVertex]](entry.vertices[0].addr)
        result.count = entry.vertices.len
      else:
        result.data = nil
        result.count = 0

proc storeTextMesh(r: var FontRender, key: uint64, arrangement: UiTextArrangement,
    pos, screenOffset: Vec2, color: UiColor, transform: UiAffine2,
    vertices: seq[TextMeshVertex], complete: bool): TextMesh {.raises: [].} =
  prof("storeTextMesh")
  result = TextMesh()

  if r.textMeshCache.hasKey(key):
    let entry = r.textMeshCache.getOrQuit(key)
    entry.arrangement = arrangement
    entry.pos = pos
    entry.screenOffset = screenOffset
    entry.color = color
    entry.transform = transform
    entry.flags = r.flags
    entry.vertices = vertices
    entry.lastUsedTick = r.textMeshCacheTick
    entry.complete = complete

    if entry != r.textMeshLruHead:
      let head = r.textMeshLruHead
      if head != nil:
        entry.prev.next = entry.next
        entry.next.prev = entry.prev
        entry.next = head.next
        entry.prev = head
        head.next.prev = entry
        head.next = entry
        r.textMeshLruHead = entry

    if entry.vertices.len > 0:
      result.data = cast[ptr UncheckedArray[TextMeshVertex]](entry.vertices[0].addr)
      result.count = entry.vertices.len
    return

  var entry = TextMeshCacheEntry(
    key: key,
    arrangement: arrangement,
    pos: pos,
    screenOffset: screenOffset,
    color: color,
    transform: transform,
    flags: r.flags,
    vertices: vertices,
    lastUsedTick: r.textMeshCacheTick,
    complete: complete,
  )
  r.textMeshCache[key] = entry

  # Insert new entry as the MRU: link it between head and head.next.
  let head = r.textMeshLruHead
  if head == nil:
    entry.next = entry
    entry.prev = entry
    r.textMeshLruHead = entry
  else:
    entry.next = head.next
    entry.prev = head
    head.next.prev = entry
    head.next = entry
    r.textMeshLruHead = entry

  if entry.vertices.len > 0:
    result.data = cast[ptr UncheckedArray[TextMeshVertex]](
      entry.vertices[0].addr)
    result.count = entry.vertices.len

func lcdPlacementOk(transform: UiAffine2, screenOffset: Vec2): bool {.inline, raises: [].} =
  # LCD coverage is aligned to the screen's subpixel grid, so only
  # translation-only transforms qualify, and the final quad corners must land
  # on integer pixels. Screen-space snapping guarantees that when the snap
  # offset equals the transform translation, or when both are integers.
  const eps = 1e-5'f32
  if abs(transform.m00 - 1.0'f32) > eps or abs(transform.m11 - 1.0'f32) > eps or
      abs(transform.m01) > eps or abs(transform.m10) > eps:
    return false
  (abs(screenOffset.x - transform.tx) <= eps and
      abs(screenOffset.y - transform.ty) <= eps) or
    (abs(screenOffset.x) <= eps and abs(screenOffset.y) <= eps and
      abs(transform.tx - round(transform.tx)) <= eps and
      abs(transform.ty - round(transform.ty)) <= eps)

proc buildTextMesh*(r: var FontRender, arrangement: UiTextArrangement,
  pos, screenOffset: Vec2, color: UiColor, transform: UiAffine2,
  mode: UiTextRenderMode = UiTextRenderMode.Gray,
  snap: UiTextSnap = UiTextSnap()): TextMesh {.raises: [].} =
  if arrangement.glyphs.len == 0:
    return TextMesh()

  # Resolve the effective per-draw mode. LCD requires the opt-in flag,
  # pixel-grid placement, and no color (emoji) glyphs: their texels carry
  # real color instead of coverage and cannot use the coverage blend state.
  var mode = mode
  if mode != UiTextRenderMode.Gray:
    if FontRenderFlag.LcdSubpixel notin r.flags or
        snap.x == UiTextSnapMode.Free or snap.y == UiTextSnapMode.Free or
        not lcdPlacementOk(transform, screenOffset) or arrangement.hasGlyphColors:
      mode = UiTextRenderMode.Gray
    else:
      for glyph in arrangement.glyphs:
        let fontIndex = glyph.fontIndex.int
        if fontIndex >= 0 and fontIndex < r.fonts.len and
            r.fonts[fontIndex].hasColor:
          mode = UiTextRenderMode.Gray
          break

  let cacheKey = textMeshCacheKey(arrangement, pos, screenOffset, color, transform, r.flags, mode, snap)
  result = r.cachedTextMesh(cacheKey, arrangement, pos, screenOffset, color, transform)
  if result.data != nil:
    result.mode = mode
    return

  prof("buildTextMesh")
  var vertices = newSeq[TextMeshVertex](arrangement.glyphs.len * 6)
  let ipw = 1.0'f32 / r.fontAtlasWidth.float32
  let iph = 1.0'f32 / r.fontAtlasHeight.float32
  var vertexIndex = 0
  var complete = true
  # LCD vertices carry coverage scaled by the text alpha in RGB and the
  # scalar coverage times alpha in A; the straight RGB text color is supplied
  # per draw through blend constants instead.
  let baseVertexColor = if mode == UiTextRenderMode.Gray: color
    else: UiColor(r: color.a, g: color.a, b: color.a, a: color.a)

  template glyphSize(glyph: UiTextArrangementGlyph): int =
    if glyph.fontSize > 0.0'f32: glyph.fontSize.int else: arrangement.fontSize.int

  template glyphFlags(glyph: UiTextArrangementGlyph): UiTextFlags =
    if glyph.fontSize > 0.0'f32: glyph.textFlags else: arrangement.textFlags

  template emitGlyph(glyph: UiTextArrangementGlyph, packed: ptr PackedChar, x0, y0: float32,
      padX, padY: float32) =
    let vertexColor = if glyph.hasColor:
      UiColor(r: glyph.color.r, g: glyph.color.g, b: glyph.color.b, a: glyph.color.a * color.a)
    else:
      baseVertexColor
    # A glyph on a free axis is resampled at a fractional offset, so it can touch one
    # pixel beyond its bitmap; extend the quad (and UVs) into the atlas's zero padding.
    let x1 = x0 + (packed.xoff2 - packed.xoff) + padX
    let y1 = y0 + (packed.yoff2 - packed.yoff) + padY
    let qx0 = x0 - padX
    let qy0 = y0 - padY
    let uv0 = vec2((packed.x0.float32 - padX) * ipw, (packed.y0.float32 - padY) * iph)
    let uv1 = vec2((packed.x1.float32 + padX) * ipw, (packed.y1.float32 + padY) * iph)

    let p0 = transform * vec2(qx0, qy0)
    let p1 = transform * vec2(x1, qy0)
    let p2 = transform * vec2(x1, y1)
    let p3 = transform * vec2(qx0, y1)

    vertices[vertexIndex + 0] = TextMeshVertex(pos: p0, uv: vec2(uv0.x, uv0.y), color: vertexColor)
    vertices[vertexIndex + 1] = TextMeshVertex(pos: p1, uv: vec2(uv1.x, uv0.y), color: vertexColor)
    vertices[vertexIndex + 2] = TextMeshVertex(pos: p2, uv: vec2(uv1.x, uv1.y), color: vertexColor)
    vertices[vertexIndex + 3] = TextMeshVertex(pos: p0, uv: vec2(uv0.x, uv0.y), color: vertexColor)
    vertices[vertexIndex + 4] = TextMeshVertex(pos: p2, uv: vec2(uv1.x, uv1.y), color: vertexColor)
    vertices[vertexIndex + 5] = TextMeshVertex(pos: p3, uv: vec2(uv0.x, uv1.y), color: vertexColor)
    vertexIndex += 6

  # Resolve per-axis placement. Unset axes follow the global font flags. LCD
  # always needs whole-pixel placement; an LCD mesh with an unset axis that
  # would otherwise be free is pixel snapped (explicit Free already fell back
  # to Gray above).
  let lcd = mode != UiTextRenderMode.Gray
  var xMode = snap.x
  if xMode == UiTextSnapMode.Inherit:
    xMode =
      if FontRenderFlag.SubpixelPhasing in r.flags: UiTextSnapMode.Subpixel
      elif FontRenderFlag.PixelSnapping in r.flags: UiTextSnapMode.Pixel
      else: UiTextSnapMode.Free
  var yMode = snap.y
  if yMode == UiTextSnapMode.Inherit:
    yMode =
      if {FontRenderFlag.SubpixelPhasing, FontRenderFlag.PixelSnapping} * r.flags != {}:
        UiTextSnapMode.Pixel
      else: UiTextSnapMode.Free
  if lcd:
    if xMode == UiTextSnapMode.Free: xMode = UiTextSnapMode.Pixel
    if yMode == UiTextSnapMode.Free: yMode = UiTextSnapMode.Pixel

  # Subpixel axes use raster phases: the outline is shifted before rasterization
  # (and LCD filtering) while quads stay on integer screen pixels sampled 1:1.
  func stepCount(steps: uint8, default: int): int =
    if steps == 0: default else: min(steps.int, glyphMaxSubpixelSteps)
  let stepsX = stepCount(snap.xSteps, glyphSubpixelPhases)
  let stepsY = stepCount(snap.ySteps, glyphSubpixelPhasesY)
  for glyph in arrangement.glyphs:
    let fontIndex = glyph.fontIndex.int
    let glyphIndex = FT_UInt(glyph.glyphIndex)
    let gSize = glyphSize(glyph)
    let gFlags = glyphFlags(glyph)
    var shiftX = 0
    var shiftY = 0
    var integerPenX = 0
    var integerPenY = 0
    if xMode == UiTextSnapMode.Subpixel:
      let target = round((pos.x + glyph.pos.x + screenOffset.x) * stepsX.float32).int
      integerPenX = floor(target.float32 / stepsX.float32).int
      shiftX = (target - integerPenX * stepsX) * 64 div stepsX
    if yMode == UiTextSnapMode.Subpixel:
      # Snap the node origin, then add the whole-pixel baseline offset, so text keeps a
      # fixed vertical relation to siblings that snap their own origin (icons).
      let target = round((pos.y + screenOffset.y) * stepsY.float32).int +
        round(glyph.pos.y).int * stepsY
      integerPenY = floor(target.float32 / stepsY.float32).int
      shiftY = (target - integerPenY * stepsY) * 64 div stepsY
    r.packFontGlyphOnDemand(fontIndex, glyphIndex, gSize, shiftX, shiftY, gFlags, lcd = lcd)
    let packed = r.getPackedGlyphPtr(fontIndex, glyphIndex, gSize, shiftX, shiftY, gFlags, lcd = lcd)
    if packed == nil:
      complete = false
      continue
    if packed.x0 == packed.x1 or packed.y0 == packed.y1:
      continue

    let x0 = case xMode
      of UiTextSnapMode.Subpixel: integerPenX.float32 - screenOffset.x + packed.xoff
      of UiTextSnapMode.Pixel:
        round(pos.x + glyph.pos.x + screenOffset.x + packed.xoff) - screenOffset.x
      else: pos.x + glyph.pos.x + packed.xoff
    let y0 = case yMode
      of UiTextSnapMode.Subpixel: integerPenY.float32 - screenOffset.y + packed.yoff
      of UiTextSnapMode.Pixel:
        round(pos.y + screenOffset.y) + round(glyph.pos.y) + packed.yoff - screenOffset.y
      else: pos.y + glyph.pos.y + packed.yoff
    let padX = if xMode == UiTextSnapMode.Free: 1.0'f32 else: 0.0'f32
    let padY = if yMode == UiTextSnapMode.Free: 1.0'f32 else: 0.0'f32
    emitGlyph(glyph, packed, x0, y0, padX, padY)

  vertices.setLen(vertexIndex)
  result = r.storeTextMesh(cacheKey, arrangement, pos, screenOffset, color, transform,
    vertices, complete)
  result.mode = mode

proc arrangeText*(r: var FontRender, text: openArray[char], fontSize: float32, fontId: FontId, maxWidth: float32 = -1.0'f32, textFlags: UiTextFlags = {}, layout: UiTextLayoutOptions = UiTextLayoutOptions()): UiTextArrangement {.raises: [].} =
  ## `layout.firstLineOffset` starts the first line at that x position (and shrinks its available
  ## width), so text can continue after the end of a preceding run. `layout.lineHeight` and
  ## `layout.baseline` override the font's line metrics. See `UiTextArrangement.lastLineWidth`
  ## and `numLines`.
  prof("arrangeText")
  let firstLineOffset = max(0.0'f32, layout.firstLineOffset)
  result = UiTextArrangement(
    fontSize: fontSize,
    textFlags: textFlags,
    firstLineOffset: firstLineOffset,
    numLines: 1,
    lastLineWidth: firstLineOffset,
  )

  if r.fonts.len == 0:
    return

  let baseFont = if fontId.int >= 0 and fontId.int < r.fonts.len: fontId else: 0'i16
  let primaryFont = r.styledFontId(baseFont, textFlags).int

  let sizeIdx = fontSize.int
  r.ftSetupSize(sizeIdx)
  var (asc, desc) = r.ftAscentDescent(primaryFont)
  if layout.lineHeight > 0.0'f32:
    if layout.baseline > 0.0'f32:
      asc = layout.baseline.cfloat
    desc = asc - layout.lineHeight.cfloat
  result.ascent = asc.float32
  result.descent = desc.float32
  result.size.y = (asc - desc).float32

  let textString = newStringOfCap(text.len)
  var textOwned = textString
  for ch in text:
    textOwned.add(ch)

  when useHarfbuzz:
    if r.tryBuildArrangementWithHarfBuzz(textOwned, fontSize, sizeIdx, asc, desc, result, primaryFont, maxWidth, firstLineOffset):
      return

  r.buildArrangementLegacy(textOwned, sizeIdx, asc, desc, maxWidth, result, primaryFont, firstLineOffset)

type StyledSegment = object
  first, last: int
  fontId: FontId
  fontSize: float32
  flags: UiTextFlags
  hasColor: bool
  color: UiColor
  underlineColor: UiColor
  hasUnderlineColor: bool
  underlineThickness: float32

proc snapToRune(text: openArray[char], i: int): int =
  var p = clamp(i, 0, text.len)
  while p < text.len and (text[p].uint8 and 0xC0'u8) == 0x80'u8:
    inc p
  p

proc arrangeStyledText*(r: var FontRender, text: openArray[char], fontSize: float32, fontId: FontId,
    maxWidth: float32, textFlags: UiTextFlags, layout: UiTextLayoutOptions,
    runs: openArray[UiTextStyleRun], sizeScale: float32 = 1.0'f32): UiTextArrangement {.raises: [].} =
  ## Arranges `text` with `runs` overriding font, size, color and flags of byte ranges. The result
  ## is a single arrangement: all glyphs share one line grid (tallest ascent/descent of any run),
  ## carry their own size/flags/color, and underline/strikethrough are in `decorations`.
  ## `sizeScale` multiplies the font sizes of the runs (`fontSize` must already be scaled).
  prof("arrangeStyledText")
  # Boundaries snapped to rune starts.
  var cuts: seq[int] = @[0, text.len]
  for run in runs:
    if run.length <= 0: continue
    cuts.add snapToRune(text, run.start.int)
    cuts.add snapToRune(text, run.start.int + run.length.int)
  cuts.sort()

  var segments: seq[StyledSegment] = @[]
  for ci in 0 ..< cuts.len - 1:
    let first = cuts[ci]
    let last = cuts[ci + 1]
    if last <= first: continue
    var seg = StyledSegment(first: first, last: last, fontId: fontId, fontSize: fontSize, flags: textFlags)
    for run in runs:
      if run.length <= 0: continue
      let rs = snapToRune(text, run.start.int)
      let re = snapToRune(text, run.start.int + run.length.int)
      if first < rs or last > re: continue
      if UiTextStyleField.Font in run.fields: seg.fontId = run.fontId
      if UiTextStyleField.FontSize in run.fields and run.fontSize > 0.0'f32:
        seg.fontSize = run.fontSize * sizeScale
      if UiTextStyleField.Color in run.fields:
        seg.hasColor = true
        seg.color = run.color
      if UiTextStyleField.UnderlineColor in run.fields:
        seg.hasUnderlineColor = true
        seg.underlineColor = run.underlineColor
      if UiTextStyleField.UnderlineThickness in run.fields:
        seg.underlineThickness = run.underlineThickness
      seg.flags = (seg.flags + run.addFlags) - run.removeFlags
    segments.add seg

  let firstLineOffset = max(0.0'f32, layout.firstLineOffset)
  result = UiTextArrangement(fontSize: fontSize, textFlags: textFlags,
    firstLineOffset: firstLineOffset, numLines: 1, lastLineWidth: firstLineOffset)
  if r.fonts.len == 0 or segments.len == 0:
    return

  # Shared line grid.
  var asc = -1.0e9'f32
  var desc = 1.0e9'f32
  if layout.lineHeight > 0.0'f32:
    asc = if layout.baseline > 0.0'f32: layout.baseline else: 0.0'f32
    desc = asc - layout.lineHeight
    if layout.baseline <= 0.0'f32:
      for seg in segments:
        let baseFont = if seg.fontId.int >= 0 and seg.fontId.int < r.fonts.len: seg.fontId else: 0'i16
        r.ftSetupSize(seg.fontSize.int)
        asc = max(asc, r.ftAscentDescent(r.styledFontId(baseFont, seg.flags).int).asc.float32)
      desc = asc - layout.lineHeight
  else:
    for seg in segments:
      let baseFont = if seg.fontId.int >= 0 and seg.fontId.int < r.fonts.len: seg.fontId else: 0'i16
      r.ftSetupSize(seg.fontSize.int)
      let (a, d) = r.ftAscentDescent(r.styledFontId(baseFont, seg.flags).int)
      asc = max(asc, a.float32)
      desc = min(desc, d.float32)
  let lineHeight = asc - desc
  result.ascent = asc
  result.descent = desc
  let segLayout = UiTextLayoutOptions(lineHeight: lineHeight, baseline: asc)

  var lineIndex = 0
  var xOffset = firstLineOffset
  var maxWidth2 = 0.0'f32
  for si in 0 ..< segments.len:
    let seg = segments[si]
    var opts = segLayout
    opts.firstLineOffset = xOffset
    let part = r.arrangeText(text.toOpenArray(seg.first, seg.last - 1), seg.fontSize, seg.fontId,
      maxWidth, seg.flags, opts)
    let yShift = lineIndex.float32 * lineHeight
    for g in part.glyphs:
      var glyph = g
      glyph.pos.y += yShift
      glyph.fontSize = seg.fontSize
      glyph.textFlags = seg.flags
      if seg.hasColor:
        glyph.hasColor = true
        glyph.color = seg.color
        result.hasGlyphColors = true
      result.glyphs.add glyph

    let lineCount = max(1, part.lineEnds.len)
    if UiTextFlag.Underline in seg.flags or UiTextFlag.Strikethrough in seg.flags:
      let thickness = max(1.0'f32, round(if seg.underlineThickness > 0.0'f32:
        seg.underlineThickness else: seg.fontSize / 14.0'f32))
      for line in 0 ..< lineCount:
        let x0 = if line == 0: xOffset else: 0.0'f32
        let x1 = if part.lineEnds.len > 0: part.lineEnds[line] else: part.lastLineWidth
        if x1 - x0 <= 0.0'f32:
          continue
        let top = (lineIndex + line).float32 * lineHeight
        let color = if seg.hasUnderlineColor: seg.underlineColor else: seg.color
        let hasColor = seg.hasUnderlineColor or seg.hasColor
        if UiTextFlag.Underline in seg.flags:
          result.decorations.add UiTextDecoration(x0: x0, x1: x1, thickness: thickness,
            y: top + min(max(0.0'f32, lineHeight - thickness), asc + max(1.0'f32, seg.fontSize * 0.05'f32)),
            hasColor: hasColor, color: color)
        if UiTextFlag.Strikethrough in seg.flags:
          result.decorations.add UiTextDecoration(x0: x0, x1: x1, thickness: thickness,
            y: top + asc - seg.fontSize * 0.3'f32 - thickness * 0.5'f32,
            hasColor: hasColor, color: color)

    if part.lineEnds.len > 0:
      if si > 0 and result.lineEnds.len > 0:
        result.lineEnds[result.lineEnds.len - 1] = part.lineEnds[0]
        for li in 1 ..< part.lineEnds.len:
          result.lineEnds.add part.lineEnds[li]
      else:
        for e in part.lineEnds:
          result.lineEnds.add e
    maxWidth2 = max(maxWidth2, part.size.x)
    lineIndex += max(1, part.numLines.int) - 1
    xOffset = part.lastLineWidth
    result.lastLineWidth = part.lastLineWidth

  result.numLines = (lineIndex + 1).int32
  result.size = vec2(maxWidth2, max(1.0'f32, result.numLines.float32 * lineHeight))
  var h: Hash = result.glyphs.hash
  for d in result.decorations:
    h = h xor d.hash
  result.contentHash = h

proc addFontFace*(r: var FontRender, name: string, content: string): FontId {.raises: [].} =
  if cast[pointer](r.fontLibrary) == nil:
    return -1

  if content.len == 0:
    echo "Empty font content"
    return -1

  var entry = LoadedFont()
  entry.name = name
  entry.data.setLen(content.len)
  if content.len > 0:
    copyMem(entry.data[0].addr, readRawData(content), content.len)

  if FT_New_Memory_Face(r.fontLibrary, cast[cstring](entry.data[0].addr), entry.data.len.clong, 0, entry.face) != 0:
    echo "Failed to initialize font face: ", name
    return -1
  let face = entry.face
  if face == nil:
    echo "Failed to initialize font face: ", name
    return -1

  entry.activePixelSize = -1
  entry.hasColor = face.hasColor
  entry.styleVariants = noFontStyleVariants
  if face.family_name != nil:
    entry.family = fontCString(cast[cstring](face.family_name))
  entry.style = 0
  if (face.style_flags.int and FT_STYLE_FLAG_BOLD) != 0:
    entry.style = entry.style or 1
  if (face.style_flags.int and FT_STYLE_FLAG_ITALIC) != 0:
    entry.style = entry.style or 2
  entry.weight = if (entry.style and 1) != 0: 700 else: 400
  let os2 = cast[ptr TT_OS2](FT_Get_Sfnt_Table(face, FT_SFNT_OS2))
  if os2 != nil and os2.usWeightClass > 0:
    entry.weight = os2.usWeightClass.int

  when useHarfbuzz:
    entry.hbReady = false
    try:
      let hbBlob = hb.initBlob(entry.data)
      let hbFace = hb.initFace(hbBlob, 0)
      entry.hbTypeface = hb.initTypeface(hbFace)
      entry.hbReady = not hb.isNil(entry.hbTypeface.font)
    except CatchableError:
      entry.hbReady = false
      echo "HarfBuzz init failed for font: ", name, " - ", getCurrentExceptionMsg()

  r.fonts.add(entry)
  let fontId = r.fonts.high.FontId
  r.registerFontFamilyMember(fontId)
  echo "Loaded font: ", name, " (family: ", r.fonts[fontId].family, ", style: ", r.fonts[fontId].style, ", weight: ", r.fonts[fontId].weight, ")"
  fontId

proc addFontFace*(r: var FontRender, path: string): FontId {.raises: [].} =
  if cast[pointer](r.fontLibrary) == nil:
    return -1
  if not fileExists(path):
    echo "Font file not found: ", path
    return -1

  try:
    let content = readFile(path)
    return r.addFontFace(splitFile(path).name, content)
  except:
    echo "Failed to read font file: ", path
    return -1

proc listFontFaces*(r: FontRender): seq[(string, FontId)] {.raises: [], gcsafe.} =
  result = @[]
  for i in 0 ..< r.fonts.len:
    if r.fonts[i].name != "":
      result.add((r.fonts[i].name, FontId(i)))

proc addFontGroup*(r: var FontRender, fonts: seq[FontId]): FontId {.raises: [].} =
  assert fonts.len > 0
  r.fonts.add(LoadedFont(children: fonts, styleVariants: noFontStyleVariants))
  r.fonts.high.FontId

proc findFont*(r: var FontRender, name: string, flags: UiTextFlags = {}): FontId {.raises: [].} =
  ## Finds a font by face name or family name (case, space and punctuation
  ## insensitive) and returns its variant matching the bold/italic `flags`.
  ## Returns -1 if no font matches.
  for i in 0 ..< r.fonts.len:
    if r.fonts[i].name == name:
      return r.styledFontId(i.FontId, flags)
  let key = normalizedFontName(name)
  if key.len == 0:
    return -1
  for i in 0 ..< r.fonts.len:
    if r.fonts[i].name.len > 0 and normalizedFontName(r.fonts[i].name) == key:
      return r.styledFontId(i.FontId, flags)
  if r.fontFamilies.hasKey(key):
    let variants = r.fontFamilies.getOrQuit(key)
    for variant in variants:
      if variant >= 0:
        return r.styledFontId(variant, flags)
  return -1

proc resetFontAtlas*(r: var FontRender, grow: bool) {.raises: [].} =
  if not r.fontAtlasNeedsReset:
    return

  if grow and r.canGrowFontAtlas():
    let nextSize = r.nextFontAtlasSize()
    r.fontAtlasWidth = nextSize.width
    r.fontAtlasHeight = nextSize.height
  r.fontAtlasPixels = newSeq[uint8](r.fontAtlasWidth * r.fontAtlasHeight * 4)
  r.atlasPackX = 1
  r.atlasPackY = 1
  r.atlasPackRowH = 0
  r.markFullFontAtlasDirty()
  r.fontAtlasNeedsReset = false
  r.fontAtlasNeedsResize = false

  for fontIndex in 0 ..< r.fonts.len:
    r.fonts[fontIndex].sized = FontData()
  r.textMeshCache.clear()
  r.textMeshLruHead = nil   # drop the LRU ring so it can't dangle into stale nodes

proc hinting*(r: FontRender): FontHinting {.inline.} = r.hinting

proc setHinting*(r: var FontRender, hinting: FontHinting) {.raises: [].} =
  ## Changes hinting and invalidates rasterized glyphs and cached advances.
  ## Callers must also drop any text layout/widget caches that depend on advances.
  if r.hinting == hinting:
    return
  r.hinting = hinting
  r.glyphAdvanceCache.clear()
  r.fontAtlasNeedsReset = true
  r.resetFontAtlas(false)

proc init*(r: var FontRender, flags: FontRenderFlags = {
  FontRenderFlag.SubpixelPhasing, FontRenderFlag.PixelSnapping},
  maxFontAtlasSize: int = defaultMaxFontAtlasSize,
  glyphPackingBudgetNs: uint64 = defaultGlyphPackingBudgetNs): bool =
  prof("initFontRenderer")
  r.textMeshCache = initTable[uint64, TextMeshCacheEntry]()
  r.glyphAdvanceCache = initTable[(int, int, FT_UInt), cfloat]()
  r.fontFamilies = initTable[string, array[4, FontId]]()
  r.textMeshLruHead = nil
  r.flags = flags
  r.hinting = FontHinting.Light
  r.glyphPackingBudgetNs = glyphPackingBudgetNs
  r.textMeshCacheCapacity = defaultTextMeshCacheCapacity
  r.beginFontRenderFrame()

  r.maxFontAtlasSize = max(1, maxFontAtlasSize)
  r.fontAtlasWidth = min(defaultFontAtlasSize, r.maxFontAtlasSize)
  r.fontAtlasHeight = min(defaultFontAtlasHeight, r.maxFontAtlasSize)

  r.fontAtlasPixels = newSeq[uint8](r.fontAtlasWidth * r.fontAtlasHeight * 4)
  r.markFullFontAtlasDirty()
  r.fontAtlasNeedsReset = false
  r.fontAtlasNeedsResize = false
  r.atlasPackX = 1
  r.atlasPackY = 1
  r.atlasPackRowH = 0

  if FT_Init_FreeType(r.fontLibrary) != 0:
    echo "Failed to initialize FreeType library"
    return false

  # Prefer FreeType's built-in LCD filtering; when the library was built
  # without FT_CONFIG_OPTION_SUBPIXEL_RENDERING this fails and blitFtLcdGlyph
  # applies the same default filter in software instead.
  r.lcdFilterInFreeType = FT_Library_SetLcdFilter(r.fontLibrary, FT_LCD_FILTER_DEFAULT) == 0

  echo "Initialized font render"

  return true

proc defaultFontRender*(): FontRender =
  result = FontRender(
    textMeshCache: initTable[uint64, TextMeshCacheEntry](),
    glyphAdvanceCache: initTable[(int, int, FT_UInt), cfloat](),
    fontFamilies: initTable[string, array[4, FontId]](),
    textMeshLruHead: nil,
    fontLibrary: FT_Library(nil),
  )

proc addSystemDefaultFonts*(r: var FontRender): bool =
  # todo: other platforms (Linux, macOS, Android, iOS)
  let fonts = @[
    "C:/WINDOWS/Fonts/verdana.ttf",
    "C:/WINDOWS/Fonts/seguiemj.ttf",          # Segoe UI Emoji
    "C:/WINDOWS/Fonts/seguisym.ttf",          # Segoe UI Symbol
    "C:/WINDOWS/Fonts/seguihis.ttf",          # Segoe UI Historic
    "C:/WINDOWS/Fonts/arial.ttf",             # Arial
    "C:/WINDOWS/Fonts/leelawui.ttf",           # Thai: Leelawadee UI
    "C:/WINDOWS/Fonts/malgun.ttf",             # Korean: Malgun Gothic
    "C:/WINDOWS/Fonts/malgunsl.ttf",           # Korean: Malgun Gothic Slim
    "C:/WINDOWS/Fonts/msyh.ttc",               # Microsoft YaHei
    "C:/WINDOWS/Fonts/simsun.ttc",             # SimSun
    "C:/WINDOWS/Fonts/Nirmala.ttf",            # Nirmala
    "C:/WINDOWS/Fonts/NirmalaB.ttf",           # Nirmala Bold
  ]
  for font in fonts:
    discard r.addFontFace(font)

  return r.fonts.len > 0

proc deinit*(r: var FontRender) =
  for i in 0 ..< r.fonts.len:
    let face = r.fonts[i].face
    if face != nil:
      discard FT_Done_Face(face)
      r.fonts[i].face = nil
  if cast[pointer](r.fontLibrary) != nil:
    discard FT_Done_FreeType(r.fontLibrary)
    r.fontLibrary = FT_Library(nil)
  r.fonts.setLen(0)

  r.fontAtlasPixels.setLen(0)
  r.textMeshCache.clear()
  r.textMeshLruHead = nil
  r.glyphAdvanceCache.clear()
  r.fontFamilies.clear()
  r.clearFontAtlasDirty()
