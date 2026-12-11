## Renderer-independent records for measured and shaped text.
##
## A `UiTextArrangement` stores the glyph IDs, font selection, positions,
## metrics, and content hash produced by the application's text measurement
## callback. The UI core caches these arrangements before a renderer turns
## them into atlas-backed meshes.

import std/hashes, nuigi/core/vecmath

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

  UiTextArrangementGlyph* = object
    fontIndex*: int32
    glyphIndex*: uint32
    pos*: Vec2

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

func hash*(g: UiTextArrangementGlyph): Hash =
  !$(g.fontIndex.hash !& g.glyphIndex.hash !& g.pos.hash)
