## Renders a sample string through the font renderer to PNG files, once with
## plain grayscale antialiasing and once with LCD subpixel rendering
## (FontRenderFlag.LcdSubpixel), so the two can be compared visually.
## The mesh is composited on the CPU with 1:1 texel sampling: grayscale
## coverage lives in the atlas alpha channel, LCD subpixel coverage in the
## atlas RGB channels (one channel per display subpixel).

import nuigi/text/fonts
import nuigi/core/vecmath
import nuigi/rendering/mesh
import std/[assertions, math, dirs, os]
when defined(nimony):
  import std/syncio
else:
  from std/paths import Path
  proc path(s: string): Path {.inline.} = Path(s)
from freetype/freetype import FT_Library

func countSpaces(s: string): int =
  result = 0
  for ch in s:
    if ch == ' ':
      inc result

const
  sampleText = "The quick brown fox jumps over the lazy dog 0123456789"
  fontPath = "assets/fonts/Ubuntu/Ubuntu-Regular.ttf"
  sizes = [14.0'f32, 20.0'f32]
  margin = 12
  lineGap = 14

type
  TestImage = object
    width, height: int
    pixels: seq[uint8] # RGBA, opaque

proc initImage(width, height: int, fill: array[3, uint8]): TestImage =
  var pixels = newSeq[uint8](width * height * 4)
  for i in 0 ..< width * height:
    pixels[i * 4 + 0] = fill[0]
    pixels[i * 4 + 1] = fill[1]
    pixels[i * 4 + 2] = fill[2]
    pixels[i * 4 + 3] = 255'u8
  result = TestImage(width: width, height: height, pixels: pixels)

proc blitImage(dst: var TestImage, src: TestImage, x, y: int) =
  assert x >= 0 and y >= 0
  assert x + src.width <= dst.width and y + src.height <= dst.height
  for row in 0 ..< src.height:
    for col in 0 ..< src.width:
      let di = ((y + row) * dst.width + (x + col)) * 4
      let si = (row * src.width + col) * 4
      for c in 0 ..< 4:
        dst.pixels[di + c] = src.pixels[si + c]

proc compositeMesh(img: var TestImage, r: FontRender, mesh: TextMesh,
    textColor: array[3, int], lcd: bool) =
  ## Software-composites axis-aligned glyph quads from a TextMesh. With
  ## PixelSnapping the quad corners are integers, so each screen pixel maps
  ## to exactly one atlas texel. Grayscale coverage is the texel alpha; LCD
  ## coverage is the texel RGB, one channel per display subpixel.
  let atlasW = r.fontAtlasWidth
  let atlasH = r.fontAtlasHeight
  var i = 0
  while i + 5 < mesh.count:
    let v0 = mesh.data[i + 0]
    let v2 = mesh.data[i + 2]
    i += 6
    let x0 = round(v0.pos.x).int
    let y0 = round(v0.pos.y).int
    let x1 = round(v2.pos.x).int
    let y1 = round(v2.pos.y).int
    if x1 <= x0 or y1 <= y0:
      continue
    let ax0 = round(v0.uv.x * atlasW.float32).int
    let ay0 = round(v0.uv.y * atlasH.float32).int
    let ax1 = round(v2.uv.x * atlasW.float32).int
    let ay1 = round(v2.uv.y * atlasH.float32).int
    assert ax1 - ax0 == x1 - x0
    assert ay1 - ay0 == y1 - y0
    for py in y0 ..< y1:
      for px in x0 ..< x1:
        if px < 0 or py < 0 or px >= img.width or py >= img.height:
          continue
        let ty = ay0 + (py - y0)
        let tx = ax0 + (px - x0)
        let srcIdx = (ty * atlasW + tx) * 4
        let dstIdx = (py * img.width + px) * 4
        for c in 0 ..< 3:
          let cov =
            if lcd: r.fontAtlasPixels[srcIdx + c].int
            else: r.fontAtlasPixels[srcIdx + 3].int
          let dst = img.pixels[dstIdx + c].int
          img.pixels[dstIdx + c] = uint8((dst * (255 - cov) + textColor[c] * cov) div 255)

proc renderSample(r: var FontRender, fontId: FontId, lcd: bool): TestImage =
  var arrangements: seq[UiTextArrangement] = @[]
  var width = 0
  var height = margin
  for size in sizes:
    let arrangement = r.arrangeText(sampleText, size, fontId)
    assert arrangement.glyphs.len > 0
    arrangements.add arrangement
    width = max(width, ceil(arrangement.size.x).int)
    height += ceil(arrangement.size.y).int + lineGap
  height += margin - lineGap
  result = initImage(width + 2 * margin, height, [255'u8, 255, 255])
  let color = UiColor(r: 1, g: 1, b: 1, a: 1)
  var y = margin
  for arrangement in arrangements:
    let mesh = r.buildTextMesh(arrangement, vec2(margin, y), vec2(0), color, identityAffine2(),
      if lcd: UiTextRenderMode.Lcd else: UiTextRenderMode.Gray)
    assert mesh.mode == (if lcd: UiTextRenderMode.Lcd else: UiTextRenderMode.Gray)
    # Spaces have empty bitmaps and emit no quad.
    let visibleGlyphs = arrangement.glyphs.len - countSpaces(sampleText)
    assert mesh.count == visibleGlyphs * 6
    result.compositeMesh(r, mesh, [0, 0, 0], lcd)
    y += ceil(arrangement.size.y).int + lineGap

proc countColorFringes(img: TestImage): int =
  result = 0
  for i in 0 ..< img.width * img.height:
    let r = img.pixels[i * 4 + 0]
    let g = img.pixels[i * 4 + 1]
    let b = img.pixels[i * 4 + 2]
    if r != g or g != b:
      inc result

type LcdQuad = object
  x0, y0, x1, y1: int
  ax0, ay0: int

func lcdQuads(r: FontRender, mesh: TextMesh): seq[LcdQuad] =
  result = @[]
  var i = 0
  while i + 5 < mesh.count:
    let v0 = mesh.data[i + 0]
    let v2 = mesh.data[i + 2]
    i += 6
    let x0 = round(v0.pos.x).int
    let y0 = round(v0.pos.y).int
    let x1 = round(v2.pos.x).int
    let y1 = round(v2.pos.y).int
    if x1 <= x0 or y1 <= y0:
      continue
    result.add LcdQuad(x0: x0, y0: y0, x1: x1, y1: y1,
      ax0: round(v0.uv.x * r.fontAtlasWidth.float32).int,
      ay0: round(v0.uv.y * r.fontAtlasHeight.float32).int)

proc compositeLcdBlendModel(img: var TestImage, r: FontRender, mesh: TextMesh,
    textColor: array[3, int], textAlpha: int, preserveAlpha = false) =
  ## CPU model of the GPU LCD blend state: the fragment is the atlas texel
  ## times vertex color (a, a, a, a), the source color factor is the blend
  ## constant (straight text color) and the destination factor is
  ## ONE_MINUS_SRC_COLOR, applied per channel. Alpha uses ONE /
  ## ONE_MINUS_SRC_ALPHA, or ZERO / ONE when `preserveAlpha` (opaque cache).
  let a = textAlpha.float32 / 255.0'f32
  for quad in r.lcdQuads(mesh):
    for py in quad.y0 ..< quad.y1:
      for px in quad.x0 ..< quad.x1:
        if px < 0 or py < 0 or px >= img.width or py >= img.height:
          continue
        let srcIdx = ((quad.ay0 + (py - quad.y0)) * r.fontAtlasWidth +
          (quad.ax0 + (px - quad.x0))) * 4
        let dstIdx = (py * img.width + px) * 4
        var maxCov = 0
        for c in 0 ..< 3:
          let cov = r.fontAtlasPixels[srcIdx + c].int
          maxCov = max(maxCov, cov)
          # Fragment color = coverage * text alpha (premultiplied coverage).
          let src = cov.float32 / 255.0'f32 * a
          let dst = img.pixels[dstIdx + c].float32 / 255.0'f32
          let outc = textColor[c].float32 / 255.0'f32 * src + dst * (1.0'f32 - src)
          img.pixels[dstIdx + c] = uint8(clamp(round(outc * 255.0'f32), 0.0'f32, 255.0'f32))
        if not preserveAlpha:
          let srcA = maxCov.float32 / 255.0'f32 * a
          let dstA = img.pixels[dstIdx + 3].float32 / 255.0'f32
          let outA = srcA + dstA * (1.0'f32 - srcA)
          img.pixels[dstIdx + 3] = uint8(clamp(round(outA * 255.0'f32), 0.0'f32, 255.0'f32))

proc compositePerChannelReference(img: var TestImage, r: FontRender, mesh: TextMesh,
    textColor: array[3, int], textAlpha: int) =
  ## Target LCD equation over any background B, per channel:
  ## out_c = C_c * (a * cov_c) + B_c * (1 - a * cov_c).
  let a = textAlpha.float32 / 255.0'f32
  for quad in r.lcdQuads(mesh):
    for py in quad.y0 ..< quad.y1:
      for px in quad.x0 ..< quad.x1:
        if px < 0 or py < 0 or px >= img.width or py >= img.height:
          continue
        let srcIdx = ((quad.ay0 + (py - quad.y0)) * r.fontAtlasWidth +
          (quad.ax0 + (px - quad.x0))) * 4
        let dstIdx = (py * img.width + px) * 4
        for c in 0 ..< 3:
          let coverage = r.fontAtlasPixels[srcIdx + c].float32 / 255.0'f32 * a
          let dst = img.pixels[dstIdx + c].float32 / 255.0'f32
          let outc = textColor[c].float32 / 255.0'f32 * coverage + dst * (1.0'f32 - coverage)
          img.pixels[dstIdx + c] = uint8(clamp(round(outc * 255.0'f32), 0.0'f32, 255.0'f32))

proc compositeScalarMax(img: var TestImage, r: FontRender, mesh: TextMesh,
    textColor: array[3, int]) =
  ## The old (incorrect) single-alpha LCD composite: one scalar max coverage
  ## attenuates every destination channel. Kept to prove the per-channel
  ## result differs on colored backgrounds.
  for quad in r.lcdQuads(mesh):
    for py in quad.y0 ..< quad.y1:
      for px in quad.x0 ..< quad.x1:
        if px < 0 or py < 0 or px >= img.width or py >= img.height:
          continue
        let srcIdx = ((quad.ay0 + (py - quad.y0)) * r.fontAtlasWidth +
          (quad.ax0 + (px - quad.x0))) * 4
        let dstIdx = (py * img.width + px) * 4
        let cov = r.fontAtlasPixels[srcIdx + 3].int
        for c in 0 ..< 3:
          let dst = img.pixels[dstIdx + c].int
          img.pixels[dstIdx + c] = uint8((dst * (255 - cov) + textColor[c] * cov) div 255)

proc imagesClose(a, b: TestImage, tolerance: int): bool =
  if a.width != b.width or a.height != b.height:
    return false
  for i in 0 ..< a.pixels.len:
    if abs(a.pixels[i].int - b.pixels[i].int) > tolerance:
      return false
  true

proc testBackgroundCompositing(r: var FontRender, fontId: FontId) =
  ## The blend-constant mechanism must reproduce the per-channel LCD equation
  ## over flat colors (including saturated ones) and for semi-transparent text.
  let arrangement = r.arrangeText("Hamburgefonstiv 0123", 20, fontId)
  assert arrangement.glyphs.len > 0
  let width = ceil(arrangement.size.x).int + 2 * margin
  let height = ceil(arrangement.size.y).int + 2 * margin
  let backgrounds = [
    [255, 255, 255], [0, 0, 0], [128, 128, 128],
    [255, 0, 0], [0, 255, 0], [0, 0, 255], [40, 90, 160]]
  let textColors = [[0, 0, 0], [255, 255, 255], [200, 30, 120]]
  for alpha in [255, 128]:
    # LCD meshes are color-independent: vertex color only carries the alpha.
    let mesh = r.buildTextMesh(arrangement, vec2(margin, margin), vec2(0),
      UiColor(r: 1, g: 1, b: 1, a: alpha.float32 / 255.0'f32), identityAffine2(),
      UiTextRenderMode.Lcd)
    assert mesh.mode == UiTextRenderMode.Lcd
    for bg in backgrounds:
      for textColor in textColors:
        var model = initImage(width, height, [bg[0].uint8, bg[1].uint8, bg[2].uint8])
        var reference = initImage(width, height, [bg[0].uint8, bg[1].uint8, bg[2].uint8])
        model.compositeLcdBlendModel(r, mesh, textColor, alpha)
        reference.compositePerChannelReference(r, mesh, textColor, alpha)
        assert imagesClose(model, reference, 1),
          "LCD blend model diverges from the per-channel reference"
        # Opaque destinations keep alpha 1 with the ONE/ONE_MINUS_SRC_ALPHA
        # alpha factors.
        for i in 0 ..< width * height:
          assert model.pixels[i * 4 + 3] == 255'u8
        # The opaque-cache variant preserves destination alpha exactly, even
        # for semi-transparent text.
        var opaqueModel = initImage(width, height, [bg[0].uint8, bg[1].uint8, bg[2].uint8])
        opaqueModel.compositeLcdBlendModel(r, mesh, textColor, alpha, preserveAlpha = true)
        for i in 0 ..< width * height:
          assert opaqueModel.pixels[i * 4 + 3] == 255'u8
          for c in 0 ..< 3:
            assert opaqueModel.pixels[i * 4 + c] == model.pixels[i * 4 + c]

  # Black text over white must show colored fringes; over a saturated
  # background the per-channel result must differ from the scalar-max blend.
  let mesh = r.buildTextMesh(arrangement, vec2(margin, margin), vec2(0),
    UiColor(r: 1, g: 1, b: 1, a: 1), identityAffine2(), UiTextRenderMode.Lcd)
  var white = initImage(width, height, [255'u8, 255, 255])
  white.compositeLcdBlendModel(r, mesh, [0, 0, 0], 255)
  assert white.countColorFringes > 0
  var red = initImage(width, height, [255'u8, 0, 0])
  var redScalar = initImage(width, height, [255'u8, 0, 0])
  red.compositeLcdBlendModel(r, mesh, [0, 0, 0], 255)
  redScalar.compositeScalarMax(r, mesh, [0, 0, 0])
  var differs = false
  for i in 0 ..< red.pixels.len:
    if red.pixels[i] != redScalar.pixels[i]:
      differs = true
      break
  assert differs, "per-channel LCD composite must differ from scalar-max on colored backgrounds"

  # Semi-transparent text: fully covered pixels composite to lerp(B, C, a).
  let halfMesh = r.buildTextMesh(arrangement, vec2(margin, margin), vec2(0),
    UiColor(r: 1, g: 1, b: 1, a: 128.0'f32 / 255.0'f32), identityAffine2(),
    UiTextRenderMode.Lcd)
  var grayBg = initImage(width, height, [100'u8, 150, 200])
  grayBg.compositeLcdBlendModel(r, halfMesh, [20, 40, 60], 128)
  const textRgb = [20, 40, 60]
  const bgRgb = [100, 150, 200]
  var checkedInterior = false
  for quad in r.lcdQuads(halfMesh):
    for py in quad.y0 ..< quad.y1:
      for px in quad.x0 ..< quad.x1:
        let srcIdx = ((quad.ay0 + (py - quad.y0)) * r.fontAtlasWidth +
          (quad.ax0 + (px - quad.x0))) * 4
        if r.fontAtlasPixels[srcIdx] == 255'u8 and
            r.fontAtlasPixels[srcIdx + 1] == 255'u8 and
            r.fontAtlasPixels[srcIdx + 2] == 255'u8:
          let dstIdx = (py * width + px) * 4
          for c in 0 ..< 3:
            let expected = (textRgb[c] * 128 + bgRgb[c] * 127) div 255
            assert abs(grayBg.pixels[dstIdx + c].int - expected) <= 1
          checkedInterior = true
  assert checkedInterior, "expected fully covered LCD interior pixels"

proc testLcdPhasing(r: var FontRender, fontId: FontId) =
  ## LCD combined with quarter-pixel SubpixelPhasing: the raster phase follows
  ## the fractional screen position while quads stay on integer pixels, so
  ## nearest 1:1 sampling still applies. Requires {SubpixelPhasing, LcdSubpixel}.
  let arrangement = r.arrangeText("Phasing 0123", 20, fontId)
  assert arrangement.glyphs.len > 0
  let color = UiColor(r: 1, g: 1, b: 1, a: 1)
  let mesh0 = r.buildTextMesh(arrangement, vec2(margin.float32, margin.float32), vec2(0),
    color, identityAffine2(), UiTextRenderMode.Lcd)
  let mesh1 = r.buildTextMesh(arrangement, vec2(margin.float32 + 0.3'f32, margin.float32), vec2(0),
    color, identityAffine2(), UiTextRenderMode.Lcd)
  let mesh2 = r.buildTextMesh(arrangement, vec2(margin.float32 + 0.6'f32, margin.float32), vec2(0),
    color, identityAffine2(), UiTextRenderMode.Lcd)
  let mesh3 = r.buildTextMesh(arrangement, vec2(margin.float32 + 0.9'f32, margin.float32), vec2(0),
    color, identityAffine2(), UiTextRenderMode.Lcd)
  assert mesh0.mode == UiTextRenderMode.Lcd
  assert mesh1.mode == UiTextRenderMode.Lcd
  assert mesh2.mode == UiTextRenderMode.Lcd
  assert mesh3.mode == UiTextRenderMode.Lcd
  assert mesh0.count > 0 and mesh0.count == mesh1.count and
    mesh0.count == mesh2.count and mesh0.count == mesh3.count
  for i in 0 ..< mesh0.count:
    # 12.0 / 12.3 / 12.6 share the integer pen, but phases 0 / 1 / 2 select
    # different LCD rasterizations (atlas rects). bitmap_left can move by one
    # pixel between phases; combined with the shifted coverage this keeps the
    # visual position within a quarter pixel of the fractional pen.
    assert mesh0.data[i].uv != mesh1.data[i].uv
    assert mesh1.data[i].uv != mesh2.data[i].uv
    let dx1 = mesh1.data[i].pos.x - mesh0.data[i].pos.x
    let dx2 = mesh2.data[i].pos.x - mesh0.data[i].pos.x
    assert dx1 == 0.0'f32 or dx1 == 1.0'f32
    assert dx2 == 0.0'f32 or dx2 == 1.0'f32
    assert mesh0.data[i].pos.y == mesh1.data[i].pos.y
    assert mesh0.data[i].pos.y == mesh2.data[i].pos.y
    let p = mesh0.data[i].pos
    assert p.x == round(p.x) and p.y == round(p.y)
  # 12.9 rounds up to the next integer pen.
  assert mesh3.data[0].pos.x == mesh0.data[0].pos.x + 1.0'f32

  # The phased composites differ from phase 0 and keep colored fringes.
  let width = ceil(arrangement.size.x).int + 2 * margin + 2
  let height = ceil(arrangement.size.y).int + 2 * margin
  var img0 = initImage(width, height, [255'u8, 255, 255])
  var img1 = initImage(width, height, [255'u8, 255, 255])
  img0.compositeLcdBlendModel(r, mesh0, [0, 0, 0], 255)
  img1.compositeLcdBlendModel(r, mesh1, [0, 0, 0], 255)
  assert img0.countColorFringes > 0
  assert img1.countColorFringes > 0
  var differs = false
  for i in 0 ..< img0.pixels.len:
    if img0.pixels[i] != img1.pixels[i]:
      differs = true
      break
  assert differs, "quarter-pixel LCD phase must change the rasterized coverage"

proc testModeFallbacks(r: var FontRender, fontId: FontId) =
  let arrangement = r.arrangeText("Fallback 42", 20, fontId)
  let color = UiColor(r: 1, g: 0.5'f32, b: 0.25'f32, a: 1)
  let pos = vec2(margin, margin)

  # Rotated or scaled text cannot keep the subpixel grid aligned: gray.
  let rotated = r.buildTextMesh(arrangement, pos, vec2(0), color,
    rotateScaleAffine2(0.3'f32, vec2(1, 1)), UiTextRenderMode.Lcd)
  assert rotated.mode == UiTextRenderMode.Gray
  let scaled = r.buildTextMesh(arrangement, pos, vec2(0), color,
    rotateScaleAffine2(0.0'f32, vec2(1.5'f32, 1.5'f32)), UiTextRenderMode.Lcd)
  assert scaled.mode == UiTextRenderMode.Gray

  # Translation-only placement stays LCD even with a fractional translation,
  # because snapping happens in screen space; quad corners stay integer.
  let offset = vec2(10.25'f32, 5.5'f32)
  let translated = r.buildTextMesh(arrangement, pos, offset, color,
    translateAffine2(offset), UiTextRenderMode.Lcd)
  assert translated.mode == UiTextRenderMode.Lcd
  for i in 0 ..< translated.count:
    let p = translated.data[i].pos
    assert p.x == round(p.x) and p.y == round(p.y)

  # A fractional translation without the matching screen offset misaligns
  # the grid and must fall back.
  let misaligned = r.buildTextMesh(arrangement, pos, vec2(0), color,
    translateAffine2(offset), UiTextRenderMode.Lcd)
  assert misaligned.mode == UiTextRenderMode.Gray

  # Per-axis snapping: a free y axis keeps fractional glyph positions (and
  # cannot be LCD), a snapped y axis lands every quad on whole pixels.
  let fracPos = vec2(margin + 0.3'f32, margin + 0.4'f32)
  let freeY = r.buildTextMesh(arrangement, fracPos, vec2(0), color, identityAffine2(),
    UiTextRenderMode.Lcd, UiTextSnap(y: UiTextSnapMode.Free))
  assert freeY.mode == UiTextRenderMode.Gray
  var anyFractionalY = false
  for i in 0 ..< freeY.count:
    if freeY.data[i].pos.y != round(freeY.data[i].pos.y):
      anyFractionalY = true
  assert anyFractionalY
  let pixelY = r.buildTextMesh(arrangement, fracPos, vec2(0), color, identityAffine2(),
    UiTextRenderMode.Gray, UiTextSnap(y: UiTextSnapMode.Pixel))
  for i in 0 ..< pixelY.count:
    assert pixelY.data[i].pos.y == round(pixelY.data[i].pos.y)

  # Subpixel y keeps quads on whole pixels but rasterizes different phases.
  let subY0 = r.buildTextMesh(arrangement, vec2(margin, margin), vec2(0), color,
    identityAffine2(), UiTextRenderMode.Gray,
    UiTextSnap(y: UiTextSnapMode.Subpixel, ySteps: 4))
  let subY2 = r.buildTextMesh(arrangement, vec2(margin, margin + 0.5'f32), vec2(0), color,
    identityAffine2(), UiTextRenderMode.Gray,
    UiTextSnap(y: UiTextSnapMode.Subpixel, ySteps: 4))
  var phaseDiffers = false
  for i in 0 ..< subY2.count:
    assert subY2.data[i].pos.y == round(subY2.data[i].pos.y)
    if subY2.data[i].uv != subY0.data[i].uv:
      phaseDiffers = true
  assert phaseDiffers, "a half-pixel y offset must select a different raster phase"

  # LcdOpaque uses the same coverage vertices as Lcd; only the blend differs.
  let lcd = r.buildTextMesh(arrangement, pos, vec2(0), color, identityAffine2(),
    UiTextRenderMode.Lcd)
  let lcdOpaque = r.buildTextMesh(arrangement, pos, vec2(0), color, identityAffine2(),
    UiTextRenderMode.LcdOpaque)
  assert lcd.mode == UiTextRenderMode.Lcd and lcdOpaque.mode == UiTextRenderMode.LcdOpaque
  assert lcd.count == lcdOpaque.count
  for i in 0 ..< lcd.count:
    assert lcd.data[i].pos == lcdOpaque.data[i].pos
    assert lcd.data[i].uv == lcdOpaque.data[i].uv
    assert lcd.data[i].color == lcdOpaque.data[i].color

  # LCD meshes are independent of the RGB text color (it moves to blend
  # constants): the same cache entry serves both colors.
  let redMesh = r.buildTextMesh(arrangement, pos, vec2(0),
    UiColor(r: 1, g: 0, b: 0, a: 1), identityAffine2(), UiTextRenderMode.Lcd)
  let greenMesh = r.buildTextMesh(arrangement, pos, vec2(0),
    UiColor(r: 0, g: 1, b: 0, a: 1), identityAffine2(), UiTextRenderMode.Lcd)
  assert redMesh.data == greenMesh.data
  # Grayscale meshes still bake the color and must not share entries.
  let grayRed = r.buildTextMesh(arrangement, pos, vec2(0),
    UiColor(r: 1, g: 0, b: 0, a: 1), identityAffine2(), UiTextRenderMode.Gray)
  let grayGreen = r.buildTextMesh(arrangement, pos, vec2(0),
    UiColor(r: 0, g: 1, b: 0, a: 1), identityAffine2(), UiTextRenderMode.Gray)
  assert grayRed.data != grayGreen.data

  # Color (emoji) glyphs carry real color instead of coverage; a run that
  # contains them falls back to grayscale as a whole.
  when defined(windows):
    const emojiFontPath = "C:/WINDOWS/Fonts/seguiemj.ttf"
    if fileExists(emojiFontPath):
      let emojiFont = r.addFontFace(emojiFontPath)
      if emojiFont >= 0:
        let emojiArrangement = r.arrangeText("Emoji \xF0\x9F\x98\x80 run", 20, fontId)
        var hasColorGlyph = false
        for glyph in emojiArrangement.glyphs:
          if r.fontHasColor(glyph.fontIndex.int):
            hasColorGlyph = true
        if hasColorGlyph:
          let emojiMesh = r.buildTextMesh(emojiArrangement, pos, vec2(0), color,
            identityAffine2(), UiTextRenderMode.Lcd)
          assert emojiMesh.mode == UiTextRenderMode.Gray


# Minimal PNG writer: RGB8, uncompressed (stored) deflate blocks.

proc appendU32be(s: var string, v: uint32) =
  s.add chr(int((v shr 24) and 0xFF'u32))
  s.add chr(int((v shr 16) and 0xFF'u32))
  s.add chr(int((v shr 8) and 0xFF'u32))
  s.add chr(int(v and 0xFF'u32))

proc crc32Update(crc: var uint32, b: uint8) =
  crc = crc xor b.uint32
  for _ in 0 ..< 8:
    if (crc and 1'u32) != 0:
      crc = (crc shr 1) xor 0xEDB88320'u32
    else:
      crc = crc shr 1

proc pngChunk(s: var string, kind: string, data: openArray[uint8]) =
  appendU32be(s, data.len.uint32)
  var crc = 0xFFFFFFFF'u32
  for ch in kind:
    crc.crc32Update(ch.ord.uint8)
  s.add kind
  for b in data:
    crc.crc32Update(b)
    s.add chr(b.int)
  appendU32be(s, crc xor 0xFFFFFFFF'u32)

proc adler32(data: openArray[uint8]): uint32 =
  var a = 1'u32
  var b = 0'u32
  for x in data:
    a = (a + x.uint32) mod 65521'u32
    b = (b + a) mod 65521'u32
  (b shl 16) or a

proc zlibStore(data: openArray[uint8]): seq[uint8] =
  result = @[]
  result.add 0x78'u8
  result.add 0x01'u8
  var pos = 0
  while true:
    let n = min(65535, data.len - pos)
    let isFinal = pos + n >= data.len
    result.add uint8(if isFinal: 1 else: 0)
    result.add uint8(n and 0xFF)
    result.add uint8((n shr 8) and 0xFF)
    let inv = n xor 0xFFFF
    result.add uint8(inv and 0xFF)
    result.add uint8((inv shr 8) and 0xFF)
    for i in pos ..< pos + n:
      result.add data[i]
    pos += n
    if isFinal:
      break
  let ad = adler32(data)
  result.add uint8((ad shr 24) and 0xFF)
  result.add uint8((ad shr 16) and 0xFF)
  result.add uint8((ad shr 8) and 0xFF)
  result.add uint8(ad and 0xFF)

proc savePng(img: TestImage, path: string) =
  var raw = newSeq[uint8](img.height * (1 + img.width * 3))
  var o = 0
  for row in 0 ..< img.height:
    raw[o] = 0 # filter: none
    inc o
    for col in 0 ..< img.width:
      let si = (row * img.width + col) * 4
      raw[o] = img.pixels[si + 0]
      raw[o + 1] = img.pixels[si + 1]
      raw[o + 2] = img.pixels[si + 2]
      o += 3
  var png = "\137PNG\r\n\26\n"
  let ihdr = [
    uint8((img.width shr 24) and 0xFF),
    uint8((img.width shr 16) and 0xFF),
    uint8((img.width shr 8) and 0xFF),
    uint8(img.width and 0xFF),
    uint8((img.height shr 24) and 0xFF),
    uint8((img.height shr 16) and 0xFF),
    uint8((img.height shr 8) and 0xFF),
    uint8(img.height and 0xFF),
    8'u8, # bit depth
    2'u8, # color type: truecolor RGB
    0'u8, 0'u8, 0'u8]
  png.pngChunk("IHDR", ihdr)
  png.pngChunk("IDAT", zlibStore(raw))
  let empty = newSeq[uint8](0)
  png.pngChunk("IEND", empty)
  try:
    writeFile(path, png)
  except:
    quit "Failed to write PNG: " & path

proc main() =
  var grayRenderer = FontRender(fontLibrary: FT_Library(nil))
  assert grayRenderer.init(flags = {FontRenderFlag.PixelSnapping}, glyphPackingBudgetNs = 0)
  defer: grayRenderer.deinit()
  var lcdRenderer = FontRender(fontLibrary: FT_Library(nil))
  assert lcdRenderer.init(flags = {FontRenderFlag.PixelSnapping, FontRenderFlag.LcdSubpixel}, glyphPackingBudgetNs = 0)
  defer: lcdRenderer.deinit()
  var phaseRenderer = FontRender(fontLibrary: FT_Library(nil))
  assert phaseRenderer.init(flags = {FontRenderFlag.SubpixelPhasing, FontRenderFlag.LcdSubpixel}, glyphPackingBudgetNs = 0)
  defer: phaseRenderer.deinit()

  let grayFont = grayRenderer.addFontFace(fontPath)
  let lcdFont = lcdRenderer.addFontFace(fontPath)
  let phaseFont = phaseRenderer.addFontFace(fontPath)
  assert grayFont >= 0 and lcdFont >= 0 and phaseFont >= 0

  # LCD rasterization must not change text metrics or glyph placement.
  let grayArrangement = grayRenderer.arrangeText(sampleText, 20, grayFont)
  let lcdArrangement = lcdRenderer.arrangeText(sampleText, 20, lcdFont)
  assert grayArrangement.glyphs.len == lcdArrangement.glyphs.len
  assert grayArrangement.size == lcdArrangement.size
  for i in 0 ..< grayArrangement.glyphs.len:
    assert grayArrangement.glyphs[i].pos == lcdArrangement.glyphs[i].pos

  let grayImg = grayRenderer.renderSample(grayFont, false)
  let lcdImg = lcdRenderer.renderSample(lcdFont, true)
  assert grayImg.width == lcdImg.width and grayImg.height == lcdImg.height

  # Grayscale AA on white with black text stays neutral; LCD coverage differs
  # per channel, so the LCD image must contain colored fringe pixels.
  assert grayImg.countColorFringes == 0
  assert lcdImg.countColorFringes > 0

  # Stroke interiors must stay solid: a pixel whose horizontal grayscale
  # neighborhood is fully covered spans only full-coverage subpixels, so the
  # LCD filter must return full coverage on every channel there. (Edge
  # columns of thin stems may carry fringes; those are not constrained.)
  proc blackAt(img: TestImage, x, y: int): bool =
    let i = (y * img.width + x) * 4
    img.pixels[i] == 0 and img.pixels[i + 1] == 0 and img.pixels[i + 2] == 0
  for row in 0 ..< grayImg.height:
    for x in 1 ..< grayImg.width - 1:
      if grayImg.blackAt(x - 1, row) and grayImg.blackAt(x, row) and
          grayImg.blackAt(x + 1, row):
        assert lcdImg.blackAt(x, row),
          "LCD interior pixel not solid at " & $x & "," & $row
  var differs = false
  for i in 0 ..< grayImg.pixels.len:
    if grayImg.pixels[i] != lcdImg.pixels[i]:
      differs = true
      break
  assert differs

  # Per-channel compositing reference over arbitrary backgrounds, the
  # blend-constant GPU model, and the mode fallback matrix.
  lcdRenderer.testBackgroundCompositing(lcdFont)
  lcdRenderer.testModeFallbacks(lcdFont)
  phaseRenderer.testLcdPhasing(phaseFont)

  # Visual sample: the same string at quarter-pixel horizontal offsets with
  # LCD + SubpixelPhasing, so the sub-pixel positioning can be inspected.
  var phasingImg: TestImage
  block phasingSample:
    let arrangement = phaseRenderer.arrangeText("Phasing 0123", 20, phaseFont)
    let lineH = ceil(arrangement.size.y).int
    let width = ceil(arrangement.size.x).int + 2 * margin + 2
    let height = margin + 4 * (lineH + 8)
    phasingImg = initImage(width, height, [255'u8, 255, 255])
    let fracs = [0.0'f32, 0.3'f32, 0.6'f32, 0.9'f32]
    for i, frac in fracs:
      let mesh = phaseRenderer.buildTextMesh(arrangement,
        vec2(margin.float32 + frac, (margin + i * (lineH + 8)).float32), vec2(0),
        UiColor(r: 1, g: 1, b: 1, a: 1), identityAffine2(), UiTextRenderMode.Lcd)
      phasingImg.compositeLcdBlendModel(phaseRenderer, mesh, [0, 0, 0], 255)

  # Stacked comparison image with captions.
  let captionSize = 12.0'f32
  let grayCaption = grayRenderer.arrangeText("Grayscale antialiasing", captionSize, grayFont)
  let lcdCaption = grayRenderer.arrangeText("LCD subpixel rendering", captionSize, grayFont)
  let captionH = ceil(grayCaption.size.y).int
  let gap = 16
  let compareWidth = max(grayImg.width, lcdImg.width)
  let compareHeight = margin + captionH + 6 + grayImg.height + gap +
    captionH + 6 + lcdImg.height + margin
  var compare = initImage(compareWidth, compareHeight, [255'u8, 255, 255])
  let captionColor = UiColor(r: 1, g: 1, b: 1, a: 1)
  var y = margin
  let grayCaptionMesh = grayRenderer.buildTextMesh(grayCaption, vec2(margin, y), vec2(0), captionColor, identityAffine2())
  compare.compositeMesh(grayRenderer, grayCaptionMesh, [80, 80, 80], false)
  y += captionH + 6
  compare.blitImage(grayImg, 0, y)
  y += grayImg.height + gap
  let lcdCaptionMesh = grayRenderer.buildTextMesh(lcdCaption, vec2(margin, y), vec2(0), captionColor, identityAffine2())
  compare.compositeMesh(grayRenderer, lcdCaptionMesh, [80, 80, 80], false)
  y += captionH + 6
  compare.blitImage(lcdImg, 0, y)

  try:
    createDir(path("build"))
  except:
    quit "Failed to create build/ output directory"
  grayImg.savePng("build/font_subpixel_gray.png")
  lcdImg.savePng("build/font_subpixel_lcd.png")
  compare.savePng("build/font_subpixel_compare.png")
  phasingImg.savePng("build/font_subpixel_lcd_phasing.png")

  echo "font subpixel rendering tests passed"
  echo "wrote build/font_subpixel_gray.png, build/font_subpixel_lcd.png, build/font_subpixel_compare.png, build/font_subpixel_lcd_phasing.png"

main()
