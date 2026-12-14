## Renderer-independent records for measured and shaped text.
##
## A `UiTextArrangement` stores the glyph IDs, font selection, positions,
## metrics, and content hash produced by the application's text measurement
## callback. The UI core caches these arrangements before a renderer turns
## them into atlas-backed meshes.

import std/hashes, nuigi/core/vecmath, nuigi/rendering/mesh

type
  UiTextFlag* {.pure.} = enum
    ## Style flags for a text run (stored in `UiNodeText.textFlags`).
    Bold
    Italic
    Underline
    Strikethrough

  UiTextFlags* = set[UiTextFlag]
    ## Set of `UiTextFlag` values applied to a text run.

  UiTextRenderMode* {.pure.} = enum
    ## Compositing mode for a rasterized text mesh.
    Gray
      ## Grayscale coverage in the atlas alpha channel; standard alpha blending.
      ## Vertex colors carry the straight text color.
    Lcd
      ## Per-channel RGB subpixel coverage; the mesh stores coverage scaled by
      ## the text alpha and the renderer composites with a per-draw blend
      ## constant (the straight text color) and a per-channel destination
      ## factor. Requires translation-only placement on the pixel grid.
    LcdOpaque
      ## Like `Lcd`, but inside a widget cache asserted opaque behind the
      ## text: the blend preserves destination alpha.

  UiTextSnapMode* {.pure.} = enum
    ## How glyph placement is aligned on one screen axis.
    Inherit
      ## Use the enclosing node's mode, falling back to the renderer's global font flags.
    Subpixel
      ## Glyphs are rasterized at `xSteps`/`ySteps` evenly spaced phases per pixel on that axis
      ## and placed on the nearest phase; the quad itself stays on whole pixels.
    Pixel
      ## Glyph origins are rounded to whole screen pixels.
    Free
      ## No snapping: glyphs sit at arbitrary subpixel positions (bilinear filtered,
      ## never LCD). Use while content moves, e.g. during scrolling.

  UiTextSnap* = object
    ## Per-axis text snapping.
    x*, y*: UiTextSnapMode
    xSteps*, ySteps*: uint8
      ## Phases per pixel for `Subpixel` on each axis (1..64); 0 means the default
      ## (4 for x, 1 for y).

  UiTextStyleField* {.pure.} = enum
    ## Properties of a `UiTextStyleRun` that override the node's text properties.
    Font
    FontSize
    Color
    UnderlineColor
    UnderlineThickness

  UiTextStyleFields* = set[UiTextStyleField]

  UiTextStyleRun* = object
    ## Style overrides for the byte range `start ..< start + length` of a text.
    ## Properties not listed in `fields` (and flags not in `addFlags`/`removeFlags`)
    ## are inherited from the node's text. Overlapping runs apply in array order.
    start*: int32
      ## First byte (UTF-8) of the range; snapped forward to a rune boundary.
    length*: int32
      ## Length of the range in bytes.
    fields*: UiTextStyleFields
      ## Which of the value fields below are overridden.
    addFlags*: UiTextFlags
      ## Flags enabled in this range (bold, italic, underline, strikethrough).
    removeFlags*: UiTextFlags
      ## Flags disabled in this range.
    fontId*: int16
      ## Font face (`UiFontId`) when `Font` is set.
    fontSize*: float32
      ## Font size in pixels (before `fontScale`) when `FontSize` is set.
    color*: UiColor
      ## Text color when `Color` is set.
    underlineColor*: UiColor
      ## Underline/strikethrough color when `UnderlineColor` is set.
    underlineThickness*: float32
      ## Underline/strikethrough thickness in pixels when `UnderlineThickness` is set.

  UiTextArrangementGlyph* = object
    fontIndex*: int32
    glyphIndex*: uint32
    pos*: Vec2
    fontSize*: float32
      ## Size of this glyph; 0 means the arrangement's `fontSize` and `textFlags` apply.
    textFlags*: UiTextFlags
      ## Style flags of this glyph; only used when `fontSize` > 0.
    hasColor*: bool
      ## When set, `color` replaces the draw color (its alpha scales the draw color's alpha).
    color*: UiColor

  UiTextDecoration* = object
    ## Underline or strikethrough rectangle of a styled arrangement, relative to the text origin.
    x0*, x1*, y*, thickness*: float32
    hasColor*: bool
      ## When false the node's text color is used.
    color*: UiColor

  UiTextLayoutOptions* = object
    ## Optional line layout overrides for a text arrangement; zero means natural.
    firstLineOffset*: float32
      ## Start x of the first line (layout pixels). Shrinks the width available to that line.
    lineHeight*: float32
      ## Distance between lines. Lets runs with different fonts share one line grid.
    baseline*: float32
      ## Distance from the top of a line to its baseline (defaults to the font ascent).

  UiTextArrangement* = object
    fontSize*: float32
    textFlags*: UiTextFlags
    size*: Vec2
    ascent*: float32
    descent*: float32
    glyphs*: seq[UiTextArrangementGlyph]
    contentHash*: Hash
    firstLineOffset*: float32
      ## Horizontal start of the first line; the glyphs of the first line are shifted by it
      ## and it reduces the width available to that line when wrapping.
    numLines*: int32
      ## Number of lines including a leading empty line that was left because the first word
      ## did not fit next to `firstLineOffset`.
    lastLineWidth*: float32
      ## X coordinate of the end of the last line (includes `firstLineOffset` for a single line),
      ## where a following run of text would continue.
    lineEnds*: seq[float32]
      ## X coordinate of the end of every line (empty if the measure callback doesn't provide it).
    decorations*: seq[UiTextDecoration]
      ## Underline/strikethrough rectangles; only filled for arrangements of text with style runs.
    hasGlyphColors*: bool
      ## Some glyph carries its own color, so the mesh cannot use LCD compositing.

func isDefault*(options: UiTextLayoutOptions): bool {.inline.} =
  options.firstLineOffset == 0.0'f32 and options.lineHeight == 0.0'f32 and options.baseline == 0.0'f32

func `==`*(a, b: UiTextLayoutOptions): bool {.inline.} =
  a.firstLineOffset == b.firstLineOffset and a.lineHeight == b.lineHeight and a.baseline == b.baseline

func hash*(options: UiTextLayoutOptions): Hash =
  !$(options.firstLineOffset.hash !& options.lineHeight.hash !& options.baseline.hash)

func textFlagBits*(flags: UiTextFlags): uint64 {.inline.} =
  ## Bit representation of `flags` for hashing and cache keys.
  result = 0'u64
  if UiTextFlag.Bold in flags:
    result = result or 1'u64
  if UiTextFlag.Italic in flags:
    result = result or 2'u64
  if UiTextFlag.Underline in flags:
    result = result or 4'u64
  if UiTextFlag.Strikethrough in flags:
    result = result or 8'u64

const hashSeed = cast[Hash](uint((14695981039346656037'u64 shr 1) and uint64(high(uint))))

func mixHash(h, v: Hash): Hash {.inline.} =
  ## Order-sensitive combination (`!&` collides for swapped values such as color channels).
  cast[Hash]((cast[uint64](h) xor cast[uint64](v)) * 1099511628211'u64)

func hash*(c: UiColor): Hash =
  mixHash(mixHash(mixHash(mixHash(hashSeed, c.r.hash), c.g.hash), c.b.hash), c.a.hash)

func hash*(g: UiTextArrangementGlyph): Hash =
  result = mixHash(mixHash(mixHash(hashSeed, g.fontIndex.hash), g.glyphIndex.hash), g.pos.hash)
  if g.fontSize > 0.0'f32:
    result = mixHash(mixHash(result, g.fontSize.hash), textFlagBits(g.textFlags).hash)
  if g.hasColor:
    result = mixHash(result, g.color.hash)

func hash*(d: UiTextDecoration): Hash =
  result = mixHash(mixHash(mixHash(hashSeed, d.x0.hash), d.x1.hash), d.y.hash)
  result = mixHash(mixHash(result, d.thickness.hash), d.hasColor.hash)
  result = mixHash(result, d.color.hash)
func sameColor(a, b: UiColor): bool {.inline.} =
  a.r == b.r and a.g == b.g and a.b == b.b and a.a == b.a

func `==`*(a, b: UiTextStyleRun): bool =
  a.start == b.start and a.length == b.length and a.fields == b.fields and
    a.addFlags == b.addFlags and a.removeFlags == b.removeFlags and a.fontId == b.fontId and
    a.fontSize == b.fontSize and sameColor(a.color, b.color) and
    sameColor(a.underlineColor, b.underlineColor) and a.underlineThickness == b.underlineThickness

func hash*(r: UiTextStyleRun): Hash =
  result = mixHash(mixHash(mixHash(hashSeed, r.start.hash), r.length.hash), textFlagBits(r.addFlags).hash)
  result = mixHash(result, textFlagBits(r.removeFlags).hash)
  if UiTextStyleField.Font in r.fields: result = mixHash(result, r.fontId.hash)
  if UiTextStyleField.FontSize in r.fields: result = mixHash(result, r.fontSize.hash)
  if UiTextStyleField.Color in r.fields: result = mixHash(result, r.color.hash)
  if UiTextStyleField.UnderlineColor in r.fields: result = mixHash(result, r.underlineColor.hash)
  if UiTextStyleField.UnderlineThickness in r.fields: result = mixHash(result, r.underlineThickness.hash)
