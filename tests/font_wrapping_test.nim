import nuigi/text/fonts
import nuigi/text/font_atlas as atlas
import nuigi/core/vecmath
import nuigi/rendering/mesh
import std/assertions
when defined(nimony):
  import std/syncio
from freetype/freetype import FT_Library

proc lineCount(arrangement: UiTextArrangement): int =
  var baselines: seq[float32] = @[]
  for glyph in arrangement.glyphs:
    var found = false
    for baseline in baselines:
      if abs(baseline - glyph.pos.y) < 0.001'f32:
        found = true
        break
    if not found:
      baselines.add(glyph.pos.y)
  baselines.len

proc requireWithinWidth(arrangement: UiTextArrangement, maxWidth: float32) =
  assert arrangement.size.x <= maxWidth + 0.01'f32

proc testAtlasSizing() =
  var bookkeeping = atlas.FontAtlas()
  bookkeeping.initFontAtlas()
  assert bookkeeping.width == 2048 and bookkeeping.height == 128
  assert bookkeeping.nextFontAtlasSize() == (2048, 256)
  bookkeeping.initFontAtlas(300)
  assert bookkeeping.width == 300 and bookkeeping.height == 128
  bookkeeping.height = 256
  assert bookkeeping.nextFontAtlasSize() == (300, 300)
  bookkeeping.height = 300
  assert not bookkeeping.canGrowFontAtlas()
  bookkeeping.initFontAtlas(64)
  assert bookkeeping.width == 64 and bookkeeping.height == 64
  assert not bookkeeping.canGrowFontAtlas()

  var renderer = FontRender(fontLibrary: FT_Library(nil))
  assert renderer.init(flags = {}, maxFontAtlasSize = 300, glyphPackingBudgetNs = 0)
  defer: renderer.deinit()
  assert renderer.fontAtlasWidth == 300 and renderer.fontAtlasHeight == 128
  assert renderer.nextFontAtlasSize() == (300, 256)

  let fontId = renderer.addFontFace("assets/dontuse/fonts/DejaVuSansMono.ttf")
  assert fontId >= 0
  let tallGlyph = renderer.arrangeText("W", 220, fontId)
  let origin = vec2(0, 0)
  let color = UiColor(r: 1, g: 1, b: 1, a: 1)
  discard renderer.buildTextMesh(tallGlyph, origin, origin, color, identityAffine2())
  assert renderer.fontAtlasNeedsReset and renderer.fontAtlasNeedsResize
  renderer.fontAtlasPixels[0] = 123
  renderer.resetFontAtlas(true)
  assert renderer.fontAtlasWidth == 300 and renderer.fontAtlasHeight == 256
  assert renderer.fontAtlasPixels.len == 300 * 256 * 4
  assert renderer.fontAtlasPixels[0] == 0
  assert renderer.fontAtlasDirtyMaxX == 300 and renderer.fontAtlasDirtyMaxY == 256
  assert renderer.buildTextMesh(tallGlyph, origin, origin, color, identityAffine2()).count > 0
  assert not renderer.fontAtlasNeedsReset

  renderer.fontAtlasNeedsReset = true
  renderer.resetFontAtlas(true)
  assert renderer.fontAtlasWidth == 300 and renderer.fontAtlasHeight == 300
  assert not renderer.canGrowFontAtlas()
  renderer.atlasPackY = 299
  let nextGlyph = renderer.arrangeText("A", 20, fontId)
  discard renderer.buildTextMesh(nextGlyph, origin, origin, color, identityAffine2())
  assert renderer.fontAtlasNeedsReset and not renderer.fontAtlasNeedsResize
  renderer.resetFontAtlas(false)
  assert renderer.fontAtlasWidth == 300 and renderer.fontAtlasHeight == 300

  var wideRenderer = FontRender(fontLibrary: FT_Library(nil))
  assert wideRenderer.init(flags = {}, maxFontAtlasSize = 300, glyphPackingBudgetNs = 0)
  defer: wideRenderer.deinit()
  let wideFontId = wideRenderer.addFontFace("assets/dontuse/fonts/DejaVuSansMono.ttf")
  assert wideFontId >= 0
  let wideGlyph = wideRenderer.arrangeText("W", 600, wideFontId)
  assert wideRenderer.buildTextMesh(wideGlyph, origin, origin, color, identityAffine2()).count == 0
  assert not wideRenderer.fontAtlasNeedsReset and not wideRenderer.fontAtlasNeedsResize
  let pendingGlyph = wideRenderer.arrangeText("W", 220, wideFontId)
  discard wideRenderer.buildTextMesh(pendingGlyph, origin, origin, color, identityAffine2())
  assert wideRenderer.fontAtlasNeedsReset and wideRenderer.fontAtlasNeedsResize
  let otherWideGlyph = wideRenderer.arrangeText("M", 600, wideFontId)
  discard wideRenderer.buildTextMesh(otherWideGlyph, origin, origin, color, identityAffine2())
  assert wideRenderer.fontAtlasNeedsReset and wideRenderer.fontAtlasNeedsResize

proc main() =
  testAtlasSizing()
  var renderer = FontRender(fontLibrary: FT_Library(nil))
  assert renderer.init(flags = {})
  defer: renderer.deinit()
  assert renderer.fontAtlasWidth == 2048 and renderer.fontAtlasHeight == 128

  let fontId = renderer.addFontFace("assets/dontuse/fonts/DejaVuSansMono.ttf")
  assert fontId >= 0

  let fontSize = 20.0'f32
  let unlimited = renderer.arrangeText("hello world", fontSize, fontId)
  let prefix = renderer.arrangeText("hello ", fontSize, fontId)
  let suffix = renderer.arrangeText("world", fontSize, fontId)
  let wrapWidth = max(prefix.size.x, suffix.size.x) + 0.1'f32
  let wrapped = renderer.arrangeText("hello world", fontSize, fontId, wrapWidth)
  assert unlimited.lineCount == 1
  assert wrapped.lineCount == 2
  assert wrapped.size.y > unlimited.size.y
  wrapped.requireWithinWidth(wrapWidth)

  for text in [
      "one two three four five",
      "one  two   three",
      "a bb ccc dddd eeeee",
      "word word word word word word",
    ]:
    for width in [40.0'f32, 60.0'f32, 80.0'f32, 100.0'f32]:
      let stressed = renderer.arrangeText(text, fontSize, fontId, width)
      stressed.requireWithinWidth(width)
      assert stressed.lineCount > 1

  let exactWord = renderer.arrangeText("exact", fontSize, fontId)
  let separatorOverflow = renderer.arrangeText(
    "exact next", fontSize, fontId, exactWord.size.x + 0.01'f32)
  separatorOverflow.requireWithinWidth(exactWord.size.x + 0.01'f32)
  assert separatorOverflow.lineCount == 2

  let oneWideGlyph = renderer.arrangeText("W", fontSize, fontId)
  let hardWrapped = renderer.arrangeText("WWW", fontSize, fontId, oneWideGlyph.size.x + 0.1'f32)
  assert hardWrapped.lineCount == 3

  let explicitLines = renderer.arrangeText("one\ntwo", fontSize, fontId)
  assert explicitLines.lineCount == 2

  assert unlimited.numLines == 1 and abs(unlimited.lastLineWidth - unlimited.size.x) < 0.01'f32
  assert wrapped.numLines == 2

  let offsetWidth = prefix.size.x + suffix.size.x + 0.1'f32
  let offsetText = renderer.arrangeText("world", fontSize, fontId,
    layout = UiTextLayoutOptions(firstLineOffset: 30.0'f32))
  assert offsetText.numLines == 1
  assert abs(offsetText.glyphs[0].pos.x - 30.0'f32) < 0.01'f32
  assert abs(offsetText.lastLineWidth - (30.0'f32 + suffix.size.x)) < 0.01'f32

  # "hello " fits next to the offset, "world" wraps.
  let offsetWrapped = renderer.arrangeText("hello world", fontSize, fontId, offsetWidth,
    layout = UiTextLayoutOptions(firstLineOffset: suffix.size.x))
  assert offsetWrapped.numLines == 2
  assert abs(offsetWrapped.glyphs[0].pos.x - suffix.size.x) < 0.01'f32
  assert abs(offsetWrapped.lastLineWidth - suffix.size.x) < 0.01'f32
  offsetWrapped.requireWithinWidth(offsetWidth)

  # Not even the first word fits, so the first line stays empty.
  let offsetEmptyFirst = renderer.arrangeText("hello world", fontSize, fontId, offsetWidth,
    layout = UiTextLayoutOptions(firstLineOffset: offsetWidth - 1.0'f32))
  assert offsetEmptyFirst.numLines == 2
  assert abs(offsetEmptyFirst.glyphs[0].pos.x) < 0.01'f32
  assert offsetEmptyFirst.glyphs[0].pos.y > unlimited.glyphs[0].pos.y + 1.0'f32
  offsetEmptyFirst.requireWithinWidth(offsetWidth)

  let tall = renderer.arrangeText("hello world", fontSize, fontId, wrapWidth,
    layout = UiTextLayoutOptions(lineHeight: 50.0'f32, baseline: 40.0'f32))
  assert tall.numLines == 2
  assert abs(tall.size.y - 100.0'f32) < 0.01'f32
  assert abs(tall.glyphs[0].pos.y - 40.0'f32) < 0.01'f32
  assert abs(tall.glyphs[^1].pos.y - 90.0'f32) < 0.01'f32

  # let boldId = renderer.addFontFace("assets/dontuse/fonts/DejaVuSansMono-Bold.ttf")
  # let obliqueId = renderer.addFontFace("assets/dontuse/fonts/DejaVuSansMono-Oblique.ttf")
  # assert boldId >= 0 and obliqueId >= 0
  # assert renderer.styledFontId(fontId, {UiTextFlag.Bold}) == boldId
  # assert renderer.styledFontId(fontId, {UiTextFlag.Italic}) == obliqueId
  # assert renderer.styledFontId(fontId, {UiTextFlag.Bold, UiTextFlag.Italic}) == boldId
  # assert renderer.styledFontId(boldId, {}) == boldId
  # assert renderer.findFont("DejaVuSansMono") == fontId
  # assert renderer.findFont("DejaVuSansMono", {UiTextFlag.Bold}) == boldId
  # assert renderer.findFont("DejaVuSansMono-Bold") == boldId
  # assert renderer.findFont("DejaVu Sans Mono", {UiTextFlag.Italic}) == obliqueId
  # assert renderer.findFont("missing font") == -1
  # let boldText = renderer.arrangeText("bold", fontSize, fontId, textFlags = {UiTextFlag.Bold})
  # assert boldText.glyphs.len > 0 and boldText.glyphs[0].fontIndex == boldId.int32
  # let group = renderer.addFontGroup(@[fontId])
  # let boldGroup = renderer.styledFontId(group, {UiTextFlag.Bold})
  # assert boldGroup != group
  # assert renderer.styledFontId(group, {UiTextFlag.Bold}) == boldGroup

  echo "font fallback wrapping tests passed"

main()