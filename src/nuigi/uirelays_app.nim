## Nuigi host built on the `uirelays` library (vendor/uirelays). It owns the
## window, input translation and main loop and draws the ordinary (non-mesh)
## render command stream with uirelays' primitives: rectangles (rounded and
## stroked, antialiased corners), circles, lines, text, images registered with
## `registerImage`, and raw vertex batches through a software rasterizer that
## is composited with `blitRGBA`. Custom materials, render targets (widget
## caches) and the font atlas are not supported. Includes a settings window
## with frame-time plots. Nim 2 only.
##
## uirelays text drawing paints an opaque background, so text is drawn over
## the colour of the most recent rectangle fill under it in the frame.
import std/[math, tables, strutils]
from uirelays/coords as urc import nil
from uirelays/screen as urs import nil
from uirelays/input as uri import nil
from uirelays/backend as urb import nil
import nuigi
import nuigi/core/[vecmath, timer]
import nuigi/debug/[debug_panel, profiler, profiler_ui]
import nuigi/demo/demo_window
import nuigi/styling/theme_editor
import nuigi/widgets
import nuigi/widgets/[windows, plot]

const metricHistoryLength = 256

type
  UirelaysAppConfig* = object
    title*: string
    width*, height*: int
    fontPath*: string
      ## Font file; empty selects the platform's monospaced default.
    backgroundColor*: UiColor
    renderOnDemand*: bool
    idleDelayMs*: int

  UirelaysRenderUiCallback* = proc(app: var UirelaysApp)

  FillRecord = object
    rect: urc.Rect
    color: urs.Color

  MetricHistory = object
    values: array[metricHistoryLength, float32]
    write, count: int

  AppImage = object
    width, height: int
    pixels: seq[uint32] ## premultiplied 0xAARRGGBB

  PixelBuffer = object
    area: urc.Rect
    pixels: seq[uint32] ## premultiplied 0xAARRGGBB, transparent initially

  UirelaysApp* = object
    ui*: UiBuilder
    input*: UiInputSnapshot
    running*: bool
    renderOnDemand*: bool
    roundedShapes*: bool
      ## Draw corner radii and circles antialiased; otherwise as plain rectangles.
    showSettingsWindow*, showDemoWindow*, showDebugPanel*: bool
    backgroundColor*: UiColor
    onRenderUi*: UirelaysRenderUiCallback
    frameMs*, buildMs*, drawMs*, fps*: float64
    width, height: int
    dirty: bool
    initialized: bool
    idleDelayMs: int
    lastTicks: uint64
    startTicks: uint64
    inputAccum: UiInputSnapshot
    deferredEvents: seq[uri.Event]
    fills: seq[FillRecord]
    clip: urc.Rect
    images: Table[uint64, AppImage]
    nextImageId: uint64
    debugPanel, debugPanel2: DebugPanel
    themeEditor: ThemeEditor
    metrics: array[4, MetricHistory]
    renderedFrames*: uint64

var
  gFontPath: string
  gFonts: Table[int, urs.Font]
  gMetrics: Table[int, urs.FontMetrics]

proc toColor(color: UiColor): urs.Color =
  proc channel(v: float32): uint8 = uint8(clamp(round(v * 255.0'f32), 0.0'f32, 255.0'f32))
  urs.Color(r: channel(color.r), g: channel(color.g), b: channel(color.b), a: 255)

proc blend(dst: urs.Color, src: UiColor): urs.Color =
  let a = clamp(src.a, 0.0'f32, 1.0'f32)
  proc mix(d: uint8, s: float32): uint8 =
    uint8(clamp(round(d.float32 * (1.0'f32 - a) + s * 255.0'f32 * a), 0.0'f32, 255.0'f32))
  urs.Color(r: mix(dst.r, src.r), g: mix(dst.g, src.g), b: mix(dst.b, src.b), a: 255)

proc fontFor(size: int): urs.Font =
  {.cast(gcsafe).}:
    {.cast(raises: []).}:
      let size = max(1, size)
      if size notin gFonts:
        var metrics = urs.FontMetrics()
        gFonts[size] = urs.openFont(gFontPath, size, metrics)
        if metrics.lineHeight <= 0:
          metrics = urs.FontMetrics(ascent: size, descent: size div 4, lineHeight: size + size div 4)
        gMetrics[size] = metrics
      result = gFonts[size]

proc metricsFor(size: int): urs.FontMetrics =
  {.cast(gcsafe).}:
    {.cast(raises: []).}:
      discard fontFor(size)
      result = gMetrics[max(1, size)]

proc styledFontFor(size: int, flags: UiTextFlags): urs.Font =
  {.cast(gcsafe).}:
    {.cast(raises: []).}:
      var style: urs.FontStyles = {}
      if UiTextFlag.Bold in flags: style.incl urs.FontStyle.bold
      if UiTextFlag.Italic in flags: style.incl urs.FontStyle.italics
      result = urs.styledFont(fontFor(size), style)

proc measureWidth(font: urs.Font, size: int, text: openArray[char], first, last: int): int =
  if last <= first: return 0
  if font.int == 0: return (last - first) * max(1, size * 6 div 10)
  var s = newString(last - first)
  for i in first ..< last: s[i - first] = text[i]
  {.cast(gcsafe).}:
    {.cast(raises: []).}:
      result = urs.measureText(font, s).w

type TextLine = object
  first, last, width: int

proc layoutLines(font: urs.Font, size: int, text: openArray[char],
    maxWidth: float32): seq[TextLine] =
  ## Splits `text` at newlines and, when `maxWidth` > 0, greedily at spaces.
  var start = 0
  while true:
    var paragraphEnd = start
    while paragraphEnd < text.len and text[paragraphEnd] != '\n': inc paragraphEnd
    if maxWidth <= 0:
      result.add TextLine(first: start, last: paragraphEnd,
        width: measureWidth(font, size, text, start, paragraphEnd))
    else:
      var lineStart = start
      var accepted = start
      var p = start
      while p < paragraphEnd:
        var q = p
        while q < paragraphEnd and text[q] != ' ': inc q
        let wordEnd = q
        while q < paragraphEnd and text[q] == ' ': inc q
        if accepted > lineStart and
            measureWidth(font, size, text, lineStart, wordEnd).float32 > maxWidth:
          result.add TextLine(first: lineStart, last: accepted,
            width: measureWidth(font, size, text, lineStart, accepted))
          lineStart = p
          accepted = p
        else:
          accepted = wordEnd
          p = q
      result.add TextLine(first: lineStart, last: accepted,
        width: measureWidth(font, size, text, lineStart, accepted))
    if paragraphEnd >= text.len: break
    start = paragraphEnd + 1

proc uirelaysMeasureText*(text: openArray[char], fontId: UiFontId, fontSize: float32,
    maxWidth: float32, textFlags: UiTextFlags): UiTextArrangement {.raises: [].} =
  ## Each line of the arrangement is one `glyphs` entry: `glyphIndex` is the
  ## line's first byte, `fontIndex` its byte length and `pos` its origin.
  let size = max(1, int(round(fontSize)))
  let font = styledFontFor(size, textFlags)
  let metrics = metricsFor(size)
  let lineHeight = max(1, if metrics.lineHeight > 0: metrics.lineHeight
    else: metrics.ascent + metrics.descent)
  let lines = layoutLines(font, size, text, maxWidth)
  result = UiTextArrangement(fontSize: fontSize, textFlags: textFlags,
    ascent: metrics.ascent.float32, descent: -metrics.descent.float32,
    numLines: lines.len.int32)
  var widest = 0
  for i, line in lines:
    widest = max(widest, line.width)
    result.glyphs.add UiTextArrangementGlyph(fontIndex: (line.last - line.first).int32,
      glyphIndex: line.first.uint32, pos: vec2(0.0'f32, (i * lineHeight).float32))
    result.lineEnds.add line.width.float32
  result.size = vec2(widest.float32, (lines.len * lineHeight).float32)
  result.lastLineWidth = if lines.len > 0: lines[^1].width.float32 else: 0.0'f32

proc toUiKey(key: uri.KeyCode): tuple[found: bool, uiKey: UiKey] =
  case key
  of uri.KeyA .. uri.KeyZ: (true, UiKey(ord(KeyA) + ord(key) - ord(uri.KeyA)))
  of uri.Key0 .. uri.Key9: (true, UiKey(ord(Key0) + ord(key) - ord(uri.Key0)))
  of uri.KeyF1 .. uri.KeyF12: (true, UiKey(ord(KeyF1) + ord(key) - ord(uri.KeyF1)))
  of uri.KeyEnter: (true, KeyEnter)
  of uri.KeySpace: (true, KeySpace)
  of uri.KeyEsc: (true, KeyEscape)
  of uri.KeyTab: (true, KeyTab)
  of uri.KeyBackspace: (true, KeyBackspace)
  of uri.KeyDelete: (true, KeyDelete)
  of uri.KeyInsert: (true, KeyInsert)
  of uri.KeyLeft: (true, KeyLeft)
  of uri.KeyRight: (true, KeyRight)
  of uri.KeyUp: (true, KeyUp)
  of uri.KeyDown: (true, KeyDown)
  of uri.KeyPageUp: (true, KeyPageUp)
  of uri.KeyPageDown: (true, KeyPageDown)
  of uri.KeyHome: (true, KeyHome)
  of uri.KeyEnd: (true, KeyEnd)
  of uri.KeyCapslock: (true, KeyCapsLock)
  of uri.KeyComma: (true, KeyComma)
  of uri.KeyPeriod: (true, KeyPeriod)
  of uri.KeySlash: (true, KeySlash)
  of uri.KeyMinus: (true, KeyMinus)
  else: (false, default(UiKey))

proc toUiModifiers(mods: set[uri.Modifier]): UiModifiers =
  if uri.ShiftPressed in mods: result.incl ModShift
  if uri.CtrlPressed in mods: result.incl ModControl
  if uri.AltPressed in mods: result.incl ModAlt
  if uri.GuiPressed in mods: result.incl ModSuper

proc toUiButton(button: uri.MouseButton): UiMouseButton =
  case button
  of uri.LeftButton: MouseLeft
  of uri.RightButton: MouseRight
  of uri.MiddleButton: MouseMiddle

proc beginInputFrame(input: var UiInputSnapshot) =
  inc input.frameIndex
  input.mousePressed = {}
  input.mouseReleased = {}
  input.mouseClickCount = 0
  input.mouseDelta = vec2(0)
  input.wheel = vec2(0)
  input.keysPressed = {}
  input.keysReleased = {}
  input.keysRepeated = {}
  input.navigationPressed = {}
  input.textInput.setLen(0)

proc isDeferrable(event: uri.Event): bool =
  event.kind in {uri.KeyDownEvent, uri.KeyUpEvent, uri.MouseDownEvent,
    uri.MouseUpEvent, uri.MouseMoveEvent, uri.MouseWheelEvent, uri.WindowFocusLostEvent}

proc conflictsWithFrame(input: UiInputSnapshot, event: uri.Event): bool =
  ## True if applying the event now would merge with earlier events of the
  ## frame in a way the UI cannot observe (e.g. press and release together).
  case event.kind
  of uri.KeyDownEvent, uri.KeyUpEvent:
    let (found, key) = toUiKey(event.key)
    if not found: return false
    if event.kind == uri.KeyDownEvent:
      return key in input.keysPressed or key in input.keysReleased or key in input.keysRepeated
    return key in input.keysPressed
  of uri.MouseDownEvent:
    let button = toUiButton(event.button)
    return button in input.mousePressed or button in input.mouseReleased
  of uri.MouseUpEvent:
    return toUiButton(event.button) in input.mousePressed
  of uri.MouseMoveEvent:
    return input.mousePressed != {} or input.mouseReleased != {}
  else: return false

proc accumulateInput(app: var UirelaysApp, event: uri.Event) =
  template input: untyped = app.inputAccum
  case event.kind
  of uri.MouseMoveEvent:
    let pos = vec2(event.x.float32, event.y.float32)
    input.mouseDelta += pos - input.mouse
    input.mouse = pos
  of uri.MouseDownEvent, uri.MouseUpEvent:
    input.mouse = vec2(event.x.float32, event.y.float32)
    let button = toUiButton(event.button)
    if event.kind == uri.MouseDownEvent:
      input.mouseDown.incl button
      input.mousePressed.incl button
      if button == MouseLeft: input.mouseClickCount = uint8(clamp(event.clicks, 0, 255))
    else:
      input.mouseDown.excl button
      input.mouseReleased.incl button
  of uri.MouseWheelEvent:
    input.wheel += vec2(event.x.float32, event.y.float32)
  of uri.KeyDownEvent, uri.KeyUpEvent:
    let (found, key) = toUiKey(event.key)
    if found:
      if event.kind == uri.KeyDownEvent:
        if key in input.keysDown: input.keysRepeated.incl key
        else: input.keysPressed.incl key
        input.keysDown.incl key
      else:
        input.keysDown.excl key
        input.keysReleased.incl key
    input.modsDown = toUiModifiers(event.mods)
  of uri.TextInputEvent:
    for c in event.text:
      if c == '\0': break
      input.textInput.add c
  of uri.WindowFocusLostEvent:
    input.keysReleased = input.keysReleased + input.keysDown
    input.mouseReleased = input.mouseReleased + input.mouseDown
    input.keysDown = {}
    input.mouseDown = {}
    input.modsDown = {}
  else: discard

proc defaultUirelaysAppConfig*(title = "Nuigi", width = 1280, height = 720): UirelaysAppConfig =
  UirelaysAppConfig(title: title, width: width, height: height,
    backgroundColor: UiColor(r: 0.1'f32, g: 0.1'f32, b: 0.12'f32, a: 1.0'f32),
    renderOnDemand: true, idleDelayMs: 10)

proc requestRender*(app: var UirelaysApp) = app.dirty = true

proc requestQuit*(app: var UirelaysApp) = app.running = false

proc applyLayout(app: var UirelaysApp, layout: urs.ScreenLayout) =
  app.width = layout.width
  app.height = layout.height
  app.ui.fontScale = max(1, layout.uiScale).float32 / 100.0'f32
  app.dirty = true

proc init*(app: var UirelaysApp, config: UirelaysAppConfig,
    renderUi: UirelaysRenderUiCallback = nil) =
  if app.initialized: raise newException(ValueError, "uirelays app is already initialized")
  urb.initBackend()
  gFontPath = config.fontPath
  app.onRenderUi = renderUi
  app.renderOnDemand = config.renderOnDemand
  app.backgroundColor = config.backgroundColor
  app.idleDelayMs = config.idleDelayMs
  app.ui = newBuilder(uirelaysMeasureText)
  let layout = urs.createWindow(config.width, config.height)
  urs.setWindowTitle(config.title)
  app.applyLayout(layout)
  if fontFor(max(1, int(round(app.ui.defaultText.fontSize * app.ui.fontScale)))).int == 0:
    raise newException(IOError, "Could not open a font through uirelays")
  app.lastTicks = getTicksNS()
  app.startTicks = app.lastTicks
  app.fps = 60
  app.showSettingsWindow = true
  app.running = true
  app.initialized = true

proc deinit*(app: var UirelaysApp) =
  if not app.initialized: return
  for font in gFonts.values: urs.closeFont(font)
  gFonts.clear()
  gMetrics.clear()
  uri.shutdown()
  app.initialized = false
  app.running = false

proc roundRect(pos, size: Vec2): urc.Rect =
  let x0 = int(round(pos.x))
  let y0 = int(round(pos.y))
  var x1 = int(round(pos.x + size.x))
  var y1 = int(round(pos.y + size.y))
  if x1 == x0 and size.x > 0: x1 = x0 + 1
  if y1 == y0 and size.y > 0: y1 = y0 + 1
  urc.rect(x0, y0, max(0, x1 - x0), max(0, y1 - y0))

proc intersect(a, b: urc.Rect): urc.Rect =
  let x0 = max(a.x, b.x)
  let y0 = max(a.y, b.y)
  let x1 = min(a.x + a.w, b.x + b.w)
  let y1 = min(a.y + a.h, b.y + b.h)
  urc.rect(x0, y0, max(0, x1 - x0), max(0, y1 - y0))

proc colorAt(app: UirelaysApp, x, y: int): urs.Color =
  prof("uirelays.colorAt")
  for i in countdown(app.fills.high, 0):
    let r = app.fills[i].rect
    if x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h:
      return app.fills[i].color
  toColor(app.backgroundColor)

proc fillColor(app: var UirelaysApp, r: urc.Rect, color: UiColor) =
  prof("uirelays.fillRect")
  if r.w <= 0 or r.h <= 0 or color.a <= 0: return
  let result = blend(app.colorAt(r.x + r.w div 2, r.y + r.h div 2), color)
  urs.fillRect(r, result)
  app.fills.add FillRecord(rect: r, color: result)

proc newBuffer(area: urc.Rect): PixelBuffer =
  PixelBuffer(area: area, pixels: newSeq[uint32](area.w * area.h))

proc pack(r, g, b, a: float32): uint32 =
  ## Straight colour channels in 0..1 to a premultiplied 0xAARRGGBB pixel.
  proc ch(v: float32): uint32 = uint32(clamp(round(v * 255.0'f32), 0.0'f32, 255.0'f32))
  (ch(a) shl 24) or (ch(r * a) shl 16) or (ch(g * a) shl 8) or ch(b * a)

proc over(buffer: var PixelBuffer, x, y: int, src: uint32) =
  ## Source-over of a premultiplied pixel at buffer-relative coordinates.
  let index = y * buffer.area.w + x
  let sa = (src shr 24) and 0xFF'u32
  if sa == 0: return
  let dst = buffer.pixels[index]
  let inv = 255'u32 - sa
  proc mix(shift: int): uint32 =
    min(255'u32, ((src shr shift) and 0xFF'u32) + (((dst shr shift) and 0xFF'u32) * inv + 127'u32) div 255'u32)
  buffer.pixels[index] = (mix(24) shl 24) or (mix(16) shl 16) or (mix(8) shl 8) or mix(0)

proc flush(app: var UirelaysApp, buffer: var PixelBuffer) =
  prof("uirelays.blit")
  if buffer.pixels.len == 0: return
  discard urs.blitRGBA(cast[ptr UncheckedArray[uint32]](buffer.pixels[0].addr),
    buffer.area.w, buffer.area.h, buffer.area, urs.RGBAFormat.argbPremultiplied)

proc coverageBounds(app: UirelaysApp, pos, size: Vec2): urc.Rect =
  let box = roundRect(pos - vec2(1), size + vec2(2))
  intersect(box, app.clip)

proc roundedDistance(p, center, half: Vec2, radius: float32): float32 =
  ## Signed distance to a rounded rectangle (negative inside).
  let r = clamp(radius, 0.0'f32, min(half.x, half.y))
  let q = vec2(abs(p.x - center.x) - (half.x - r), abs(p.y - center.y) - (half.y - r))
  let outside = vec2(max(q.x, 0.0'f32), max(q.y, 0.0'f32))
  outside.length + min(max(q.x, q.y), 0.0'f32) - r

proc sdfRegion(app: var UirelaysApp, region: urc.Rect, pos, size: Vec2, radius, thickness: float32,
    color: UiColor, stroke: bool) =
  ## Antialiased coverage of a rounded rectangle (or its outline) inside `region`,
  ## composited through an alpha pixel buffer so edges blend with what is below.
  prof("uirelays.sdfRegion")
  let area = intersect(region, app.clip)
  if area.w <= 0 or area.h <= 0: return
  var buffer = newBuffer(area)
  let center = pos + size * 0.5'f32
  let half = size * 0.5'f32
  for y in 0 ..< area.h:
    for x in 0 ..< area.w:
      let p = vec2((area.x + x).float32 + 0.5'f32, (area.y + y).float32 + 0.5'f32)
      let d = roundedDistance(p, center, half, radius)
      var coverage = clamp(0.5'f32 - d, 0.0'f32, 1.0'f32)
      if stroke: coverage -= clamp(0.5'f32 - (d + thickness), 0.0'f32, 1.0'f32)
      if coverage > 0:
        buffer.over(x, y, pack(color.r, color.g, color.b, color.a * coverage))
  app.flush(buffer)

proc drawRoundedShape(app: var UirelaysApp, pos, size: Vec2, radius, thickness: float32,
    color: UiColor, stroke: bool) =
  ## Rounded rectangle (or its outline when `stroke`). Straight parts are plain
  ## rectangle fills; only the corner squares go through the antialiased path.
  prof("uirelays.roundedShape")
  if size.x <= 0 or size.y <= 0 or color.a <= 0: return
  let box = roundRect(pos, size)
  if box.w <= 0 or box.h <= 0: return
  let r = min(int(ceil(radius)), min(box.w, box.h) div 2)
  let t = min(max(1, int(round(thickness))), max(1, min(box.w, box.h) div 2))
  let boxPos = vec2(box.x.float32, box.y.float32)
  let boxSize = vec2(box.w.float32, box.h.float32)
  let corners = [urc.rect(box.x, box.y, r, r), urc.rect(box.x + box.w - r, box.y, r, r),
    urc.rect(box.x, box.y + box.h - r, r, r), urc.rect(box.x + box.w - r, box.y + box.h - r, r, r)]
  for corner in corners:
    app.sdfRegion(corner, boxPos, boxSize, r.float32, t.float32, color, stroke)
  if stroke:
    app.fillColor(urc.rect(box.x + r, box.y, box.w - 2 * r, t), color)
    app.fillColor(urc.rect(box.x + r, box.y + box.h - t, box.w - 2 * r, t), color)
    app.fillColor(urc.rect(box.x, box.y + r, t, box.h - 2 * r), color)
    app.fillColor(urc.rect(box.x + box.w - t, box.y + r, t, box.h - 2 * r), color)
  else:
    app.fillColor(urc.rect(box.x + r, box.y, box.w - 2 * r, r), color)
    app.fillColor(urc.rect(box.x, box.y + r, box.w, box.h - 2 * r), color)
    app.fillColor(urc.rect(box.x + r, box.y + box.h - r, box.w - 2 * r, r), color)

proc sampleImage(image: AppImage, uv: Vec2, nearest: bool): tuple[r, g, b, a: float32] =
  ## Premultiplied texel with bilinear (or nearest) filtering.
  proc texel(ix, iy: int): tuple[r, g, b, a: float32] =
    let p = image.pixels[clamp(iy, 0, image.height - 1) * image.width + clamp(ix, 0, image.width - 1)]
    (((p shr 16) and 0xFF'u32).float32 / 255.0'f32, ((p shr 8) and 0xFF'u32).float32 / 255.0'f32,
      (p and 0xFF'u32).float32 / 255.0'f32, ((p shr 24) and 0xFF'u32).float32 / 255.0'f32)
  let fx = uv.x * image.width.float32 - 0.5'f32
  let fy = uv.y * image.height.float32 - 0.5'f32
  if nearest: return texel(int(floor(fx + 0.5'f32)), int(floor(fy + 0.5'f32)))
  let x0 = int(floor(fx))
  let y0 = int(floor(fy))
  let tx = fx - x0.float32
  let ty = fy - y0.float32
  let a = texel(x0, y0)
  let b = texel(x0 + 1, y0)
  let c = texel(x0, y0 + 1)
  let d = texel(x0 + 1, y0 + 1)
  proc lerp(a, b, t: float32): float32 = a + (b - a) * t
  (lerp(lerp(a.r, b.r, tx), lerp(c.r, d.r, tx), ty), lerp(lerp(a.g, b.g, tx), lerp(c.g, d.g, tx), ty),
    lerp(lerp(a.b, b.b, tx), lerp(c.b, d.b, tx), ty), lerp(lerp(a.a, b.a, tx), lerp(c.a, d.a, tx), ty))

proc drawTriangles(app: var UirelaysApp, vertices: openArray[UiVertex], image: UiImageId,
    nearest: bool) =
  ## Software rasterizer for triangle lists: interpolated vertex colours,
  ## optionally modulated by a registered image. Non-image textures (such as
  ## the font atlas) are not available and are drawn as flat colour.
  prof("uirelays.triangles")
  if vertices.len < 3: return
  var minP = vertices[0].pos
  var maxP = vertices[0].pos
  for v in vertices:
    minP = vec2(min(minP.x, v.pos.x), min(minP.y, v.pos.y))
    maxP = vec2(max(maxP.x, v.pos.x), max(maxP.y, v.pos.y))
  let area = intersect(roundRect(minP - vec2(1), maxP - minP + vec2(2)), app.clip)
  if area.w <= 0 or area.h <= 0: return
  var buffer = newBuffer(area)
  let textured = image.uint64 in app.images
  let imageData = if textured: app.images[image.uint64] else: AppImage()
  var tri = 0
  while tri + 2 < vertices.len:
    let a = vertices[tri]
    let b = vertices[tri + 1]
    let c = vertices[tri + 2]
    tri += 3
    let areaTwice = (b.pos.x - a.pos.x) * (c.pos.y - a.pos.y) - (b.pos.y - a.pos.y) * (c.pos.x - a.pos.x)
    if abs(areaTwice) < 1e-6'f32: continue
    let x0 = max(area.x, int(floor(min(a.pos.x, min(b.pos.x, c.pos.x)))))
    let x1 = min(area.x + area.w - 1, int(ceil(max(a.pos.x, max(b.pos.x, c.pos.x)))))
    let y0 = max(area.y, int(floor(min(a.pos.y, min(b.pos.y, c.pos.y)))))
    let y1 = min(area.y + area.h - 1, int(ceil(max(a.pos.y, max(b.pos.y, c.pos.y)))))
    for y in y0 .. y1:
      for x in x0 .. x1:
        let px = x.float32 + 0.5'f32
        let py = y.float32 + 0.5'f32
        let w0 = ((b.pos.x - px) * (c.pos.y - py) - (b.pos.y - py) * (c.pos.x - px)) / areaTwice
        let w1 = ((c.pos.x - px) * (a.pos.y - py) - (c.pos.y - py) * (a.pos.x - px)) / areaTwice
        let w2 = 1.0'f32 - w0 - w1
        if w0 < 0 or w1 < 0 or w2 < 0: continue
        var r = a.color.r * w0 + b.color.r * w1 + c.color.r * w2
        var g = a.color.g * w0 + b.color.g * w1 + c.color.g * w2
        var bl = a.color.b * w0 + b.color.b * w1 + c.color.b * w2
        var al = a.color.a * w0 + b.color.a * w1 + c.color.a * w2
        if textured and imageData.width > 0:
          let uv = a.uv * w0 + b.uv * w1 + c.uv * w2
          let t = sampleImage(imageData, uv, nearest)
          # The texel is premultiplied; un-premultiply before tinting.
          let ta = t.a
          let inv = if ta > 0: 1.0'f32 / ta else: 0.0'f32
          r *= t.r * inv
          g *= t.g * inv
          bl *= t.b * inv
          al *= ta
        buffer.over(x - area.x, y - area.y, pack(r, g, bl, al))
  app.flush(buffer)

proc registerImage*(app: var UirelaysApp, pixels: openArray[uint32], width, height: int,
    premultiplied = false): UiImageId =
  ## Makes 0xAARRGGBB pixels usable by `CmdImage` / textured raw vertices.
  if width <= 0 or height <= 0 or pixels.len < width * height: return UiImageId(0)
  if app.nextImageId == 0: app.nextImageId = 16
  var image = AppImage(width: width, height: height, pixels: newSeq[uint32](width * height))
  for i in 0 ..< width * height:
    let p = pixels[i]
    if premultiplied: image.pixels[i] = p
    else:
      let a = ((p shr 24) and 0xFF'u32).float32 / 255.0'f32
      image.pixels[i] = pack(((p shr 16) and 0xFF'u32).float32 / 255.0'f32,
        ((p shr 8) and 0xFF'u32).float32 / 255.0'f32, (p and 0xFF'u32).float32 / 255.0'f32, a)
  result = UiImageId(app.nextImageId)
  app.images[app.nextImageId] = image
  inc app.nextImageId

proc unregisterImage*(app: var UirelaysApp, image: UiImageId) =
  app.images.del(image.uint64)

proc drawTextCommand(app: var UirelaysApp, command: UiRenderCommand, origin: Vec2) =
  prof("uirelays.text")
  let textIndex = command.textIndex.int - 1
  if textIndex < 0 or textIndex >= app.ui.frame.texts.len: return
  let text = app.ui.frame.texts[textIndex].addr
  var maxWidth = -1.0'f32
  if command.nodeIndex >= 0 and command.nodeIndex.int < app.ui.frame.nodes.len and
      WrapText in app.ui.frame.nodes[command.nodeIndex.int].flags:
    maxWidth = command.size.x
  let arrangement = app.ui.getTextArrangement(text, maxWidth)
  let size = max(1, int(round(arrangement.fontSize)))
  let font = styledFontFor(size, arrangement.textFlags)
  if font.int == 0: return
  let metrics = metricsFor(size)
  let lineHeight = max(1, if metrics.lineHeight > 0: metrics.lineHeight
    else: metrics.ascent + metrics.descent)
  let value = text.text.toOwned
  for glyph in arrangement.glyphs:
    let first = glyph.glyphIndex.int
    let last = first + glyph.fontIndex.int
    if last <= first or last > value.len: continue
    var line = newString(last - first)
    for i in first ..< last: line[i - first] = value[i]
    let x = int(round(origin.x + glyph.pos.x))
    let y = int(round(origin.y + glyph.pos.y))
    let bg = app.colorAt(x + 1, y + lineHeight div 2)
    discard urs.drawText(font, x, y, line, blend(bg, text.textColor), bg)

proc renderCommands(app: var UirelaysApp) =
  let window = urc.rect(0, 0, app.width, app.height)
  var transforms = @[identityAffine2()]
  var clips = @[window]
  app.fills.setLen(0)
  urs.setClipRect(window)
  app.clip = window
  app.fillColor(window, app.backgroundColor)
  for command in app.ui.frameOutput.commands:
    let transform = transforms[^1]
    case command.kind
    of CmdTransformPush:
      transforms.add applyNodeRenderTransform(transform, command.pivot,
        command.offset, command.rotation, command.scale)
    of CmdTransformPop:
      if transforms.len > 1: discard transforms.pop()
    of CmdClipPush:
      let box = transformedRectAabb(transform, command.pos, command.size)
      clips.add intersect(clips[^1], roundRect(box.pos, box.size))
      urs.setClipRect(clips[^1])
      app.clip = clips[^1]
    of CmdClipPop:
      if clips.len > 1: discard clips.pop()
      urs.setClipRect(clips[^1])
      app.clip = clips[^1]
    of CmdRectFill:
      let box = transformedRectAabb(transform, command.pos, command.size)
      if app.roundedShapes and command.radius > 0.5'f32:
        app.drawRoundedShape(box.pos, box.size, command.radius, 0.0'f32, command.color, false)
      else:
        app.fillColor(roundRect(box.pos, box.size), command.color)
    of CmdRectStroke:
      let box = transformedRectAabb(transform, command.pos, command.size)
      if app.roundedShapes and command.radius > 0.5'f32:
        app.drawRoundedShape(box.pos, box.size, command.radius,
          max(1.0'f32, command.thickness), command.color, true)
      else:
        let r = roundRect(box.pos, box.size)
        let t = min(max(1, int(round(command.thickness))), max(1, min(r.w, r.h) div 2))
        app.fillColor(urc.rect(r.x, r.y, r.w, t), command.color)
        app.fillColor(urc.rect(r.x, r.y + r.h - t, r.w, t), command.color)
        app.fillColor(urc.rect(r.x, r.y + t, t, max(0, r.h - 2 * t)), command.color)
        app.fillColor(urc.rect(r.x + r.w - t, r.y + t, t, max(0, r.h - 2 * t)), command.color)
    of CmdCircleFill:
      let center = transform.transformPoint2(command.pos)
      let radius = max(0.0'f32, command.radius)
      if app.roundedShapes:
        app.drawRoundedShape(center - vec2(radius), vec2(radius * 2.0'f32), radius,
          0.0'f32, command.color, false)
      else:
        app.fillColor(roundRect(center - vec2(radius), vec2(radius * 2.0'f32)), command.color)
    of CmdLine:
      let a = transform.transformPoint2(command.pos)
      let b = transform.transformPoint2(command.pos2)
      let length = (b - a).length
      if length > 0.0001'f32:
        if command.thickness <= 1.5'f32:
          urs.drawLine(int(round(a.x)), int(round(a.y)), int(round(b.x)), int(round(b.y)),
            blend(app.colorAt(int(a.x), int(a.y)), command.color))
        else:
          let n = vec2(-(b.y - a.y), b.x - a.x) * (command.thickness * 0.5'f32 / length)
          let corners = [a + n, b + n, b - n, a - n]
          const order = [0, 1, 2, 0, 2, 3]
          var quad = default(array[6, UiVertex])
          for i, index in order: quad[i] = UiVertex(pos: corners[index], color: command.color)
          app.drawTriangles(quad, UiImageId(0), false)
    of CmdText:
      app.drawTextCommand(command, transform.transformPoint2(command.pos))
    of CmdImage:
      if command.imageId.uint64 in app.images and command.size.x > 0 and command.size.y > 0:
        let points = [command.pos, command.pos + vec2(command.size.x, 0),
          command.pos + command.size, command.pos + vec2(0, command.size.y)]
        let uvs = [command.uv0, vec2(command.uv1.x, command.uv0.y), command.uv1,
          vec2(command.uv0.x, command.uv1.y)]
        const order = [0, 1, 2, 0, 2, 3]
        var quad = default(array[6, UiVertex])
        for i, index in order:
          quad[i] = UiVertex(pos: transform.transformPoint2(points[index]),
            uv: uvs[index], color: command.color)
        app.drawTriangles(quad, command.imageId, command.samplerMode == TextureSamplerMode.Nearest)
    of CmdRawVertices:
      # Custom materials (shaders) and atlas-textured meshes are not supported.
      if command.vertexData != nil and command.vertexCount >= 3 and command.materialId == 0:
        var vertices = newSeq[UiVertex](command.vertexCount)
        for i in 0 ..< command.vertexCount.int:
          vertices[i] = command.vertexData[i]
          vertices[i].pos = transform.transformPoint2(vertices[i].pos)
        app.drawTriangles(vertices, command.imageId, command.samplerMode == TextureSamplerMode.Nearest)
    of CmdRenderTarget:
      discard

proc metricPoint(x: float32, userData: int): float32 {.gcsafe, raises: [].} =
  let history = cast[ptr MetricHistory](userData)
  if history[].count == 0: return 0
  let index = clamp(x.int, 0, history[].count - 1)
  history[].values[(history[].write + metricHistoryLength - history[].count + index) mod metricHistoryLength]

proc buildMetricRow(app: var UirelaysApp, name: string, metric: int) =
  let history = app.metrics[metric].addr
  var average = 0.0'f32
  var maximum = 1.0'f32
  let recent = min(50, history[].count)
  for i in 0 ..< history[].count:
    let value = history[].values[(history[].write - 1 - i + metricHistoryLength) mod metricHistoryLength]
    maximum = max(maximum, value)
    if i < recent: average += value
  if recent > 0: average /= recent.float32
  template b: untyped = app.ui
  b.layoutHorizontal:
    discard b.fillX().fitY().gap(8)
    b.node:
      discard b.size(100, 50)
      let pos = b.absoluteNodePos(b.currentNodeIndex())
      let series = [PlotSeries(fn: metricPoint, userData: cast[int](history),
        label: uiString(name), lineColor: b.themeStyle(UiStyleIndexAccent)[].fillColor)]
      discard b.customRenderCommands(b.buildPlotVertices(pos, vec2(100, 50),
        vec2(0, max(1, history[].count - 1).float32), vec2(0, maximum * 1.1'f32),
        series, resolution = max(2, min(100, history[].count)), mousePos = b.frameCtx.input.mouse))
    b.label(name & ": " & formatFloat(average.float64, ffDecimal, if metric == 0: 0 else: 2))

proc pushMetric(history: var MetricHistory, value: float32) =
  history.values[history.write] = value
  history.write = (history.write + 1) mod metricHistoryLength
  history.count = min(metricHistoryLength, history.count + 1)

proc buildSettingsWindow*(app: var UirelaysApp) =
  template b: untyped = app.ui
  b.window("Settings", 0, 0, 420, 640):
    b.scrollBox():
      discard b.fillX().fitY()
      b.layoutVertical:
        discard b.fillX().fitY().padding(12).gap(12)
        b.label("Performance")
        app.buildMetricRow("FPS", 0)
        app.buildMetricRow("Frame (ms)", 1)
        app.buildMetricRow("Build UI (ms)", 2)
        app.buildMetricRow("Draw (ms)", 3)
        b.label("Rendering")
        b.tableLayout([tableColumnFit(), tableColumnFill()], 14, 10):
          discard b.fillX().fitY()
          b.label("Render On Demand")
          var renderOnDemand = app.renderOnDemand
          discard b.checkbox("", renderOnDemand, labelledBy = b.lastNode.id)
          app.renderOnDemand = renderOnDemand
          b.label("Rounded Shapes")
          var roundedShapes = app.roundedShapes
          if b.checkbox("", roundedShapes, labelledBy = b.lastNode.id):
            app.requestRender()
          app.roundedShapes = roundedShapes
          b.label("Mesh AA Width")
          var antialiasMeshWidth = b.antialiasMeshWidth
          discard b.dragFloat(antialiasMeshWidth, 0.0'f32, 0.0'f32, 4.0'f32,
            labelledBy = b.lastNode.id)
          b.antialiasMeshWidth = antialiasMeshWidth
          b.label("UI Scale")
          var uiScale = b.fontScale
          if b.dragFloat(uiScale, 1.0'f32, 0.5'f32, 4.0'f32, labelledBy = b.lastNode.id):
            b.fontScale = uiScale
            app.requestRender()
        b.label("Windows")
        b.tableLayout([tableColumnFit(), tableColumnFill()], 14, 10):
          discard b.fillX().fitY()
          b.label("Demo")
          var showDemoWindow = app.showDemoWindow
          discard b.checkbox("", showDemoWindow, labelledBy = b.lastNode.id)
          app.showDemoWindow = showDemoWindow
          b.label("Profiler")
          discard b.checkbox("", gShowNuiProfiler, labelledBy = b.lastNode.id)
          b.label("Theme Editor")
          var showThemeEditor = b.showThemeEditor
          discard b.checkbox("", showThemeEditor, labelledBy = b.lastNode.id)
          b.showThemeEditor = showThemeEditor
          b.label("Debug Panel")
          var showDebugPanel = b.showDebugPanel
          discard b.checkbox("", showDebugPanel, labelledBy = b.lastNode.id)
          b.showDebugPanel = showDebugPanel
          b.label("Debug Panel 2")
          var showDebugPanel2 = b.showDebugPanel2
          discard b.checkbox("", showDebugPanel2, labelledBy = b.lastNode.id)
          b.showDebugPanel2 = showDebugPanel2

proc buildTools(app: var UirelaysApp) =
  template b: untyped = app.ui
  if app.showSettingsWindow: app.buildSettingsWindow()
  if app.showDemoWindow:
    b.window("Demo", 400, 100, 800, 900): b.buildDemoUi()
  if gShowNuiProfiler:
    b.window("Profiler", 1200, 100, 700, 1000): b.buildNuiProfiler()
  if b.showThemeEditor: discard b.themeEditor(app.themeEditor)
  if b.showDebugPanel:
    let viewport = b.frameCtx.viewportSize
    let left = if b.showDebugPanel2: 0.4'f32 else: 0.6'f32
    let width = if b.showDebugPanel2: 0.3'f32 else: 0.4'f32
    b.window("Debug Panel", viewport.x * left, 0, viewport.x * width, viewport.y):
      discard b.debugPanel(app.debugPanel)
      b.flushDeferredNodes()
    if b.showDebugPanel2:
      b.window("Debug Panel 2", viewport.x * 0.7'f32, 0, viewport.x * 0.3'f32, viewport.y):
        discard b.debugPanel(app.debugPanel2)
  b.keepAlive(themeEditorId)

proc tick*(app: var UirelaysApp): bool =
  ## Pump events and render once if needed. Returns true if a frame was drawn.
  if not app.initialized: raise newException(ValueError, "uirelays app is not initialized")
  if not app.running: return false
  when defined(nuigiProfiler):
    gprof.frameStart = eventHistoryIndex
  profilerFrameStart()
  prof("frame")
  when defined(nuigiProfiler):
    profilerBeginFrame(false)
  var hadEvents = false
  block:
    prof("tick")
    prof("events")
    app.inputAccum.beginInputFrame()
    var event = uri.Event()
    var carried = move(app.deferredEvents)
    app.deferredEvents = @[]
    var carriedIndex = 0
    while true:
      if carriedIndex < carried.len:
        event = carried[carriedIndex]
        inc carriedIndex
      elif not uri.pollEvent(event): break
      hadEvents = true
      # Once an event is deferred, later input events are too to keep order.
      if event.isDeferrable and
          (app.deferredEvents.len > 0 or app.inputAccum.conflictsWithFrame(event)):
        app.deferredEvents.add event
        continue
      case event.kind
      of uri.QuitEvent, uri.WindowCloseEvent:
        app.running = false
      of uri.WindowResizeEvent:
        app.width = event.x
        app.height = event.y
        app.dirty = true
      of uri.WindowMetricsEvent:
        app.applyLayout(urs.getWindowLayout())
      else:
        app.accumulateInput(event)
    if not app.running: return false
    if app.deferredEvents.len > 0: app.dirty = true
    app.input = app.inputAccum

  let active = app.ui.shouldRender(hadEvents or app.dirty)
  if app.renderOnDemand and not active:
    prof("idle")
    uri.sleep(app.idleDelayMs)
    return false
  if app.width <= 0 or app.height <= 0:
    uri.sleep(app.idleDelayMs)
    return false
  app.dirty = false

  prof("render")
  let started = getTicksNS()
  let now = getTicksNS()
  let delta = min(0.1'f32, (now - app.lastTicks).float32 / 1_000_000_000.0'f32)
  app.lastTicks = now
  block:
    prof("buildUi")
    discard app.ui.beginUiFrame(UiFrameContext(
      viewportSize: vec2(app.width.float32, app.height.float32),
      animationTick: delta,
      time: (now - app.startTicks).float32 / 1_000_000_000.0'f32,
      input: app.input))
    app.ui.windowSpace()
    app.ui.node:
      discard app.ui.fill().noHover()
      app.ui.overlays = app.ui.currentNode.id
    block:
      prof("renderUi")
      if app.onRenderUi != nil: app.onRenderUi(app)
    block:
      prof("buildTools")
      app.buildTools()
    block:
      prof("endUiFrame")
      app.ui.endUiFrame()
  let built = getTicksNS()
  block:
    prof("renderCommands")
    app.renderCommands()
  block:
    prof("present")
    urs.refresh()
  let finished = getTicksNS()
  app.buildMs = (built - started).float64 / 1_000_000.0
  app.drawMs = (finished - built).float64 / 1_000_000.0
  app.frameMs = (finished - started).float64 / 1_000_000.0
  if delta > 0: app.fps = app.fps * 0.5 + 0.5 / delta.float64
  app.metrics[0].pushMetric(app.fps.float32)
  app.metrics[1].pushMetric(app.frameMs.float32)
  app.metrics[2].pushMetric(app.buildMs.float32)
  app.metrics[3].pushMetric(app.drawMs.float32)
  inc app.renderedFrames
  true

proc run*(app: var UirelaysApp) =
  while app.running: discard app.tick()
