## ANSI terminal backend for nuigi.
##
## The backend uses one terminal cell as one nuigi layout unit. It consumes the
## ordinary non-mesh render command stream produced by `endUiFrame`.

import std/[math, syncio]
import nuigi
import nuigi/core/vecmath
import nuigi/rendering/mesh
import ./[terminal_input, terminal_unicode]

include nuigi/util/compat2

export terminal_input, terminal_unicode

when defined(windows):
  type
    WinHandle = pointer
    WinDword = uint32
    WinBool = int32
    WinCoord = object
      x, y: int16
    WinSmallRect = object
      left, top, right, bottom: int16
    WinConsoleScreenBufferInfo = object
      size, cursorPosition: WinCoord
      attributes: uint16
      window: WinSmallRect
      maximumWindowSize: WinCoord

  proc getStdHandle(kind: int32): WinHandle {.
    stdcall, dynlib: "kernel32", importc: "GetStdHandle".}
  proc getConsoleMode(handle: WinHandle, mode: ptr WinDword): WinBool {.
    stdcall, dynlib: "kernel32", importc: "GetConsoleMode".}
  proc setConsoleMode(handle: WinHandle, mode: WinDword): WinBool {.
    stdcall, dynlib: "kernel32", importc: "SetConsoleMode".}
  proc getConsoleScreenBufferInfo(handle: WinHandle,
    info: ptr WinConsoleScreenBufferInfo): WinBool {.
    stdcall, dynlib: "kernel32", importc: "GetConsoleScreenBufferInfo".}

  const
    StdInputHandle = -10'i32
    StdOutputHandle = -11'i32
    EnableVirtualTerminalProcessing = 0x0004.WinDword
    EnableVirtualTerminalInput = 0x0200.WinDword
    EnableLineInput = 0x0002.WinDword
    EnableEchoInput = 0x0004.WinDword

  var oldInputMode, oldOutputMode: WinDword

  proc terminalKbhit(): cint {.cdecl, dynlib: "msvcrt", importc: "_kbhit".}
  proc terminalGetch(): cint {.cdecl, dynlib: "msvcrt", importc: "_getch".}

  proc initConsole() =
    assumeSyncBlock:
      let inputHandle = getStdHandle(StdInputHandle)
      let outputHandle = getStdHandle(StdOutputHandle)
      if getConsoleMode(inputHandle, oldInputMode.addr) != 0:
        discard setConsoleMode(inputHandle,
          (oldInputMode or EnableVirtualTerminalInput) and not (EnableLineInput or EnableEchoInput))
      if getConsoleMode(outputHandle, oldOutputMode.addr) != 0:
        discard setConsoleMode(outputHandle, oldOutputMode or EnableVirtualTerminalProcessing)

  proc deinitConsole() =
    assumeSyncBlock:
      if oldInputMode != 0:
        discard setConsoleMode(getStdHandle(StdInputHandle), oldInputMode)
      if oldOutputMode != 0:
        discard setConsoleMode(getStdHandle(StdOutputHandle), oldOutputMode)
else:
  import std/terminal
  import posix, termios

  var oldTerminalMode: Termios
  var hasOldTerminalMode = false

  proc terminalKbhit(): cint =
    var timeout = Timeval(tv_sec: Time(0), tv_usec: 0)
    var descriptors: TFdSet
    FD_ZERO(descriptors)
    FD_SET(STDIN_FILENO, descriptors)
    discard select(STDIN_FILENO + 1, descriptors.addr, nil, nil, timeout.addr)
    FD_ISSET(STDIN_FILENO, descriptors)

  proc terminalGetch(): cint =
    var value: char
    if posix.read(STDIN_FILENO, value.addr, 1) == 1:
      return value.ord.cint
    -1

  proc initConsole() =
    if tcGetAttr(STDIN_FILENO, oldTerminalMode.addr) == 0:
      hasOldTerminalMode = true
      var mode = oldTerminalMode
      mode.c_lflag = mode.c_lflag and not Cflag(ICANON or ECHO)
      mode.c_cc[VMIN] = 0.char
      mode.c_cc[VTIME] = 0.char
      discard tcSetAttr(STDIN_FILENO, TCSANOW, mode.addr)

  proc deinitConsole() =
    if hasOldTerminalMode:
      discard tcSetAttr(STDIN_FILENO, TCSANOW, oldTerminalMode.addr)

const
  EnterAlternateScreen = "\e[?47h\e[?1049h"
  ExitAlternateScreen = "\e[?47l\e[?1049l"
  DisableAutoWrap = "\e[?7l"
  EnableAutoWrap = "\e[?7h"
  EnableMouse = "\e[?1002h\e[?1003h\e[?1006h"
  DisableMouse = "\e[?1002l\e[?1003l\e[?1006l"
  DisableKittyKeyboard = "\e[<u"

const DefaultKittyKeyboardFlags* = 25

type
  TerminalColor* = object
    r*, g*, b*: uint8

  TerminalCell* = object
    grapheme*: string
    foreground*, background*: TerminalColor
    continuation*: bool

  CellRect = object
    x, y, w, h: int

  TerminalBackend* = object
    width*, height*: int
    hadEvents*: bool
    lastEvents*: seq[TerminalInputEvent]
    cells: seq[TerminalCell]
    previousCells: seq[TerminalCell]
    inputParser: TerminalInputParser
    input*: UiInputSnapshot
    kittyKeyboard: bool
    requestedKittyKeyboardFlags: int
    active*: bool
    sizeOverrideWidth*, sizeOverrideHeight*: int
      ## When both are positive, used instead of the real console size (for headless testing).

proc rgb(color: UiColor): TerminalColor =
  return TerminalColor(
    r: uint8(clamp(round(color.r * 255.0'f32), 0.0'f32, 255.0'f32)),
    g: uint8(clamp(round(color.g * 255.0'f32), 0.0'f32, 255.0'f32)),
    b: uint8(clamp(round(color.b * 255.0'f32), 0.0'f32, 255.0'f32)),
  )

func intersection(a, b: CellRect): CellRect =
  let x2 = min(a.x + a.w, b.x + b.w)
  let y2 = min(a.y + a.h, b.y + b.h)
  let x = max(a.x, b.x)
  let y = max(a.y, b.y)
  return CellRect(x: x, y: y, w: max(0, x2 - x), h: max(0, y2 - y))

func contains(rect: CellRect, x, y: int): bool {.inline.} =
  return x >= rect.x and y >= rect.y and x < rect.x + rect.w and y < rect.y + rect.h

func snapToCell(v: float32): int {.inline.} =
  floor(v + 0.5'f32).int

func cellCenter(x, y: int): Vec2 {.inline.} =
  ## Cell `c` shows layout content snapped to `c`, i.e. the range [c - 0.5, c + 0.5).
  # Concrete int params: Nimony cannot lower `.float32` on a generic
  # SomeInteger union (see nimony_compat.md).
  vec2(x.float32 + 0.5'f32, y.float32 + 0.5'f32)

proc transformedCellRect(transform: UiAffine2, pos, size: Vec2): CellRect =
  # Round both edges (instead of floor/ceil) so fractionally positioned layouts
  # (e.g. percentage sized popups) keep 1-cell items 1 cell wide and adjacent
  # rects tile without overlap. Non-empty rects always cover at least one cell.
  let bounds = transformedRectAabb(transform, pos, size)
  let x = snapToCell(bounds.pos.x)
  let y = snapToCell(bounds.pos.y)
  var x1 = snapToCell(bounds.pos.x + bounds.size.x)
  var y1 = snapToCell(bounds.pos.y + bounds.size.y)
  if x1 == x and bounds.size.x > 0: x1 = x + 1
  if y1 == y and bounds.size.y > 0: y1 = y + 1
  return CellRect(x: x, y: y, w: max(0, x1 - x), h: max(0, y1 - y))

proc terminalMeasureText*(text: openArray[char], fontId: UiFontId,
    fontSize: float32, maxWidth: float32, textFlags: UiTextFlags): UiTextArrangement {.raises: [].} =
  let cellLimit = if maxWidth > 0: max(1, floor(maxWidth).int) else: 0
  let measured = terminalTextSize(text, cellLimit)
  return UiTextArrangement(
    fontSize: 1.0'f32,
    textFlags: textFlags,
    size: vec2(measured.width.float32, measured.height.float32),
    ascent: 1.0'f32,
    descent: 0.0'f32,
  )

proc newTerminalBuilder*(): UiBuilder =
  return newBuilder(terminalMeasureText, textHeight = 1.0'f32,
    backendType = UiBackendType.Terminal)

proc resize(backend: var TerminalBackend, width, height: int) =
  let oldWidth = backend.width
  let oldHeight = backend.height
  backend.width = max(1, width)
  backend.height = max(1, height)
  backend.cells.setLen(backend.width * backend.height)
  if backend.width != oldWidth or backend.height != oldHeight:
    backend.previousCells.setLen(0)

proc terminalSize(): tuple[width, height: int] =
  when defined(windows):
    var info = default(WinConsoleScreenBufferInfo)
    if getConsoleScreenBufferInfo(getStdHandle(StdOutputHandle), info.addr) != 0:
      return (width: max(1, info.window.right.int - info.window.left.int + 1),
        height: max(1, info.window.bottom.int - info.window.top.int + 1))
    return (width: 80, height: 24)
  else:
    try:
      return (width: max(1, terminalWidth()), height: max(1, terminalHeight()))
    except CatchableError:
      return (width: 80, height: 24)

proc currentSize(backend: TerminalBackend): tuple[width, height: int] =
  if backend.sizeOverrideWidth > 0 and backend.sizeOverrideHeight > 0:
    return (width: backend.sizeOverrideWidth, height: backend.sizeOverrideHeight)
  terminalSize()

proc cell*(backend: TerminalBackend, x, y: int): lent TerminalCell =
  ## Cell rendered by the last `render` call. `x`/`y` must be inside the grid.
  backend.cells[y * backend.width + x]

proc setEscapeTimeout*(backend: var TerminalBackend, timeoutMs: int) =
  backend.inputParser.setEscapeTimeout(timeoutMs)

proc init*(backend: var TerminalBackend,
  kittyKeyboardFlags = DefaultKittyKeyboardFlags,
  escapeTimeoutMs = DefaultEscapeTimeoutMs) =
  if backend.active:
    return
  let size = backend.currentSize()
  backend.resize(size.width, size.height)
  backend.previousCells.setLen(0)
  backend.setEscapeTimeout(escapeTimeoutMs)
  backend.kittyKeyboard = false
  backend.requestedKittyKeyboardFlags = kittyKeyboardFlags and 0x1f
  backend.active = true
  when defined(nimony):
    initConsole()
    stdout.write(EnterAlternateScreen & DisableAutoWrap & "\e[2J\e[H\e[?25l")
    stdout.write(EnableMouse)
    if backend.requestedKittyKeyboardFlags != 0:
      stdout.write("\e[>" & $backend.requestedKittyKeyboardFlags & "u")
      stdout.write("\e[?u")
    stdout.write("\e[18t")
    stdout.flushFile()
  else:
    try:
      initConsole()
      stdout.write(EnterAlternateScreen & DisableAutoWrap & "\e[2J\e[H\e[?25l")
      stdout.write(EnableMouse)
      if backend.requestedKittyKeyboardFlags != 0:
        stdout.write("\e[>" & $backend.requestedKittyKeyboardFlags & "u")
        stdout.write("\e[?u")
      stdout.write("\e[18t")
      stdout.flushFile()
    except CatchableError:
      discard

proc deinit*(backend: var TerminalBackend) =
  if not backend.active:
    return
  backend.active = false
  when defined(nimony):
    if backend.requestedKittyKeyboardFlags != 0:
      stdout.write(DisableKittyKeyboard)
    stdout.write(DisableMouse)
    stdout.write("\e[0m\e[?25h" & EnableAutoWrap & ExitAlternateScreen)
    stdout.flushFile()
    deinitConsole()
  else:
    try:
      if backend.requestedKittyKeyboardFlags != 0:
        stdout.write(DisableKittyKeyboard)
      stdout.write(DisableMouse)
      stdout.write("\e[0m\e[?25h" & EnableAutoWrap & ExitAlternateScreen)
      stdout.flushFile()
      deinitConsole()
    except CatchableError:
      discard

proc readAvailableInput*(): string =
  var input = ""
  when defined(nimony):
    while terminalKbhit() != 0:
      let value = terminalGetch()
      if value >= 0:
        input.add char(value)
  else:
    try:
      while terminalKbhit() != 0:
        let value = terminalGetch()
        if value >= 0:
          input.add char(value)
    except CatchableError:
      discard
  return input

proc beginInputFrame(backend: var TerminalBackend) =
  inc backend.input.frameIndex
  backend.input.mouseDelta = vec2(0.0'f32)
  backend.input.wheel = vec2(0.0'f32)
  backend.input.mousePressed = {}
  backend.input.mouseClickCount = 0
  backend.input.mouseReleased = {}
  backend.input.keysPressed = {}
  backend.input.keysReleased = {}
  backend.input.keysRepeated = {}
  backend.input.textInput.setLen(0)
  backend.input.events.setLen(0)
  if not backend.kittyKeyboard:
    backend.input.keysDown = {}

proc applyInputEvent(backend: var TerminalBackend, event: TerminalInputEvent) =
  case event.kind
  of TerminalText:
    backend.input.textInput.add event.text
    backend.input.modsDown = event.textMods
    backend.input.events.add UiEvent(kind: ueText, mouse: backend.input.mouse,
      text: event.text, mods: event.textMods)
  of TerminalKey:
    backend.input.modsDown = event.keyMods
    case event.action
    of InputPress:
      backend.input.keysDown.incl event.key
      backend.input.keysPressed.incl event.key
      backend.input.events.add UiEvent(kind: ueKeyDown, mouse: backend.input.mouse,
        key: event.key, mods: event.keyMods)
    of InputRepeat:
      backend.input.keysDown.incl event.key
      backend.input.keysRepeated.incl event.key
      backend.input.events.add UiEvent(kind: ueKeyRepeat, mouse: backend.input.mouse,
        key: event.key, mods: event.keyMods)
    of InputRelease:
      backend.input.keysDown.excl event.key
      backend.input.keysReleased.incl event.key
      backend.input.events.add UiEvent(kind: ueKeyUp, mouse: backend.input.mouse,
        key: event.key, mods: event.keyMods)
  of TerminalMouseButton:
    let oldMouse = backend.input.mouse
    backend.input.mouse = cellCenter(event.buttonX, event.buttonY)
    backend.input.mouseDelta += backend.input.mouse - oldMouse
    backend.input.modsDown = event.buttonMods
    case event.mouseAction
    of InputPress:
      backend.input.mouseDown.incl event.button
      backend.input.mousePressed.incl event.button
      if event.button == MouseLeft:
        backend.input.mouseClickCount = 1
      backend.input.events.add UiEvent(kind: ueMouseDown, mouse: backend.input.mouse,
        button: event.button, clickCount: 1, mods: event.buttonMods)
    of InputRelease:
      backend.input.mouseDown.excl event.button
      backend.input.mouseReleased.incl event.button
      backend.input.events.add UiEvent(kind: ueMouseUp, mouse: backend.input.mouse,
        button: event.button, mods: event.buttonMods)
    of InputRepeat:
      discard
  of TerminalMouseMove:
    let oldMouse = backend.input.mouse
    backend.input.mouse = cellCenter(event.moveX, event.moveY)
    backend.input.mouseDelta += backend.input.mouse - oldMouse
    backend.input.modsDown = event.moveMods
    backend.input.events.add UiEvent(kind: ueMouseMove, mouse: backend.input.mouse,
      delta: backend.input.mouse - oldMouse, mods: event.moveMods)
  of TerminalMouseWheel:
    backend.input.mouse = cellCenter(event.wheelX, event.wheelY)
    backend.input.wheel.y += event.wheelDelta.float32
    backend.input.modsDown = event.wheelMods
    backend.input.events.add UiEvent(kind: ueWheel, mouse: backend.input.mouse,
      delta: vec2(0.0'f32, event.wheelDelta.float32), mods: event.wheelMods)
  of TerminalGridSize:
    backend.resize(event.width, event.height)
  of TerminalKittyFlags:
    backend.kittyKeyboard = event.kittyFlags != 0
  of TerminalPixelSize, TerminalCellPixelSize:
    discard

proc pollInput*(backend: var TerminalBackend,
    inputBytes: openArray[char]): UiInputSnapshot =
  backend.beginInputFrame()
  backend.hadEvents = false
  backend.lastEvents = backend.inputParser.parseInput(inputBytes)
  backend.hadEvents = backend.lastEvents.len > 0
  for eventIndex in 0 ..< backend.lastEvents.len:
    let event = backend.lastEvents[eventIndex]
    backend.applyInputEvent(event)

  let size = backend.currentSize()
  if size.width != backend.width or size.height != backend.height:
    backend.resize(size.width, size.height)
    backend.hadEvents = true
  backend.input

proc pollInput*(backend: var TerminalBackend): UiInputSnapshot =
  let inputBytes = readAvailableInput()
  backend.pollInput(inputBytes)

proc clear(backend: var TerminalBackend) =
  let blank = TerminalCell(grapheme: " ", foreground: TerminalColor(r: 255, g: 255, b: 255))
  for cell in backend.cells.mitems:
    cell = blank

proc clearWideCell(backend: var TerminalBackend, x, y: int) =
  if x < 0 or x >= backend.width or y < 0 or y >= backend.height:
    return
  let index = y * backend.width + x
  if backend.cells[index].continuation and x > 0:
    backend.cells[index - 1].grapheme = " "
  if x + 1 < backend.width and backend.cells[index + 1].continuation:
    backend.cells[index + 1] = TerminalCell(grapheme: " ")

proc putCell(backend: var TerminalBackend, x, y: int, grapheme: string, width: int,
    foreground: TerminalColor, clip: CellRect) =
  if width <= 0 or not clip.contains(x, y) or x < 0 or x >= backend.width or
      y < 0 or y >= backend.height or x + width > min(backend.width, clip.x + clip.w):
    return
  backend.clearWideCell(x, y)
  let index = y * backend.width + x
  backend.cells[index].grapheme = grapheme
  backend.cells[index].foreground = foreground
  backend.cells[index].continuation = false
  for offset in 1 ..< width:
    backend.clearWideCell(x + offset, y)
    backend.cells[index + offset].grapheme = ""
    backend.cells[index + offset].foreground = foreground
    backend.cells[index + offset].continuation = true

proc blend(dst: TerminalColor, src: UiColor): TerminalColor =
  ## Source-over blend of `src` onto the opaque cell color `dst`.
  let a = clamp(src.a, 0.0'f32, 1.0'f32)
  # `a` is a parameter, not a capture: Nimony rejects non-closure nested
  # procs that access outer locals (see nimony_compat.md).
  proc channel(d: uint8, s: float32, a: float32): uint8 =
    uint8(clamp(round(d.float32 * (1.0'f32 - a) + s * 255.0'f32 * a), 0.0'f32, 255.0'f32))
  TerminalColor(r: channel(dst.r, src.r, a), g: channel(dst.g, src.g, a), b: channel(dst.b, src.b, a))

proc fillRect(backend: var TerminalBackend, rect, clip: CellRect, color: UiColor) =
  if color.a <= 0.0'f32:
    return
  let area = intersection(intersection(rect, clip), CellRect(x: 0, y: 0, w: backend.width, h: backend.height))
  let opaque = color.a >= 1.0'f32
  let background = color.rgb
  for y in area.y ..< area.y + area.h:
    for x in area.x ..< area.x + area.w:
      backend.clearWideCell(x, y)
      let index = y * backend.width + x
      backend.cells[index].grapheme = " "
      backend.cells[index].background =
        if opaque: background else: backend.cells[index].background.blend(color)
      backend.cells[index].continuation = false

proc drawLine(backend: var TerminalBackend, first, last: Vec2, color: UiColor, clip: CellRect) =
  var x0 = round(first.x).int
  var y0 = round(first.y).int
  let x1 = round(last.x).int
  let y1 = round(last.y).int
  let dx = abs(x1 - x0)
  let sx = if x0 < x1: 1 else: -1
  let dy = -abs(y1 - y0)
  let sy = if y0 < y1: 1 else: -1
  var error = dx + dy
  let glyph = if dx > -dy * 2: "─" elif -dy > dx * 2: "│" elif sx == sy: "╲" else: "╱"
  while true:
    backend.putCell(x0, y0, glyph, 1, color.rgb, clip)
    if x0 == x1 and y0 == y1:
      break
    let doubled = error * 2
    if doubled >= dy:
      error += dy
      x0 += sx
    if doubled <= dx:
      error += dx
      y0 += sy

proc drawStroke(backend: var TerminalBackend, rect, clip: CellRect, color: UiColor) =
  if rect.w <= 0 or rect.h <= 0:
    return
  let right = rect.x + rect.w - 1
  let bottom = rect.y + rect.h - 1
  for x in rect.x .. right:
    backend.putCell(x, rect.y, (if x == rect.x: "┌" elif x == right: "┐" else: "─"), 1, color.rgb, clip)
    if bottom != rect.y:
      backend.putCell(x, bottom, (if x == rect.x: "└" elif x == right: "┘" else: "─"), 1, color.rgb, clip)
  for y in rect.y + 1 ..< bottom:
    backend.putCell(rect.x, y, "│", 1, color.rgb, clip)
    if right != rect.x:
      backend.putCell(right, y, "│", 1, color.rgb, clip)

proc drawText(backend: var TerminalBackend, pos: Vec2, text: openArray[char], color: UiColor,
    clip: CellRect, wrap: bool) =
  var x = snapToCell(pos.x)
  var y = snapToCell(pos.y)
  let lineStart = x
  for grapheme in text.terminalGraphemes:
    if grapheme.newline:
      x = lineStart
      inc y
      continue
    if wrap and x > lineStart and x + grapheme.width > clip.x + clip.w:
      x = lineStart
      inc y
    backend.putCell(x, y, grapheme.text, grapheme.width, color.rgb, clip)
    x += grapheme.width

proc appendCursorPosition(output: var string, x, y: int) =
  output.add "\e["
  output.add $(y + 1)
  output.add ";"
  output.add $(x + 1)
  output.add "H"

proc appendCellStyle(output: var string, cell: TerminalCell) =
  output.add "\e[38;2;" & $cell.foreground.r & ";" & $cell.foreground.g & ";" & $cell.foreground.b & "m"
  output.add "\e[48;2;" & $cell.background.r & ";" & $cell.background.g & ";" & $cell.background.b & "m"

proc appendCell(output: var string, cell: TerminalCell, x, y: int) =
  if cell.continuation:
    return
  output.appendCursorPosition(x, y)
  output.appendCellStyle(cell)
  output.add cell.grapheme

proc snapshotCells(backend: var TerminalBackend) =
  backend.previousCells.setLen(backend.cells.len)
  for i in 0 ..< backend.cells.len:
    backend.previousCells[i] = backend.cells[i]

proc render*(backend: var TerminalBackend, builder: var UiBuilder) =
  backend.clear()
  let screen = CellRect(x: 0, y: 0, w: backend.width, h: backend.height)
  var clips = @[screen]
  var transforms = @[identityAffine2()]

  for command in builder.frameOutput.commands:
    let transform = transforms[^1]
    case command.kind
    of CmdTransformPush:
      transforms.add applyNodeRenderTransform(transform, command.pivot, command.offset,
        command.rotation, command.scale)
    of CmdTransformPop:
      if transforms.len > 1:
        discard transforms.pop()
    of CmdClipPush:
      clips.add intersection(clips[^1], transformedCellRect(transform, command.pos, command.size))
    of CmdClipPop:
      if clips.len > 1:
        discard clips.pop()
    of CmdRectFill:
      backend.fillRect(transformedCellRect(transform, command.pos, command.size), clips[^1], command.color)
    of CmdRectStroke:
      backend.drawStroke(transformedCellRect(transform, command.pos, command.size), clips[^1], command.color)
    of CmdCircleFill:
      let center = transform.transformPoint2(command.pos)
      let radius = max(0, round(command.radius).int)
      for y in -radius .. radius:
        let span = floor(sqrt(max(0.0, float(radius * radius - y * y)))).int
        backend.fillRect(CellRect(x: round(center.x).int - span, y: round(center.y).int + y,
          w: span * 2 + 1, h: 1), clips[^1], command.color)
    of CmdLine:
      backend.drawLine(transform.transformPoint2(command.pos), transform.transformPoint2(command.pos2),
        command.color, clips[^1])
    of CmdText:
      let textIndex = command.textIndex.int - 1
      if textIndex >= 0 and textIndex < builder.frame.texts.len:
        let nodeText {.cursor.} = builder.frame.texts[textIndex]
        let wrap = command.nodeIndex >= 0 and command.nodeIndex.int < builder.frame.nodes.len and
          WrapText in builder.frame.nodes[command.nodeIndex.int].flags
        backend.drawText(transform.transformPoint2(command.pos), nodeText.text.toOpenArray,
          nodeText.textColor, clips[^1], wrap)
    of CmdImage:
      let rect = transformedCellRect(transform, command.pos, command.size)
      backend.fillRect(rect, clips[^1], command.color)
      for y in rect.y ..< rect.y + rect.h:
        for x in rect.x ..< rect.x + rect.w:
          backend.putCell(x, y, "░", 1, command.color.rgb, clips[^1])
    of CmdRawVertices, CmdRenderTarget:
      discard

  var output = newStringOfCap(backend.width * backend.height * 2)
  let fullRedraw = backend.previousCells.len != backend.cells.len
  for y in 0 ..< backend.height:
    var lineChanged = fullRedraw
    var lineHasWideGlyph = false
    for x in 0 ..< backend.width:
      let index = y * backend.width + x
      if backend.cells[index].continuation or
          (not fullRedraw and backend.previousCells[index].continuation):
        lineHasWideGlyph = true
      if not fullRedraw and backend.cells[index] != backend.previousCells[index]:
        lineChanged = true

    if not lineChanged:
      continue
    if fullRedraw or lineHasWideGlyph:
      for x in 0 ..< backend.width:
        output.appendCell(backend.cells[y * backend.width + x], x, y)
    else:
      for x in 0 ..< backend.width:
        let index = y * backend.width + x
        if backend.cells[index] != backend.previousCells[index]:
          output.appendCell(backend.cells[index], x, y)

  output.add "\e[0m"
  stdout.write(output)
  stdout.flushFile()
  backend.snapshotCells()
