when defined(nimony):
  {.feature: "lenientnils".}


## Single-line and multiline text inputs with persistent cursor state.

import std/[math, unicode]
import nuigi
import nuigi/core/vecmath
import nuigi/debug/profiler
import nuigi/text/graphemes

when defined(nimony):
  import std/assertions

type TextFieldStorage* = ref object of UiNodeStorageData
  cursorPos*: int
  selectionAnchor*: int
  selectionActive*: bool
  scrollOffsetX*: float32
  dragAnchor: int
  draggingSelection: bool
  textNodeIndex: int
  selectionNodeIndex: int
  cursorNodeIndex: int
  textWidth: float32
  cursorX: float32
  selectionX: float32
  selectionWidth: float32
  scrollOffsetY*: float32
  boxContentIndex: int
  boxCursorY: float32
  boxLineHeight: float32
  boxContentHeight: float32
  boxPreferredX: float32
  boxHasPreferredX: bool
  boxManualScroll: bool
  boxAtLineEnd: bool
  boxViewportWidth: float32
  boxText: string
  boxHint: string
  boxWrap: bool
  boxFitY: bool
  boxFillX: bool
  boxFocused: bool

type TextBoxStorage* = TextFieldStorage

type TextBoxFlag* = enum
  TextBoxWrap, TextBoxFillX, TextBoxFitY

type
  TextBoxEnterBehavior* {.pure.} = enum
    InsertNewline, Submit
  TextBoxResult* {.pure.} = enum
    NoChange, TextChanged, Submitted, Cancelled

proc getOrCreateTextFieldStorage*(b: var UiBuilder, node: ptr UiNode): TextFieldStorage =
  let existing = nodeStorageGet(b, node)
  if existing != nil:
    return cast[TextFieldStorage](existing)
  var storage = TextFieldStorage(
    textNodeIndex: -1, selectionNodeIndex: -1, cursorNodeIndex: -1)
  nodeStorage(b, node, storage)
  return storage

proc getOrCreateTextBoxStorage*(b: var UiBuilder, node: ptr UiNode): TextBoxStorage =
  getOrCreateTextFieldStorage(b, node)

proc isWhitespaceAt(text: string, position: int): bool =
  if position >= 0 and position < text.len:
    text.runeAt(position).isWhiteSpace
  else:
    false

proc previousWordBoundary(text: string, position: int): int =
  result = text.graphemeBoundaryAtOrBefore(position)
  while result > 0:
    let previous = text.previousGraphemeBoundary(result)
    if not text.isWhitespaceAt(previous):
      break
    result = previous
  while result > 0:
    let previous = text.previousGraphemeBoundary(result)
    if text.isWhitespaceAt(previous):
      break
    result = previous

proc nextWordBoundary(text: string, position: int): int =
  result = text.graphemeBoundaryAtOrBefore(position)
  while result < text.len and not text.isWhitespaceAt(result):
    result = text.nextGraphemeBoundary(result)
  while result < text.len and text.isWhitespaceAt(result):
    result = text.nextGraphemeBoundary(result)

type TextFieldCharacterClass = enum
  CharacterWhitespace
  CharacterWord
  CharacterOther

proc characterClassAt(text: string, position: int): TextFieldCharacterClass =
  if position >= 0 and position < text.len:
    let rune = text.runeAt(position)
    if rune.isWhiteSpace:
      CharacterWhitespace
    elif rune.isAlpha or (rune.int >= ord('0') and rune.int <= ord('9')) or
        rune.int == ord('_'):
      CharacterWord
    else:
      CharacterOther
  else:
    CharacterOther

proc selectWordAt(text: string, storage: TextFieldStorage, position: int) =
  if text.len == 0:
    storage.cursorPos = 0
    storage.selectionActive = false
    return

  var first = text.graphemeBoundaryAtOrBefore(position)
  if first == text.len:
    first = text.previousGraphemeBoundary(first)
  let characterClass = text.characterClassAt(first)
  var last = text.nextGraphemeBoundary(first)

  if characterClass != CharacterOther:
    while first > 0:
      let previous = text.previousGraphemeBoundary(first)
      if text.characterClassAt(previous) != characterClass:
        break
      first = previous
    while last < text.len and text.characterClassAt(last) == characterClass:
      last = text.nextGraphemeBoundary(last)

  storage.selectionAnchor = first
  storage.cursorPos = last
  storage.selectionActive = first != last

proc hasSelection(storage: TextFieldStorage): bool {.inline.} =
  storage.selectionActive and storage.selectionAnchor != storage.cursorPos

proc selectionRange(storage: TextFieldStorage): tuple[first, last: int] =
  (min(storage.selectionAnchor, storage.cursorPos),
    max(storage.selectionAnchor, storage.cursorPos))

proc replaceRange(text: var string, first, last: int, replacement: string) =
  var updated = newStringOfCap(text.len - (last - first) + replacement.len)
  if first > 0:
    updated.add(text[0 ..< first])
  updated.add(replacement)
  if last < text.len:
    updated.add(text[last .. text.high])
  text = updated

proc deleteSelection(text: var string, storage: TextFieldStorage): bool =
  if not storage.hasSelection:
    return false
  let selected = storage.selectionRange
  text.replaceRange(selected.first, selected.last, "")
  storage.cursorPos = selected.first
  storage.selectionActive = false
  true

proc sanitizedSingleLine(text: string): string =
  result = newStringOfCap(text.len)
  for rune in text.runes:
    if rune != Rune(0x0a) and rune != Rune(0x0d):
      result.add($rune)

proc insertText(text: var string, storage: TextFieldStorage, insertedText: string) =
  let inserted = insertedText.sanitizedSingleLine
  discard text.deleteSelection(storage)
  if inserted.len == 0:
    return
  text.replaceRange(storage.cursorPos, storage.cursorPos, inserted)
  storage.cursorPos += inserted.len
  storage.selectionActive = false

proc moveCursor(storage: TextFieldStorage, target: int, selecting: bool) =
  if selecting:
    if not storage.selectionActive:
      storage.selectionAnchor = storage.cursorPos
      storage.selectionActive = true
  else:
    storage.selectionActive = false
  storage.cursorPos = target
  if storage.selectionAnchor == storage.cursorPos:
    storage.selectionActive = false

proc measuredPrefixWidth(b: var UiBuilder, text: string, byteCount: int,
    textStyle: UiNodeText): float32 =
  if byteCount <= 0:
    return 0.0'f32
  var prefixStyle = textStyle
  # Borrowed view: no allocation for the slice; the arrangement cache copies
  # on insert only.
  prefixStyle.text = text.toOpenArray(0, byteCount - 1).uiString
  b.measuredTextSize(prefixStyle.addr).x

proc cursorPositionAtX(b: var UiBuilder, text: string, pointerX: float32,
    textStyle: UiNodeText): int =
  if pointerX <= 0.0'f32 or text.len == 0:
    return 0
  var previousPosition = 0
  var position = text.nextGraphemeBoundary(0)
  while position <= text.len:
    let previousX = b.measuredPrefixWidth(text, previousPosition, textStyle)
    let currentX = b.measuredPrefixWidth(text, position, textStyle)
    if pointerX < (previousX + currentX) * 0.5'f32:
      return previousPosition
    if position == text.len:
      return text.len
    previousPosition = position
    position = text.nextGraphemeBoundary(position)
  text.len

proc textFieldDeferred(b: var UiBuilder, nodeIdx: int, rawData: int) {.nimcall.} =
  if rawData == 0 or nodeIdx < 0 or nodeIdx >= b.frame.nodes.len:
    return
  let storage = cast[TextFieldStorage](rawData)
  let node = b.frame.nodes[nodeIdx].addr
  let style = b.nodeStyle(nodeIdx)
  let contentWidth = max(0.0'f32, node.size.x - style.paddingX * 2.0'f32)
  let cursorWidth = if b.backendType == UiBackendType.Terminal: 1.0'f32 else: 2.0'f32
  let cursorAllowance =
    if storage.textWidth > contentWidth: cursorWidth
    else: 0.0'f32

  if storage.cursorX < storage.scrollOffsetX:
    storage.scrollOffsetX = storage.cursorX
  elif storage.cursorX + cursorAllowance > storage.scrollOffsetX + contentWidth:
    storage.scrollOffsetX = storage.cursorX + cursorAllowance - contentWidth
  storage.scrollOffsetX = clamp(storage.scrollOffsetX,
    0.0'f32, max(0.0'f32, storage.textWidth + cursorAllowance - contentWidth))

  if storage.textNodeIndex >= 0:
    b.frame.nodes[storage.textNodeIndex].pos.x = -storage.scrollOffsetX
  if storage.selectionNodeIndex >= 0:
    b.frame.nodes[storage.selectionNodeIndex].pos.x =
      storage.selectionX - storage.scrollOffsetX
  if storage.cursorNodeIndex >= 0:
    b.frame.nodes[storage.cursorNodeIndex].pos.x =
      (storage.cursorX - storage.scrollOffsetX).round()

  if b.focusedNode == node.id:
    let absolutePos = b.absoluteNodePos(nodeIdx)
    b.textInputRequest = UiTextInputRequest(
      active: true,
      rectPos: absolutePos,
      rectSize: node.size,
      cursorOffset: style.paddingX + storage.cursorX - storage.scrollOffsetX)

proc textField*(b: var UiBuilder, text: var string, hint: string = "",
  state: TextFieldStorage = nil, maxWidth = 0.0'f32,
  minWidth = 0.0'f32, labelledBy = UiNodeId(0)): bool =
  ## `labelledBy` names the field after another node for accessibility; when
  ## absent, the hint is used as the accessible label.
  prof("textField")
  var submitted = false

  discard b.pushId(hint)
  b.node("textfield"):
    let nodeId = b.currentNode.id
    let nodePtr = b.currentNode
    let nodeIndex = b.currentNodeIndex
    discard b.focusable({FocusTabStop, FocusTextInput})
    discard b.semanticRole(SemanticTextInput)
    discard b.semanticActions({SemanticSetTextValue})
    if labelledBy != noneNodeId():
      discard b.semanticLabelledBy(labelledBy)
    elif hint.len > 0:
      discard b.semanticLabel(hint)
    let storage: TextFieldStorage = if state != nil:
      cast[TextFieldStorage](state)
    else:
      getOrCreateTextFieldStorage(b, nodePtr)
    storage.cursorPos = text.graphemeBoundaryAtOrBefore(storage.cursorPos)
    if storage.selectionActive:
      storage.selectionAnchor = text.graphemeBoundaryAtOrBefore(storage.selectionAnchor)

    let textStyle = b.themeTextStyle(UiStyleIndexTextFieldText)[]
    # Enter/Escape clear focus after the frame's events so later events of the same frame still apply.
    var blurRequested = false
    var ev = UiEvent()
    while b.pollEvent({ueMouseDown, ueMouseMove, ueMouseUp, ueKeyDown, ueKeyRepeat, ueText}, ev):
      case ev.kind
      of ueMouseDown:
        if ev.button == MouseLeft:
          b.requestFocus()
          let previousPos = b.absoluteNodePosPrev(nodeId, nodeIndex)
          let style = b.themeStyle(UiStyleIndexTextField)[]
          let pointerX = ev.mouse.x - previousPos.x - style.paddingX + storage.scrollOffsetX
          storage.cursorPos = b.cursorPositionAtX(text, pointerX, textStyle)
          case ev.clickCount
          of 2:
            text.selectWordAt(storage, storage.cursorPos)
            storage.draggingSelection = false
          of 3..uint8.high:
            storage.selectionAnchor = 0
            storage.cursorPos = text.len
            storage.selectionActive = text.len > 0
            storage.draggingSelection = false
          else:
            storage.selectionActive = false
            storage.dragAnchor = storage.cursorPos
            storage.draggingSelection = true
      of ueMouseMove:
        if ev.captured and b.isFocused() and storage.draggingSelection:
          let previousPos = b.absoluteNodePosPrev(nodeId, nodeIndex)
          let style = b.themeStyle(UiStyleIndexTextFieldFocused)[]
          let pointerX = ev.mouse.x - previousPos.x - style.paddingX + storage.scrollOffsetX
          storage.selectionAnchor = storage.dragAnchor
          storage.selectionActive = true
          storage.cursorPos = b.cursorPositionAtX(text, pointerX, textStyle)
          if storage.selectionAnchor == storage.cursorPos:
            storage.selectionActive = false
      of ueMouseUp:
        if ev.button == MouseLeft:
          storage.draggingSelection = false
      of ueText:
        if b.isFocused():
          text.insertText(storage, ev.text)
      of ueKeyDown, ueKeyRepeat:
        if b.isFocused():
          let pressed = ev.kind == ueKeyDown
          let primaryModifier = ModControl in ev.mods or ModSuper in ev.mods
          let selecting = ModShift in ev.mods
          case ev.key
          of KeyA:
            if primaryModifier and pressed:
              storage.selectionAnchor = 0
              storage.selectionActive = true
              storage.cursorPos = text.len
          of KeyC:
            if primaryModifier and pressed and storage.hasSelection and b.writeClipboardFn != nil:
              let selected = storage.selectionRange
              discard b.writeClipboardFn(text[selected.first ..< selected.last])
          of KeyX:
            if primaryModifier and pressed and storage.hasSelection and b.writeClipboardFn != nil:
              let selected = storage.selectionRange
              if b.writeClipboardFn(text[selected.first ..< selected.last]):
                discard text.deleteSelection(storage)
          of KeyV:
            if primaryModifier and pressed and b.readClipboardFn != nil:
              text.insertText(storage, b.readClipboardFn())
          of KeyLeft:
            if not selecting and storage.hasSelection:
              let selected = storage.selectionRange
              storage.moveCursor(selected.first, false)
            else:
              let target = if primaryModifier:
                text.previousWordBoundary(storage.cursorPos)
              else:
                text.previousGraphemeBoundary(storage.cursorPos)
              storage.moveCursor(target, selecting)
          of KeyRight:
            if not selecting and storage.hasSelection:
              let selected = storage.selectionRange
              storage.moveCursor(selected.last, false)
            else:
              let target = if primaryModifier:
                text.nextWordBoundary(storage.cursorPos)
              else:
                text.nextGraphemeBoundary(storage.cursorPos)
              storage.moveCursor(target, selecting)
          of KeyHome:
            storage.moveCursor(0, selecting)
          of KeyEnd:
            storage.moveCursor(text.len, selecting)
          of KeyBackspace:
            if not text.deleteSelection(storage) and storage.cursorPos > 0:
              let first = if primaryModifier:
                text.previousWordBoundary(storage.cursorPos)
              else:
                text.previousGraphemeBoundary(storage.cursorPos)
              text.replaceRange(first, storage.cursorPos, "")
              storage.cursorPos = first
          of KeyDelete:
            if not text.deleteSelection(storage) and storage.cursorPos < text.len:
              let last = if primaryModifier:
                text.nextWordBoundary(storage.cursorPos)
              else:
                text.nextGraphemeBoundary(storage.cursorPos)
              text.replaceRange(storage.cursorPos, last, "")
          of KeyEscape:
            if pressed:
              storage.selectionActive = false
              blurRequested = true
          of KeyEnter:
            if pressed:
              storage.selectionActive = false
              blurRequested = true
              submitted = true
          else:
            discard
      else:
        discard
    if blurRequested:
      b.clearFocus()

    let isFocused = b.isFocused()

    discard b.styleIndex(if isFocused: UiStyleIndexTextFieldFocused else: UiStyleIndexTextField)
    discard b.focusHighlight()
    discard b.fitX().fitY()
    discard b.fillBackground()

    var semanticRequest = default(UiSemanticRequest)
    while b.takeSemanticRequest(nodeId, {SemanticSetTextValue}, semanticRequest):
      let replacement = semanticRequest.textValue.sanitizedSingleLine
      text.replaceRange(0, text.len, replacement)
      storage.cursorPos = text.graphemeBoundaryAtOrBefore(text.len)
      storage.selectionAnchor = storage.cursorPos
      storage.selectionActive = false
      storage.draggingSelection = false
      storage.scrollOffsetX = 0.0'f32

    storage.textWidth = b.measuredPrefixWidth(text, text.len, textStyle)
    storage.cursorX = b.measuredPrefixWidth(text, storage.cursorPos, textStyle)
    storage.selectionNodeIndex = -1
    storage.cursorNodeIndex = -1

    let fieldStyle = b.nodeStyle(b.currentNode)
    let cursorWidth = if b.backendType == UiBackendType.Terminal: 1.0'f32 else: 2.0'f32
    b.node:
      b.debugName("textfield-text-container")
      discard b.maskChildren()
      discard b.fitX().fitY()
      if minWidth > 0.0'f32:
        discard b.minWidth(minWidth)
      if maxWidth > 0.0'f32:
        discard b.maxWidth(maxWidth)

      if isFocused and storage.hasSelection:
        let selected = storage.selectionRange
        storage.selectionX = b.measuredPrefixWidth(text, selected.first, textStyle)
        let selectionEndX = b.measuredPrefixWidth(text, selected.last, textStyle)
        storage.selectionWidth = selectionEndX - storage.selectionX
        b.node("textfield-selection"):
          storage.selectionNodeIndex = b.currentNodeIndex
          discard b.styleIndex(UiStyleIndexAccent)
          discard b.position(storage.selectionX, 0.0'f32)
          discard b.width(storage.selectionWidth).fillY()
          discard b.fillBackground().ignoreInContentExtent().noHover()

      b.node:
        b.debugName("textfield-text")
        storage.textNodeIndex = b.currentNodeIndex
        # Display only; the content is reported as the field's value.
        discard b.semanticHidden()
        discard b.styleIndex(if text.len > 0: UiStyleIndexDefault else: UiStyleIndexTextFieldHint)
        discard b.copyTextStyleIndex(if text.len > 0: UiStyleIndexTextFieldText else: UiStyleIndexTextFieldHintText)
        discard b.position(0, 0).fitX().fitY().anchorsY(0.5, 0.5).pivotY(0.5).finishAnchors().noHover()
        discard b.text(if text.len > 0: text else: hint)

      if maxWidth <= 0.0'f32:
        let naturalWidth = b.currentNode.contentExtent.x +
          fieldStyle.paddingX * 2.0'f32 + cursorWidth
        discard b.minWidth(max(minWidth,
          ceil(naturalWidth) - fieldStyle.paddingX * 2.0'f32))

    if isFocused and not storage.hasSelection:
      b.node("textfield-cursor"):
        storage.cursorNodeIndex = b.currentNodeIndex
        discard b.styleIndex(UiStyleIndexTextCursor)
        discard b.position(storage.cursorX, 0.0'f32)
        discard b.width(if b.backendType == UiBackendType.Terminal: 1.0'f32 else: 2.0'f32).fillY()
        discard b.fillBackground().ignoreInContentExtent().noHover()

    discard b.deferBuild(textFieldDeferred, cast[int](storage))
    # Report the (possibly just edited) content as the accessible value. The
    # inner display node is part of the control, not a separate label.
    discard b.semanticValueText(text)
  discard b.popId()

  submitted

type TextBoxLine = object
  first, last: int
  softBreak: bool

proc textBoxLines(text: string): seq[TextBoxLine] =
  result = @[]
  var first = 0
  for i in 0 ..< text.len:
    if text[i] == '\n':
      let last = if i > first and text[i - 1] == '\r': i - 1 else: i
      result.add(TextBoxLine(first: first, last: last))
      first = i + 1
  result.add(TextBoxLine(first: first, last: text.len))

proc textBoxLineAt(lines: seq[TextBoxLine], position: int, atLineEnd = false): int =
  for i in 1 ..< lines.len:
    if atLineEnd and position == lines[i].first and lines[i - 1].softBreak:
      return i - 1
    if position < lines[i].first:
      return i - 1
  lines.high

proc textBoxLineText(text: string, line: TextBoxLine): string =
  if line.last > line.first: text[line.first ..< line.last] else: ""

proc textBoxVisualLines(b: var UiBuilder, text: string, wrap: bool,
    width: float32, textStyle: UiNodeText): seq[TextBoxLine] =
  let paragraphs = text.textBoxLines
  if not wrap:
    return paragraphs
  result = @[]
  let boundaries = text.graphemeBoundaries
  var boundaryIndex = 0
  for paragraph in paragraphs:
    while boundaryIndex < boundaries.high and boundaries[boundaryIndex] < paragraph.first:
      inc boundaryIndex
    if paragraph.first == paragraph.last:
      result.add(paragraph)
      continue
    while boundaries[boundaryIndex] < paragraph.last:
      let first = boundaries[boundaryIndex]
      var endIndex = boundaryIndex
      var breakIndex = boundaryIndex
      while boundaries[endIndex] < paragraph.last:
        let next = min(paragraph.last, boundaries[endIndex + 1])
        var segmentStyle = textStyle
        segmentStyle.text = text.toOpenArray(first, next - 1).uiString
        if endIndex > boundaryIndex and b.measuredTextSize(segmentStyle.addr).x > width:
          break
        if text.isWhitespaceAt(boundaries[endIndex]):
          breakIndex = endIndex + 1
        inc endIndex
      if boundaries[endIndex] < paragraph.last and breakIndex > boundaryIndex:
        endIndex = breakIndex
      let position = boundaries[endIndex]
      result.add(TextBoxLine(first: first, last: position,
        softBreak: position < paragraph.last))
      boundaryIndex = endIndex

proc textBoxAtSoftLineEnd(lines: seq[TextBoxLine], position: int): bool =
  let line = lines[lines.textBoxLineAt(position, true)]
  line.softBreak and line.last == position

proc textBoxBoundary(text: string, position: int): int =
  result = text.graphemeBoundaryAtOrBefore(position)
  if result > 0 and result < text.len and text[result - 1] == '\r' and text[result] == '\n':
    dec result

proc previousTextBoxBoundary(text: string, position: int): int =
  result = text.previousGraphemeBoundary(position)
  if result > 0 and result < text.len and text[result - 1] == '\r' and text[result] == '\n':
    dec result

proc nextTextBoxBoundary(text: string, position: int): int =
  result = text.nextGraphemeBoundary(position)
  if result > 0 and result < text.len and text[result - 1] == '\r' and text[result] == '\n':
    inc result

proc normalizedTextBoxInput(text: string): string =
  result = newStringOfCap(text.len)
  var i = 0
  while i < text.len:
    if text[i] == '\r':
      result.add('\n')
      if i + 1 < text.len and text[i + 1] == '\n':
        inc i
    else:
      result.add(text[i])
    inc i

proc insertTextBoxText(text: var string, storage: TextBoxStorage, insertedText: string) =
  let inserted = insertedText.normalizedTextBoxInput
  discard text.deleteSelection(storage)
  if inserted.len > 0:
    text.replaceRange(storage.cursorPos, storage.cursorPos, inserted)
    storage.cursorPos += inserted.len
  storage.selectionActive = false

proc textBoxPositionAt(b: var UiBuilder, text: string, lines: seq[TextBoxLine],
    x, y, lineHeight: float32, textStyle: UiNodeText): tuple[position: int, atLineEnd: bool] =
  let lineIndex = clamp(int(floor(y / lineHeight)), 0, lines.high)
  let line = lines[lineIndex]
  let position = line.first + b.cursorPositionAtX(text.textBoxLineText(line), x, textStyle)
  (position, line.softBreak and position == line.last)

proc textBoxReflowAncestors(b: var UiBuilder, nodeIdx: int) =
  var parent = int(b.frame.nodes[nodeIdx].parent)
  while parent >= 0:
    discard b.postProcessChildren(parent)
    parent = int(b.frame.nodes[parent].parent)

proc textBoxVisualDeferred(b: var UiBuilder, nodeIdx: int, rawData: int) {.nimcall.} =
  if rawData == 0 or nodeIdx < 0 or nodeIdx >= b.frame.nodes.len:
    return
  let storage = cast[TextBoxStorage](rawData)
  let text = storage.boxText
  let textStyle = b.themeTextStyle(UiStyleIndexTextFieldText)[]
  # Fill widths can remain unresolved until a fit-height ancestor is reprocessed.
  if storage.boxFillX:
    b.textBoxReflowAncestors(nodeIdx)
  var width = max(0.0'f32, b.frame.nodes[nodeIdx].size.x)
  let wrappedHint = text.len == 0 and storage.boxWrap and storage.boxHint.len > 0
  let displayText = if wrappedHint: storage.boxHint else: text
  let displayStyle = if wrappedHint: b.themeTextStyle(UiStyleIndexTextFieldHintText)[] else: textStyle
  var lines = b.textBoxVisualLines(displayText, storage.boxWrap, width, displayStyle)
  let lineHeight = storage.boxLineHeight
  if storage.boxFitY:
    var stable = false
    for attempt in 0 .. 3:
      b.frame.nodes[nodeIdx].size.y = lines.len.float32 * lineHeight
      b.textBoxReflowAncestors(nodeIdx)
      let resolvedWidth = max(0.0'f32, b.frame.nodes[nodeIdx].size.x)
      if resolvedWidth == width:
        stable = true
        break
      width = resolvedWidth
      lines = b.textBoxVisualLines(displayText, storage.boxWrap, width, displayStyle)
    assert stable, "textBox fill-width/fit-height layout did not converge"
  storage.boxViewportWidth = width
  storage.boxContentHeight = lines.len.float32 * lineHeight
  if storage.boxAtLineEnd and not lines.textBoxAtSoftLineEnd(storage.cursorPos):
    storage.boxAtLineEnd = false

  let cursorLine = lines.textBoxLineAt(storage.cursorPos, storage.boxAtLineEnd)
  let cursorLineText = displayText.textBoxLineText(lines[cursorLine])
  storage.cursorX = b.measuredPrefixWidth(cursorLineText,
    min(storage.cursorPos, lines[cursorLine].last) - lines[cursorLine].first, textStyle)
  storage.boxCursorY = cursorLine.float32 * lineHeight
  storage.textWidth = 0.0'f32
  for line in lines:
    let lineText = displayText.textBoxLineText(line)
    storage.textWidth = max(storage.textWidth, b.measuredPrefixWidth(lineText, lineText.len, displayStyle))

  storage.cursorNodeIndex = -1
  b.node:
    b.debugName("textbox-content")
    storage.boxContentIndex = b.currentNodeIndex
    discard b.size(max(width, storage.textWidth), storage.boxContentHeight)
      .ignoreInContentExtent().noHover()
    for i, line in lines:
      let lineText = displayText.textBoxLineText(line)
      let y = i.float32 * lineHeight
      if storage.boxFocused and storage.hasSelection:
        let selected = storage.selectionRange
        if selected.first < (if i < lines.high: lines[i + 1].first else: line.last) and
            selected.last > line.first:
          let first = clamp(selected.first, line.first, line.last) - line.first
          let last = clamp(selected.last, line.first, line.last) - line.first
          let x = b.measuredPrefixWidth(lineText, first, textStyle)
          var endX = b.measuredPrefixWidth(lineText, last, textStyle)
          if selected.last > line.last and i < lines.high and not line.softBreak:
            endX += (if b.backendType == UiBackendType.Terminal: 1.0'f32 else: 2.0'f32)
          b.node:
            b.debugName("textbox-selection")
            discard b.styleIndex(UiStyleIndexAccent).position(x, y)
              .size(max(0.0'f32, endX - x), lineHeight)
              .fillBackground().ignoreInContentExtent().noHover()
      b.node:
        b.debugName("textbox-line")
        discard b.semanticHidden()
        let showHint = text.len == 0
        discard b.styleIndex(if showHint: UiStyleIndexTextFieldHint else: UiStyleIndexDefault)
        discard b.textStyleIndex(int(if showHint: UiStyleIndexTextFieldHintText else: UiStyleIndexTextFieldText))
        discard b.position(0.0'f32, y).fit().noHover()
        discard b.text(if showHint and not wrappedHint: storage.boxHint else: lineText)
    if storage.boxFocused and not storage.hasSelection:
      b.node:
        b.debugName("textbox-cursor")
        storage.cursorNodeIndex = b.currentNodeIndex
        discard b.styleIndex(UiStyleIndexTextCursor)
          .position(storage.cursorX.round(), storage.boxCursorY)
          .size(if b.backendType == UiBackendType.Terminal: 1.0'f32 else: 2.0'f32, lineHeight)
          .fillBackground().ignoreInContentExtent().noHover()

proc textBoxDeferred(b: var UiBuilder, nodeIdx: int, rawData: int) {.nimcall.} =
  if rawData == 0 or nodeIdx < 0 or nodeIdx >= b.frame.nodes.len:
    return
  let storage = cast[TextBoxStorage](rawData)
  let node = b.frame.nodes[nodeIdx].addr
  let style = b.nodeStyle(nodeIdx)
  let width = max(0.0'f32, node.size.x - style.paddingX * 2.0'f32)
  let height = max(0.0'f32, node.size.y - style.paddingY * 2.0'f32)
  let cursorWidth = if b.backendType == UiBackendType.Terminal: 1.0'f32 else: 2.0'f32
  let wrapFits = storage.boxWrap and storage.textWidth <= width

  if not storage.boxManualScroll:
    if wrapFits:
      storage.scrollOffsetX = 0.0'f32
    elif storage.cursorX < storage.scrollOffsetX:
      storage.scrollOffsetX = storage.cursorX
    elif storage.cursorX + cursorWidth > storage.scrollOffsetX + width:
      storage.scrollOffsetX = storage.cursorX + cursorWidth - width
    if storage.boxCursorY < storage.scrollOffsetY:
      storage.scrollOffsetY = storage.boxCursorY
    elif storage.boxCursorY + storage.boxLineHeight > storage.scrollOffsetY + height:
      storage.scrollOffsetY = storage.boxCursorY + storage.boxLineHeight - height
  storage.scrollOffsetX = clamp(storage.scrollOffsetX, 0.0'f32,
    if wrapFits: 0.0'f32 else: max(0.0'f32, storage.textWidth + cursorWidth - width))
  storage.scrollOffsetY = clamp(storage.scrollOffsetY, 0.0'f32,
    max(0.0'f32, storage.boxContentHeight - height))

  if storage.boxContentIndex >= 0:
    b.frame.nodes[storage.boxContentIndex].pos.x = -storage.scrollOffsetX
    b.frame.nodes[storage.boxContentIndex].pos.y = -storage.scrollOffsetY
  if wrapFits and storage.cursorNodeIndex >= 0:
    b.frame.nodes[storage.cursorNodeIndex].pos.x =
      min(storage.cursorX.round(), max(0.0'f32, width - cursorWidth))
  if b.focusedNode == node.id:
    let absolutePos = b.absoluteNodePos(nodeIdx)
    b.textInputRequest = UiTextInputRequest(
      active: true,
      rectPos: absolutePos + vec2(style.paddingX,
        style.paddingY + clamp(storage.boxCursorY - storage.scrollOffsetY,
          0.0'f32, max(0.0'f32, height - storage.boxLineHeight))),
      rectSize: vec2(width, min(height, storage.boxLineHeight)),
      cursorOffset: clamp(storage.cursorX - storage.scrollOffsetX, 0.0'f32, width))

proc textBox*(b: var UiBuilder, text: var string, hint: string = "",
    state: TextBoxStorage = nil, width = 0.0'f32, height = 0.0'f32,
    labelledBy = UiNodeId(0), flags: set[TextBoxFlag] = {},
    enterBehavior = TextBoxEnterBehavior.InsertNewline,
    ctrlEnterBehavior = TextBoxEnterBehavior.InsertNewline,
    shiftEnterBehavior = TextBoxEnterBehavior.InsertNewline): TextBoxResult =
  ## Multiline plain-text editor. Submit/cancel take precedence over text changes.
  ## Submission and cancellation clear focus but do not revert text.
  ## Control/Super takes precedence over Shift when both modifiers are held.
  ## Width and height specify the content viewport; zero uses font-relative defaults.
  ## TextBoxWrap wraps visual lines, TextBoxFillX fills the parent width, and
  ## TextBoxFitY fits the viewport height to its visual lines.
  var changed = false
  var outcome = TextBoxResult.NoChange
  discard b.pushId(hint)
  b.node("textbox"):
    let nodeId = b.currentNode.id
    let nodeIndex = b.currentNodeIndex
    let storage: TextBoxStorage = if state != nil: state
      else: getOrCreateTextBoxStorage(b, b.currentNode)
    let oldCursor = storage.cursorPos
    storage.cursorPos = text.textBoxBoundary(storage.cursorPos)
    if storage.selectionActive:
      storage.selectionAnchor = text.textBoxBoundary(storage.selectionAnchor)
    let textStyle = b.themeTextStyle(UiStyleIndexTextFieldText)[]
    let wrap = TextBoxWrap in flags
    var lineStyle = if wrap and text.len == 0 and hint.len > 0:
      b.themeTextStyle(UiStyleIndexTextFieldHintText)[] else: textStyle
    lineStyle.text = "M".uiString
    let lineHeight = max(1.0'f32, b.measuredTextSize(lineStyle.addr).y)
    let viewportWidth = if width > 0.0'f32: width else: max(1.0'f32, textStyle.fontSize * 20.0'f32)
    let viewportHeight = if height > 0.0'f32: height else: lineHeight * 5.0'f32
    let inputWidth = if TextBoxFillX in flags and storage.boxViewportWidth > 0.0'f32:
      storage.boxViewportWidth else: viewportWidth
    var lines = b.textBoxVisualLines(text, wrap, inputWidth, textStyle)
    if storage.boxAtLineEnd and not lines.textBoxAtSoftLineEnd(storage.cursorPos):
      storage.boxAtLineEnd = false

    discard b.focusable({FocusTabStop, FocusTextInput})
    discard b.semanticRole(SemanticMultilineTextInput)
    discard b.semanticActions({SemanticSetTextValue})
    if labelledBy != noneNodeId():
      discard b.semanticLabelledBy(labelledBy)
    elif hint.len > 0:
      discard b.semanticLabel(hint)

    # Enter/Escape clear focus after the frame's events so later events of the same frame still apply.
    var blurRequested = false
    let oldText = text
    var linesText = text
    var enterActive = false
    var enterMods: UiModifiers = {}
    var newlineText = false
    for pending in b.frameEvents():
      if pending.handled or nodeId notin pending.path:
        continue
      if pending.kind in {ueKeyDown, ueKeyRepeat} and pending.key == KeyEnter:
        enterActive = true
        enterMods = pending.mods
      elif pending.kind == ueText and ('\n' in pending.text or '\r' in pending.text):
        newlineText = true
    let enterAction = if ModControl in enterMods or ModSuper in enterMods: ctrlEnterBehavior
      elif ModShift in enterMods: shiftEnterBehavior else: enterBehavior

    var ev = UiEvent()
    while b.pollEvent({ueMouseDown, ueMouseMove, ueMouseUp, ueKeyDown, ueKeyRepeat, ueText}, ev):
      case ev.kind
      of ueMouseDown:
        if ev.button == MouseLeft:
          let wasFocused = b.isFocused()
          b.requestFocus()
          storage.boxManualScroll = false
          let pos = b.absoluteNodePosPrev(nodeId, nodeIndex)
          let style = b.themeStyle(if wasFocused: UiStyleIndexTextFieldFocused else: UiStyleIndexTextField)[]
          let hit = b.textBoxPositionAt(text, lines,
            ev.mouse.x - pos.x - style.paddingX + storage.scrollOffsetX,
            ev.mouse.y - pos.y - style.paddingY + storage.scrollOffsetY,
            lineHeight, textStyle)
          storage.cursorPos = hit.position
          storage.boxAtLineEnd = hit.atLineEnd
          storage.boxHasPreferredX = false
          case ev.clickCount
          of 2:
            text.selectWordAt(storage, storage.cursorPos)
            storage.boxAtLineEnd = false
            storage.draggingSelection = false
          of 3..uint8.high:
            storage.selectionAnchor = 0
            storage.cursorPos = text.len
            storage.selectionActive = text.len > 0
            storage.boxAtLineEnd = false
            storage.draggingSelection = false
          else:
            storage.selectionActive = false
            storage.dragAnchor = storage.cursorPos
            storage.draggingSelection = true
      of ueMouseMove:
        if ev.captured and b.isFocused() and storage.draggingSelection:
          let pos = b.absoluteNodePosPrev(nodeId, nodeIndex)
          let style = b.themeStyle(UiStyleIndexTextFieldFocused)[]
          let hit = b.textBoxPositionAt(text, lines,
            ev.mouse.x - pos.x - style.paddingX + storage.scrollOffsetX,
            ev.mouse.y - pos.y - style.paddingY + storage.scrollOffsetY,
            lineHeight, textStyle)
          storage.cursorPos = hit.position
          storage.boxAtLineEnd = hit.atLineEnd
          storage.selectionAnchor = storage.dragAnchor
          storage.selectionActive = storage.selectionAnchor != storage.cursorPos
          storage.boxHasPreferredX = false
      of ueMouseUp:
        if ev.button == MouseLeft:
          storage.draggingSelection = false
      of ueText:
        if b.isFocused():
          let inserted = if enterActive and enterAction == TextBoxEnterBehavior.Submit:
            ev.text.sanitizedSingleLine else: ev.text
          if inserted.len > 0:
            text.insertTextBoxText(storage, inserted)
      of ueKeyDown, ueKeyRepeat:
        if b.isFocused():
          let pressed = ev.kind == ueKeyDown
          let primary = ModControl in ev.mods or ModSuper in ev.mods
          let selecting = ModShift in ev.mods
          case ev.key
          of KeyA:
            if primary and pressed:
              storage.selectionAnchor = 0
              storage.cursorPos = text.len
              storage.selectionActive = text.len > 0
              storage.boxHasPreferredX = false
              storage.boxAtLineEnd = false
          of KeyC:
            if primary and pressed and storage.hasSelection and b.writeClipboardFn != nil:
              let selected = storage.selectionRange
              discard b.writeClipboardFn(text[selected.first ..< selected.last])
          of KeyX:
            if primary and pressed and storage.hasSelection and b.writeClipboardFn != nil:
              let selected = storage.selectionRange
              if b.writeClipboardFn(text[selected.first ..< selected.last]):
                discard text.deleteSelection(storage)
          of KeyV:
            if primary and pressed and b.readClipboardFn != nil:
              text.insertTextBoxText(storage, b.readClipboardFn())
          of KeyLeft:
            let currentLine = lines.textBoxLineAt(storage.cursorPos, storage.boxAtLineEnd)
            let crossWrap = not primary and not storage.boxAtLineEnd and currentLine > 0 and
              lines[currentLine - 1].softBreak and storage.cursorPos == lines[currentLine].first and
              (selecting or not storage.hasSelection)
            let target = if crossWrap: storage.cursorPos
              elif not selecting and storage.hasSelection: storage.selectionRange.first
              elif primary: text.previousWordBoundary(storage.cursorPos)
              else: text.previousTextBoxBoundary(storage.cursorPos)
            storage.moveCursor(target, selecting)
            storage.boxAtLineEnd = crossWrap
            storage.boxHasPreferredX = false
            storage.boxManualScroll = false
          of KeyRight:
            let crossWrap = not primary and storage.boxAtLineEnd and
              (selecting or not storage.hasSelection)
            let target = if crossWrap: storage.cursorPos
              elif not selecting and storage.hasSelection: storage.selectionRange.last
              elif primary: text.nextWordBoundary(storage.cursorPos)
              else: text.nextTextBoxBoundary(storage.cursorPos)
            storage.moveCursor(target, selecting)
            storage.boxAtLineEnd = false
            storage.boxHasPreferredX = false
            storage.boxManualScroll = false
          of KeyHome:
            let lineIndex = lines.textBoxLineAt(storage.cursorPos, storage.boxAtLineEnd)
            storage.moveCursor(if primary: 0 else: lines[lineIndex].first, selecting)
            storage.boxAtLineEnd = false
            storage.boxHasPreferredX = false
            storage.boxManualScroll = false
          of KeyEnd:
            let lineIndex = lines.textBoxLineAt(storage.cursorPos, storage.boxAtLineEnd)
            storage.moveCursor(if primary: text.len else: lines[lineIndex].last, selecting)
            storage.boxAtLineEnd = not primary and lines[lineIndex].softBreak
            storage.boxHasPreferredX = false
            storage.boxManualScroll = false
          of KeyUp, KeyDown:
            let up = ev.key == KeyUp
            storage.boxManualScroll = false
            let current = lines.textBoxLineAt(storage.cursorPos, storage.boxAtLineEnd)
            let currentLine = lines[current]
            if not storage.boxHasPreferredX:
              storage.boxPreferredX = b.measuredPrefixWidth(text.textBoxLineText(currentLine),
                min(storage.cursorPos, currentLine.last) - currentLine.first, textStyle)
              storage.boxHasPreferredX = true
            let targetLine = clamp(current + (if up: -1 else: 1), 0, lines.high)
            let line = lines[targetLine]
            let target = line.first + b.cursorPositionAtX(text.textBoxLineText(line),
              storage.boxPreferredX, textStyle)
            storage.moveCursor(target, selecting)
            storage.boxAtLineEnd = line.softBreak and target == line.last
          of KeyBackspace:
            if not text.deleteSelection(storage) and storage.cursorPos > 0:
              let first = if primary: text.previousWordBoundary(storage.cursorPos)
                else: text.previousTextBoxBoundary(storage.cursorPos)
              text.replaceRange(first, storage.cursorPos, "")
              storage.cursorPos = first
          of KeyDelete:
            if not text.deleteSelection(storage) and storage.cursorPos < text.len:
              let last = if primary: text.nextWordBoundary(storage.cursorPos)
                else: text.nextTextBoxBoundary(storage.cursorPos)
              text.replaceRange(storage.cursorPos, last, "")
          of KeyEnter:
            let action = if primary: ctrlEnterBehavior
              elif selecting: shiftEnterBehavior else: enterBehavior
            case action
            of TextBoxEnterBehavior.InsertNewline:
              if not newlineText:
                text.insertTextBoxText(storage, "\n")
            of TextBoxEnterBehavior.Submit:
              if pressed:
                storage.selectionActive = false
                storage.draggingSelection = false
                blurRequested = true
                if outcome != TextBoxResult.Cancelled:
                  outcome = TextBoxResult.Submitted
          of KeyEscape:
            if pressed:
              storage.selectionActive = false
              storage.draggingSelection = false
              blurRequested = true
              outcome = TextBoxResult.Cancelled
          else:
            discard
      else:
        discard
      if text != linesText:
        linesText = text
        storage.boxHasPreferredX = false
        storage.boxAtLineEnd = false
        lines = b.textBoxVisualLines(text, wrap, inputWidth, textStyle)
    if blurRequested:
      b.clearFocus()
    if text != oldText:
      changed = true

    let focused = b.isFocused()
    discard b.styleIndex(if focused: UiStyleIndexTextFieldFocused else: UiStyleIndexTextField)
    discard b.focusHighlight().fitY().fillBackground().scrollable()
    if TextBoxFillX in flags:
      discard b.fillX()
    else:
      discard b.fitX()
    let input = b.frameCtx.input

    var semanticRequest = default(UiSemanticRequest)
    while b.takeSemanticRequest(nodeId, {SemanticSetTextValue}, semanticRequest):
      let replacement = semanticRequest.textValue.normalizedTextBoxInput
      if text != replacement:
        text = replacement
        changed = true
      storage.cursorPos = text.len
      storage.selectionAnchor = storage.cursorPos
      storage.selectionActive = false
      storage.draggingSelection = false
      storage.boxHasPreferredX = false
      storage.boxAtLineEnd = false

    if storage.cursorPos != oldCursor or changed:
      storage.boxManualScroll = false
    if b.previousOutput.scrolledId == nodeId and input.wheel.y != 0.0'f32:
      let speed = if b.backendType == UiBackendType.Terminal: lineHeight else: lineHeight * 3.0'f32
      if ModShift in input.modsDown:
        storage.scrollOffsetX -= input.wheel.y * speed
      else:
        storage.scrollOffsetY -= input.wheel.y * speed
      storage.boxManualScroll = true

    storage.boxText = text
    storage.boxHint = hint
    storage.boxWrap = wrap
    storage.boxFitY = TextBoxFitY in flags
    storage.boxFillX = TextBoxFillX in flags
    storage.boxFocused = b.isFocused()
    storage.boxLineHeight = lineHeight

    # Fit-height boxes need their line count before deferred layout so enclosing virtual lists measure the right height.
    var fitHeight = lineHeight
    if storage.boxFitY:
      let fitStyle = if text.len == 0 and wrap and hint.len > 0:
        b.themeTextStyle(UiStyleIndexTextFieldHintText)[] else: textStyle
      let fitText = if text.len == 0 and wrap and hint.len > 0: hint else: text
      let fitWidth = if TextBoxFillX in flags and storage.boxViewportWidth > 0.0'f32:
        storage.boxViewportWidth else: viewportWidth
      fitHeight = max(1, b.textBoxVisualLines(fitText, wrap, fitWidth, fitStyle).len).float32 * lineHeight

    b.node:
      b.debugName("textbox-viewport")
      discard b.height(if storage.boxFitY: fitHeight else: viewportHeight).maskChildren()
      if TextBoxFillX in flags:
        discard b.fillX()
      else:
        discard b.width(viewportWidth)
      discard b.deferBuild(textBoxVisualDeferred, cast[int](storage))
    discard b.deferBuild(textBoxDeferred, cast[int](storage))
    discard b.semanticValueText(text)
  discard b.popId()
  if outcome != TextBoxResult.NoChange: outcome
  elif changed: TextBoxResult.TextChanged
  else: TextBoxResult.NoChange