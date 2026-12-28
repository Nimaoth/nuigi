import std/math
import nuigi, nuigi/core/vecmath
import nuigi/widgets/textfield
import nuigi/widgets

include nuigi/util/compat2

when defined(nimony):
  import std/assertions

proc require(cond: bool, msg: string) =
  when defined(nimony):
    assert cond, msg
  else:
    doAssert(cond, msg)

proc fixedMeasureText(text: openArray[char], fontId: int16, fontSize: float32,
    maxWidth: float32, textFlags: UiTextFlags): UiTextArrangement {.gcsafe, raises: [].} =
  let _ = fontId
  let _ = maxWidth
  result = UiTextArrangement()
  result.fontSize = fontSize
  result.size = vec2(text.len.float32 * 10.0'f32, 20.0'f32)

proc fractionalMeasureText(text: openArray[char], fontId: int16, fontSize: float32,
    maxWidth: float32, textFlags: UiTextFlags): UiTextArrangement {.gcsafe, raises: [].} =
  result = fixedMeasureText(text, fontId, fontSize, maxWidth, textFlags)
  if text.len > 0:
    result.size.x += 0.17'f32

proc fixedTerminalMeasureText(text: openArray[char], fontId: int16,
    fontSize: float32, maxWidth: float32, textFlags: UiTextFlags): UiTextArrangement {.gcsafe, raises: [].} =
  let _ = fontId
  let naturalWidth = text.len.float32
  let lineCount =
    if maxWidth > 0.0'f32 and naturalWidth > maxWidth:
      int((naturalWidth + maxWidth - 1.0'f32) / maxWidth)
    else:
      1
  result = UiTextArrangement()
  result.fontSize = fontSize
  result.size = vec2(
    if maxWidth >= 0.0'f32: min(naturalWidth, maxWidth) else: naturalWidth,
    lineCount.float32)

proc hasAccentFocusHighlight(b: UiBuilder): bool =
  let accent = b.themeStyle(UiStyleIndexAccent)[].borderColor
  for index in 0 ..< b.frame.nodes.len:
    let style = b.nodeStyle(index)
    if style.borderWidth >= 2.0'f32 and style.borderColor == accent:
      return true
  false

proc hasTextCursor(b: UiBuilder): bool =
  for index in 0 ..< b.frame.nodes.len:
    if b.frame.nodes[index].styleIndex == UiStyleIndexTextCursor.uint16:
      return true
  false

proc textCursorIndex(b: UiBuilder): int =
  for index in 0 ..< b.frame.nodes.len:
    if b.frame.nodes[index].styleIndex == UiStyleIndexTextCursor.uint16:
      return index
  -1

proc textContainerIndex(b: UiBuilder): int =
  for index in 0 ..< b.frame.nodes.len:
    if MaskChildren in b.frame.nodes[index].flags:
      return index
  -1

proc textFieldIndex(b: UiBuilder): int =
  let containerIndex = b.textContainerIndex()
  if containerIndex >= 0:
    return b.frame.nodes[containerIndex].parent.int
  return -1

var testClipboard = ""

proc readTestClipboard(): string {.nimcall, gcsafe, raises: [].} =
  gcsafeb:
    assumeSyncBlock:
      result = testClipboard

proc writeTestClipboard(text: string): bool {.nimcall, gcsafe, raises: [].} =
  gcsafeb:
    assumeSyncBlock:
      testClipboard = text
      result = true

proc resetTestClipboard() =
  assumeSyncBlock:
    testClipboard = ""

proc testClipboardContents(): string =
  assumeSyncBlock:
    result = testClipboard

proc testTerminalTextFieldIsOneRowHigh() =
  var b = newBuilder(fixedTerminalMeasureText, backendType = UiBackendType.Terminal)
  for styleIndex in low(UiStyleIndex) .. high(UiStyleIndex):
    b.themeStyle(styleIndex).paddingY = 0.0'f32
  for styleIndex in low(UiTextStyleIndex) .. high(UiTextStyleIndex):
    b.themeTextStyle(styleIndex).fontSize = 1.0'f32
  discard b.beginUiFrame(200.0'f32, 120.0'f32)
  b.defaultText.fontSize = 1.0'f32

  var text = ""
  let nodeIndex = b.nodes.len
  discard b.textField(text, "Text")
  discard b.postProcessChildren(0)

  require(b.nodes[nodeIndex].size.y == 1.0'f32,
    "terminal text field should be exactly one row high")

proc testTextFieldKeyboardFocus() =
  var b = newBuilder(fixedMeasureText)
  var text = ""

  discard b.beginUiFrame(200.0, 120.0)
  discard b.textField(text, "Name")
  b.endUiFrame(buildRenderCommands = false)

  discard b.beginUiFrame(200.0, 120.0,
    input = UiInputSnapshot(keysPressed: {KeyTab}, textInput: "x"))
  discard b.textField(text, "Name")
  require(text == "x", "Tab-focused text fields should receive same-frame text input")

proc testTextFieldShowsFocus() =
  var b = newBuilder(fixedMeasureText)
  var text = ""

  discard b.beginUiFrame(200.0, 120.0)
  discard b.textField(text, "Name")
  b.endUiFrame(buildRenderCommands = false)

  discard b.beginUiFrame(200.0, 120.0,
    input = UiInputSnapshot(keysPressed: {KeyTab}))
  discard b.textField(text, "Name")
  require(b.hasAccentFocusHighlight(),
    "focused text fields should show an accent border")

proc testUnicodeSelectionAndReplacement() =
  var b = newBuilder(fixedMeasureText)
  var text = "a👩‍💻"
  let state = TextFieldStorage(cursorPos: text.len)

  discard b.beginUiFrame(200.0, 120.0)
  discard b.textField(text, "Name", state)
  b.endUiFrame(buildRenderCommands = false)

  discard b.beginUiFrame(200.0, 120.0,
    input = UiInputSnapshot(keysPressed: {KeyTab}))
  discard b.textField(text, "Name", state)
  b.endUiFrame(buildRenderCommands = false)

  discard b.beginUiFrame(200.0, 120.0,
    input = UiInputSnapshot(keysPressed: {KeyLeft}, modsDown: {ModShift}))
  discard b.textField(text, "Name", state)
  require(state.selectionActive, "Shift+Left should create a selection")
  require(state.selectionAnchor == text.len and state.cursorPos == 1,
    "cursor movement should select the complete joined emoji grapheme")
  require(not b.hasTextCursor(),
    "text cursor should be hidden while the selection is non-empty")
  b.endUiFrame(buildRenderCommands = false)

  discard b.beginUiFrame(200.0, 120.0,
    input = UiInputSnapshot(textInput: "é"))
  discard b.textField(text, "Name", state)
  require(text == "aé", "text input should replace the selected Unicode text")
  require(state.cursorPos == text.len and not state.selectionActive,
    "replacement should place the cursor after the inserted UTF-8 text")
  require(b.hasTextCursor(),
    "text cursor should return after the selection is cleared")
  b.endUiFrame(buildRenderCommands = false)

  discard b.beginUiFrame(200.0, 120.0,
    input = UiInputSnapshot(keysPressed: {KeyBackspace}))
  discard b.textField(text, "Name", state)
  require(text == "a", "Backspace should remove one complete multibyte rune")

proc testClipboardShortcuts() =
  var b = newBuilder(fixedMeasureText)
  b.readClipboardFn = readTestClipboard
  b.writeClipboardFn = writeTestClipboard
  var text = "copy me"
  let state = TextFieldStorage(cursorPos: text.len)
  resetTestClipboard()

  discard b.beginUiFrame(200.0, 120.0)
  discard b.textField(text, "Name", state)
  b.endUiFrame(buildRenderCommands = false)

  discard b.beginUiFrame(200.0, 120.0,
    input = UiInputSnapshot(keysPressed: {KeyTab}))
  discard b.textField(text, "Name", state)
  b.endUiFrame(buildRenderCommands = false)

  discard b.beginUiFrame(200.0, 120.0,
    input = UiInputSnapshot(keysPressed: {KeyA, KeyC}, modsDown: {ModControl}))
  discard b.textField(text, "Name", state)
  require(testClipboardContents() == "copy me", "Ctrl+A then Ctrl+C should copy all text")
  b.endUiFrame(buildRenderCommands = false)

  discard b.beginUiFrame(200.0, 120.0,
    input = UiInputSnapshot(keysPressed: {KeyX}, modsDown: {ModControl}))
  discard b.textField(text, "Name", state)
  require(text.len == 0, "Ctrl+X should cut the selection")
  b.endUiFrame(buildRenderCommands = false)

  discard b.beginUiFrame(200.0, 120.0,
    input = UiInputSnapshot(keysPressed: {KeyV}, modsDown: {ModSuper}))
  discard b.textField(text, "Name", state)
  require(text == "copy me", "Super+V should paste clipboard text")

proc testMouseSelection() =
  var b = newBuilder(fixedMeasureText)
  var text = "abcdef"
  let state = TextFieldStorage()

  discard b.beginUiFrame(200.0, 120.0)
  discard b.textField(text, "Name", state)
  b.endUiFrame(buildRenderCommands = false)

  discard b.beginUiFrame(200.0, 120.0,
    input = UiInputSnapshot(
      mouse: vec2(31.0'f32, 10.0'f32),
      mouseDown: {MouseLeft},
      mousePressed: {MouseLeft}))
  discard b.textField(text, "Name", state)
  require(state.cursorPos == 3, "mouse press should place the cursor at the nearest boundary")
  b.endUiFrame(buildRenderCommands = false)

  discard b.beginUiFrame(200.0, 120.0,
    input = UiInputSnapshot(
      mouse: vec2(11.0'f32, 10.0'f32),
      mouseDown: {MouseLeft}))
  discard b.textField(text, "Name", state)
  require(state.selectionActive and state.selectionAnchor == 3 and state.cursorPos == 1,
    "mouse drag should select text from the press position")

proc testMultipleClickSelection() =
  var b = newBuilder(fixedMeasureText)
  var text = "one two!"
  let state = TextFieldStorage()

  discard b.beginUiFrame(200.0, 120.0)
  discard b.textField(text, "Name", state)
  b.endUiFrame(buildRenderCommands = false)

  discard b.beginUiFrame(200.0, 120.0,
    input = UiInputSnapshot(
      mouse: vec2(51.0'f32, 10.0'f32),
      mouseDown: {MouseLeft},
      mousePressed: {MouseLeft},
      mouseClickCount: 2))
  discard b.textField(text, "Name", state)
  require(state.selectionActive and state.selectionAnchor == 4 and state.cursorPos == 7,
    "double-click should select the word under the pointer")
  b.endUiFrame(buildRenderCommands = false)

  discard b.beginUiFrame(200.0, 120.0,
    input = UiInputSnapshot(
      mouse: vec2(51.0'f32, 10.0'f32),
      mouseDown: {MouseLeft},
      mousePressed: {MouseLeft},
      mouseClickCount: 3))
  discard b.textField(text, "Name", state)
  require(state.selectionActive and state.selectionAnchor == 0 and
      state.cursorPos == text.len,
    "triple-click should select all text")

proc testHorizontalScrollAndTextInputRequest() =
  var b = newBuilder(fixedMeasureText)
  var text = "abcdefghij"
  let state = TextFieldStorage(cursorPos: text.len)

  discard b.beginUiFrame(200.0, 120.0)
  discard b.textField(text, "Name", state, maxWidth = 35.0'f32)
  b.endUiFrame(buildRenderCommands = false)

  discard b.beginUiFrame(200.0, 120.0,
    input = UiInputSnapshot(keysPressed: {KeyTab}))
  discard b.textField(text, "Name", state, maxWidth = 35.0'f32)
  b.endUiFrame(buildRenderCommands = false)

  let containerIndex = b.textContainerIndex()
  require(containerIndex >= 0 and b.frame.nodes[containerIndex].size.x == 35.0'f32,
    "text container should respect the text field maximum width")
  require(state.scrollOffsetX > 0.0'f32,
    "focused text extending past the content width should scroll horizontally")
  let cursorIndex = b.textCursorIndex()
  let fieldIndex = b.textFieldIndex()
  let fieldStyle = b.nodeStyle(fieldIndex)
  let contentWidth = b.frame.nodes[fieldIndex].size.x - fieldStyle.paddingX * 2.0'f32
  require(cursorIndex >= 0 and
      b.frame.nodes[cursorIndex].pos.x + b.frame.nodes[cursorIndex].size.x <= contentWidth,
    "cursor at the end of overflowing text should remain within the outer field")
  require(b.textInputRequest.active,
    "focused text field should request platform text input")
  require(fieldIndex >= 0 and
      b.textInputRequest.rectSize.x == b.frame.nodes[fieldIndex].size.x,
    "text input request should contain the final outer text field width")
  require(b.textInputRequest.cursorOffset >= 0.0'f32 and
      b.textInputRequest.cursorOffset <= b.textInputRequest.rectSize.x,
    "IME cursor offset should stay within the text field rectangle")

  discard b.beginUiFrame(200.0, 120.0,
    input = UiInputSnapshot(keysPressed: {KeyEscape}))
  discard b.textField(text, "Name", state, maxWidth = 35.0'f32)
  b.endUiFrame(buildRenderCommands = false)
  require(not b.textInputRequest.active,
    "clearing text field focus should stop requesting platform text input")

proc testMinimumWidth() =
  var b = newBuilder(fixedMeasureText)
  var text = "a"

  discard b.beginUiFrame(200.0, 120.0)
  discard b.textField(text, "Name", minWidth = 80.0'f32)
  b.endUiFrame(buildRenderCommands = false)

  let containerIndex = b.textContainerIndex()
  require(containerIndex >= 0 and b.frame.nodes[containerIndex].size.x == 80.0'f32,
    "text container should respect the text field minimum width")

proc testFractionalWidthDoesNotScroll() =
  var b = newBuilder(fractionalMeasureText)
  var text = "abcdef"
  let state = TextFieldStorage(cursorPos: text.len)

  discard b.beginUiFrame(200.0, 120.0)
  discard b.textField(text, "Name", state)
  b.endUiFrame(buildRenderCommands = false)

  discard b.beginUiFrame(200.0, 120.0,
    input = UiInputSnapshot(keysPressed: {KeyTab}))
  discard b.textField(text, "Name", state)
  b.endUiFrame(buildRenderCommands = false)

  let fieldIndex = b.textFieldIndex()
  require(fieldIndex >= 0 and
      b.frame.nodes[fieldIndex].size.x == ceil(b.frame.nodes[fieldIndex].size.x),
    "naturally fitted text field width should round up to a whole number")
  require(state.scrollOffsetX == 0.0'f32,
    "text that fits the field exactly should not scroll to reserve cursor width")

proc testTextBoxEditing() =
  var b = newBuilder(fixedMeasureText)
  b.readClipboardFn = readTestClipboard
  b.writeClipboardFn = writeTestClipboard
  var text = "abc\né👩‍💻\nxyz"
  let state = TextBoxStorage(cursorPos: 3)
  discard b.beginUiFrame(200, 120)
  discard b.textBox(text, "Box", state, width = 60, height = 40)
  b.endUiFrame(buildRenderCommands = false)
  discard b.beginUiFrame(200, 120, input = UiInputSnapshot(keysPressed: {KeyTab}))
  discard b.textBox(text, "Box", state, width = 60, height = 40)
  b.endUiFrame(buildRenderCommands = false)

  discard b.beginUiFrame(200, 120, input = UiInputSnapshot(keysPressed: {KeyEnter}))
  require(b.textBox(text, "Box", state, width = 60, height = 40) == TextBoxResult.TextChanged,
    "Enter should report a change")
  require(text == "abc\n\né👩‍💻\nxyz" and state.cursorPos == 4,
    "Enter should insert a newline without submitting")
  b.endUiFrame(buildRenderCommands = false)

  discard b.beginUiFrame(200, 120, input = UiInputSnapshot(keysPressed: {KeyDown}))
  discard b.textBox(text, "Box", state, width = 60, height = 40)
  require(state.cursorPos == 5, "Down should move to the next line")
  b.endUiFrame(buildRenderCommands = false)

  discard b.beginUiFrame(200, 120, input = UiInputSnapshot(keysPressed: {KeyRight}, modsDown: {ModShift}))
  discard b.textBox(text, "Box", state, width = 60, height = 40)
  require(state.selectionActive and state.cursorPos == 7,
    "Shift+Right should select a complete UTF-8 grapheme")
  b.endUiFrame(buildRenderCommands = false)

  discard b.beginUiFrame(200, 120, input = UiInputSnapshot(textInput: "Q\r\nR"))
  require(b.textBox(text, "Box", state, width = 60, height = 40) == TextBoxResult.TextChanged,
    "replacement should report a change")
  require(text == "abc\n\nQ\nR👩‍💻\nxyz",
    "replacement should preserve line breaks and normalize CRLF")
  b.endUiFrame(buildRenderCommands = false)

  discard b.beginUiFrame(200, 120, input = UiInputSnapshot(keysPressed: {KeyA, KeyC}, modsDown: {ModControl}))
  discard b.textBox(text, "Box", state, width = 60, height = 40)
  require(testClipboardContents() == text, "copy should preserve multiline selections")
  b.endUiFrame(buildRenderCommands = false)

  discard b.beginUiFrame(200, 120, input = UiInputSnapshot(keysPressed: {KeyV}, modsDown: {ModControl}))
  discard b.textBox(text, "Box", state, width = 60, height = 40)
  require(text == testClipboardContents(), "paste should preserve multiline clipboard content")
  b.endUiFrame(buildRenderCommands = false)

proc testTextBoxNavigationAndViewport() =
  var b = newBuilder(fixedMeasureText)
  var text = "abcdef\nx\nabcdef\n"
  let state = TextBoxStorage(cursorPos: 5)
  discard b.beginUiFrame(200, 120)
  discard b.textBox(text, "Box", state, width = 35, height = 40)
  b.endUiFrame(buildRenderCommands = false)
  discard b.beginUiFrame(200, 120, input = UiInputSnapshot(keysPressed: {KeyTab}))
  discard b.textBox(text, "Box", state, width = 35, height = 40)
  b.endUiFrame(buildRenderCommands = false)
  require(state.scrollOffsetX > 0, "long lines should scroll to reveal the cursor")

  discard b.beginUiFrame(200, 120, input = UiInputSnapshot(keysPressed: {KeyDown}))
  discard b.textBox(text, "Box", state, width = 35, height = 40)
  require(state.cursorPos == 8, "Down should clamp to the end of a short line")
  b.endUiFrame(buildRenderCommands = false)
  discard b.beginUiFrame(200, 120, input = UiInputSnapshot(keysPressed: {KeyDown}))
  discard b.textBox(text, "Box", state, width = 35, height = 40)
  require(state.cursorPos == 14, "vertical navigation should retain the preferred column")
  b.endUiFrame(buildRenderCommands = false)
  require(state.scrollOffsetY > 0 and b.textInputRequest.active,
    "viewport and IME request should follow the cursor to lower lines")

  discard b.beginUiFrame(200, 120, input = UiInputSnapshot(keysPressed: {KeyEnd}))
  discard b.textBox(text, "Box", state, width = 35, height = 40)
  require(state.cursorPos == 15, "End should move to the end of the current line")
  b.endUiFrame(buildRenderCommands = false)
  discard b.beginUiFrame(200, 120, input = UiInputSnapshot(keysPressed: {KeyEnd}, modsDown: {ModControl}))
  discard b.textBox(text, "Box", state, width = 35, height = 40)
  require(state.cursorPos == text.len, "Ctrl+End should move to the document end")
  b.endUiFrame(buildRenderCommands = false)

  discard b.beginUiFrame(200, 120, input = UiInputSnapshot(keysPressed: {KeyBackspace}))
  discard b.textBox(text, "Box", state, width = 35, height = 40)
  require(text == "abcdef\nx\nabcdef", "Backspace should join lines")
  b.endUiFrame(buildRenderCommands = false)

proc testTextBoxMouseAndWheel() =
  var b = newBuilder(fixedMeasureText)
  var text = "abc\ndef\nghi\njkl\nmno"
  let state = TextBoxStorage()
  discard b.beginUiFrame(200, 120)
  discard b.textBox(text, "Box", state, width = 60, height = 40)
  b.endUiFrame(buildRenderCommands = false)
  let fieldIndex = b.textFieldIndex()
  let origin = b.absoluteNodePos(fieldIndex)
  let padding = b.nodeStyle(fieldIndex)

  discard b.beginUiFrame(200, 120, input = UiInputSnapshot(
    mouse: origin + vec2(padding.paddingX + 11, padding.paddingY + 25),
    mouseDown: {MouseLeft}, mousePressed: {MouseLeft}))
  discard b.textBox(text, "Box", state, width = 60, height = 40)
  require(state.cursorPos == 5, "mouse click should place the cursor on the second line")
  b.endUiFrame(buildRenderCommands = false)

  discard b.beginUiFrame(200, 120, input = UiInputSnapshot(
    mouse: origin + vec2(padding.paddingX + 21, padding.paddingY + 5), mouseDown: {MouseLeft}))
  discard b.textBox(text, "Box", state, width = 60, height = 40)
  require(state.selectionActive and state.selectionAnchor == 5 and state.cursorPos == 2,
    "drag should select across lines")
  b.endUiFrame(buildRenderCommands = false)
  var selectionRows = 0
  for node in b.frame.nodes:
    if node.styleIndex == UiStyleIndexAccent.uint16 and node.size.y == 20.0'f32:
      require(node.size.x > 0, "selection should have visible width")
      inc selectionRows
  require(selectionRows == 2, "multiline selection should draw one highlight per line")

  discard b.beginUiFrame(200, 120, input = UiInputSnapshot(
    mouse: origin + vec2(padding.paddingX + 21, padding.paddingY + 5), wheel: vec2(0, -1)))
  discard b.textBox(text, "Box", state, width = 60, height = 40)
  b.endUiFrame(buildRenderCommands = false)
  require(state.scrollOffsetY > 0, "wheel should scroll without moving the caret")
  let offset = state.scrollOffsetY
  discard b.beginUiFrame(200, 120, input = UiInputSnapshot(
    mouse: origin + vec2(padding.paddingX + 21, padding.paddingY + 5)))
  discard b.textBox(text, "Box", state, width = 60, height = 40)
  b.endUiFrame(buildRenderCommands = false)
  require(state.scrollOffsetY == offset, "manual scroll should persist in later frames")

proc testTextBoxExistingCrLf() =
  var b = newBuilder(fixedMeasureText)
  var text = "a\r\nb"
  let state = TextBoxStorage(cursorPos: 3)
  discard b.beginUiFrame(200, 120)
  discard b.textBox(text, "Box", state)
  b.endUiFrame(buildRenderCommands = false)
  discard b.beginUiFrame(200, 120, input = UiInputSnapshot(keysPressed: {KeyTab}))
  discard b.textBox(text, "Box", state)
  b.endUiFrame(buildRenderCommands = false)
  discard b.beginUiFrame(200, 120, input = UiInputSnapshot(keysPressed: {KeyLeft}))
  discard b.textBox(text, "Box", state)
  require(state.cursorPos == 1, "Left should cross a CRLF as one line break")
  b.endUiFrame(buildRenderCommands = false)
  discard b.beginUiFrame(200, 120, input = UiInputSnapshot(keysPressed: {KeyDelete}))
  discard b.textBox(text, "Box", state)
  require(text == "ab", "Delete should remove both bytes of a CRLF")
  b.endUiFrame(buildRenderCommands = false)

proc buildFittingTextBox(b: var UiBuilder, text: var string, width: float32,
    state: TextBoxStorage) =
  discard b.beginUiFrame(300, 300)
  b.node("host"):
    discard b.size(width, 250).layout(LayoutVertical)
    discard b.textBox(text, "Box", state, flags = {TextBoxWrap, TextBoxFillX, TextBoxFitY})
    b.node("after"):
      discard b.size(10, 10)
  b.endUiFrame(buildRenderCommands = false)

proc testTextBoxWrapFitLayout() =
  var b = newBuilder(fixedMeasureText)
  for styleIndex in low(UiStyleIndex) .. high(UiStyleIndex):
    b.themeStyle(styleIndex).paddingX = 0
    b.themeStyle(styleIndex).paddingY = 0
  var text = "abcdefghij"
  let state = TextBoxStorage()
  b.buildFittingTextBox(text, 40, state)
  var viewport = b.textContainerIndex()
  var field = b.textFieldIndex()
  require(b.nodes[viewport].size.x == 40 and b.nodes[viewport].size.y == 60 and
      b.nodes[field].size.x == 40 and b.nodes[field].size.y == 60,
    "wrapped textbox should fill width and fit three visual rows in the first frame")
  let sibling = field + 2
  require(b.nodes[sibling].pos.y == 60, "following sibling should be laid out after the fitted textbox")
  b.buildFittingTextBox(text, 30, state)
  viewport = b.textContainerIndex()
  field = b.textFieldIndex()
  require(b.nodes[viewport].size.x == 30 and b.nodes[field].size.y == 80 and
      b.nodes[field + 2].pos.y == 80,
    "narrowing should rewrap, grow and reposition siblings in the same frame")
  b.buildFittingTextBox(text, 100, state)
  field = b.textFieldIndex()
  require(b.nodes[field].size.x == 100 and b.nodes[field].size.y == 20 and
      b.nodes[field + 2].pos.y == 20,
    "widening should shrink the textbox and reposition siblings in the same frame")
  text = "a\n\nb"
  b.buildFittingTextBox(text, 100, state)
  field = b.textFieldIndex()
  require(b.nodes[field].size.y == 60, "empty explicit lines should contribute to fitted height")
  text = "ab cd ef"
  b.buildFittingTextBox(text, 50, state)
  var renderedLines: seq[string] = @[]
  for i in 0 ..< b.nodes.len:
    if b.nodes[i].textIndex > 0:
      renderedLines.add(b.nodeText(i).text.value)
  require(renderedLines == @["ab ", "cd ef"], "wrap should prefer word boundaries without losing spaces")
  text = "👩‍💻x"
  b.buildFittingTextBox(text, 20, state)
  renderedLines = @[]
  for i in 0 ..< b.nodes.len:
    if b.nodes[i].textIndex > 0:
      renderedLines.add(b.nodeText(i).text.value)
  require(renderedLines == @["👩‍💻", "x"], "wrapping should never split a grapheme")
  text = ""
  b.buildFittingTextBox(text, 20, state)
  field = b.textFieldIndex()
  require(b.nodes[field].size.y == 40, "a wrapped hint should contribute its visual height")

proc testTextBoxFitNestedLayout() =
  var b = newBuilder(fixedMeasureText)
  for styleIndex in low(UiStyleIndex) .. high(UiStyleIndex):
    b.themeStyle(styleIndex).paddingX = 0
    b.themeStyle(styleIndex).paddingY = 0
  var text = "abcdef"
  discard b.beginUiFrame(300, 300)
  b.node("host"):
    discard b.size(30, 200).layout(LayoutVertical)
    b.node("fit-parent"):
      discard b.fillX().fitY().layout(LayoutVertical)
      discard b.textBox(text, "Box", flags = {TextBoxWrap, TextBoxFillX, TextBoxFitY})
      b.node("inner-sibling"):
        discard b.size(10, 10)
    b.node("outer-sibling"):
      discard b.size(10, 10)
  b.endUiFrame(buildRenderCommands = false)
  let field = b.textFieldIndex()
  let fitParent = int(b.nodes[field].parent)
  require(b.nodes[fitParent].size.y == 50 and b.nodes[field + 2].pos.y == 40 and
      b.nodes[field + 3].pos.y == 50,
    "fitted height should propagate through ancestors and reposition both siblings")

proc testTerminalWrappedTextBox() =
  var b = newBuilder(fixedTerminalMeasureText, backendType = UiBackendType.Terminal)
  for styleIndex in low(UiStyleIndex) .. high(UiStyleIndex):
    b.themeStyle(styleIndex).paddingX = 0
    b.themeStyle(styleIndex).paddingY = 0
  for styleIndex in low(UiTextStyleIndex) .. high(UiTextStyleIndex):
    b.themeTextStyle(styleIndex).fontSize = 1
  var text = "abcdefghi"
  let state = TextBoxStorage()
  b.buildFittingTextBox(text, 6, state)
  let viewport = b.textContainerIndex()
  require(b.nodes[viewport].size.x == 6 and b.nodes[viewport].size.y == 2,
    "terminal wrapping should fit two cell rows")

proc testWrappedTextBoxInTable() =
  var b = newBuilder(fixedMeasureText)
  for styleIndex in low(UiStyleIndex) .. high(UiStyleIndex):
    b.themeStyle(styleIndex).paddingX = 0
    b.themeStyle(styleIndex).paddingY = 0
  var text = "abcdefgh"
  discard b.beginUiFrame(300, 300)
  b.node("host"):
    discard b.size(70, 200).layout(LayoutVertical)
    b.tableLayout([tableColumnFixed(20), tableColumnFill()], 0, 0):
      discard b.fillX().fitY()
      b.node:
        discard b.size(20, 10)
      b.node:
        discard b.fillX().fitY()
        discard b.textBox(text, "Box", flags = {TextBoxWrap, TextBoxFillX, TextBoxFitY})
      b.node:
        discard b.size(20, 10)
      b.node:
        discard b.size(10, 10)
  b.endUiFrame(buildRenderCommands = false)
  let viewport = b.textContainerIndex()
  let field = b.textFieldIndex()
  require(b.nodes[viewport].size.x == 50 and b.nodes[field].size.y == 40,
    "wrapping should use the table cell's resolved fill width")
  require(b.nodes[field + 2].pos.y == 40,
    "table rows should follow the fitted textbox in the first frame")

proc testWrappedTextBoxInScrollBox() =
  for fit in [false, true]:
    var b = newBuilder(fixedMeasureText)
    for styleIndex in low(UiStyleIndex) .. high(UiStyleIndex):
      b.themeStyle(styleIndex).paddingX = 0
      b.themeStyle(styleIndex).paddingY = 0
    var text = "abcdefgh"
    let flags = if fit: {TextBoxWrap, TextBoxFillX, TextBoxFitY} else: {TextBoxWrap, TextBoxFillX}
    discard b.beginUiFrame(300, 300)
    b.node("host"):
      discard b.size(40, 100)
      b.scrollBox:
        discard b.sizeToParentX().fitY()
        b.layoutVertical:
          discard b.fillX().fitY()
          discard b.textBox(text, "Box", height = 60, flags = flags)
          b.node:
            discard b.size(10, 10)
    b.endUiFrame(buildRenderCommands = false)
    # The first mask is the scroll box, so find the text box via its semantic role.
    var field = -1
    for i in 0 ..< b.nodes.len:
      let sem = b.nodeSemantics(i)
      if sem != nil and sem.role == SemanticMultilineTextInput:
        field = i
    let expectedHeight = if fit: 40.0'f32 else: 60.0'f32
    require(field >= 0 and b.nodes[field].size.x == 40 and
        b.nodes[field].size.y == expectedHeight and b.nodes[field + 2].pos.y == expectedHeight,
      "wrapping should resolve fill width and propagate height through a scroll box")
    var textRows = 0
    for i in 0 ..< b.nodes.len:
      if b.nodes[i].textIndex > 0:
        inc textRows
    require(textRows == 2, "scroll-box wrapping should use the first frame's resolved width")

proc testTextBoxWrapNavigation() =
  var b = newBuilder(fixedMeasureText)
  var text = "abcdefgh"
  let state = TextBoxStorage()
  discard b.beginUiFrame(200, 120)
  discard b.textBox(text, "Box", state, width = 30, height = 60, flags = {TextBoxWrap})
  b.endUiFrame(buildRenderCommands = false)
  let field = b.textFieldIndex()
  let origin = b.absoluteNodePos(field)
  let style = b.nodeStyle(field)
  discard b.beginUiFrame(200, 120, input = UiInputSnapshot(
    mouse: origin + vec2(style.paddingX + 11, style.paddingY + 25),
    mouseDown: {MouseLeft}, mousePressed: {MouseLeft}))
  discard b.textBox(text, "Box", state, width = 30, height = 60, flags = {TextBoxWrap})
  require(state.cursorPos == 4, "clicking a wrapped row should place the cursor there")
  b.endUiFrame(buildRenderCommands = false)
  discard b.beginUiFrame(200, 120, input = UiInputSnapshot(keysPressed: {KeyEnd}))
  discard b.textBox(text, "Box", state, width = 30, height = 60, flags = {TextBoxWrap})
  require(state.cursorPos == 6, "End should move to the end of the visual row")
  b.endUiFrame(buildRenderCommands = false)
  let cursor = b.textCursorIndex()
  require(cursor >= 0 and b.nodes[cursor].pos.y == 20 and state.scrollOffsetX == 0 and
      b.nodes[cursor].pos.x + b.nodes[cursor].size.x <= 30,
    "caret at a wrap boundary should remain on the previous visual row after End")
  discard b.beginUiFrame(200, 120, input = UiInputSnapshot(keysPressed: {KeyRight}))
  discard b.textBox(text, "Box", state, width = 30, height = 60, flags = {TextBoxWrap})
  require(state.cursorPos == 6, "Right should move across a soft break without skipping text")
  b.endUiFrame(buildRenderCommands = false)
  require(b.nodes[b.textCursorIndex()].pos.y == 40, "Right should put the caret on the next visual row")
  discard b.beginUiFrame(200, 120, input = UiInputSnapshot(keysPressed: {KeyLeft}))
  discard b.textBox(text, "Box", state, width = 30, height = 60, flags = {TextBoxWrap})
  require(state.cursorPos == 6, "Left should move back across a soft break without skipping text")
  b.endUiFrame(buildRenderCommands = false)
  require(b.nodes[b.textCursorIndex()].pos.y == 20, "Left should restore the previous visual row")
  discard b.beginUiFrame(200, 120, input = UiInputSnapshot(keysPressed: {KeyDown}))
  discard b.textBox(text, "Box", state, width = 30, height = 60, flags = {TextBoxWrap})
  require(state.cursorPos == 8, "Down should navigate to the next visual row")
  b.endUiFrame(buildRenderCommands = false)
  discard b.beginUiFrame(200, 120, input = UiInputSnapshot(keysPressed: {KeyUp}, modsDown: {ModShift}))
  discard b.textBox(text, "Box", state, width = 30, height = 60, flags = {TextBoxWrap})
  require(state.cursorPos == 6 and state.selectionActive and state.selectionAnchor == 8,
    "Shift+Up should select across wrapped rows")
  b.endUiFrame(buildRenderCommands = false)
  require(text == "abcdefgh", "wrapping must not alter stored text")

proc testTextBoxEnterBehaviors() =
  for variant in 0 .. 4:
    for action in [TextBoxEnterBehavior.InsertNewline, TextBoxEnterBehavior.Submit]:
      for payload in ["", "\r\n"]:
        var b = newBuilder(fixedMeasureText)
        var text = "abc"
        let state = TextBoxStorage(cursorPos: 3)
        let enter = if variant == 0: action else: TextBoxEnterBehavior.InsertNewline
        let ctrl = if variant == 1 or variant == 3 or variant == 4:
          action else: TextBoxEnterBehavior.InsertNewline
        let shift = if variant == 2: action else: TextBoxEnterBehavior.InsertNewline
        let mods = case variant
          of 0: default(UiModifiers)
          of 1: {ModControl}
          of 2: {ModShift}
          of 3: {ModControl, ModShift}
          else: {ModSuper}
        template buildBox(): TextBoxResult =
          b.textBox(text, "Box", state, enterBehavior = enter,
            ctrlEnterBehavior = ctrl, shiftEnterBehavior = shift)
        discard b.beginUiFrame(200, 120)
        require(buildBox() == TextBoxResult.NoChange, "idle textbox should report no change")
        b.endUiFrame(buildRenderCommands = false)
        discard b.beginUiFrame(200, 120, input = UiInputSnapshot(keysPressed: {KeyTab}))
        discard buildBox()
        b.endUiFrame(buildRenderCommands = false)
        state.selectionAnchor = 1
        state.selectionActive = true
        discard b.beginUiFrame(200, 120, input = UiInputSnapshot(
          keysPressed: {KeyEnter}, modsDown: mods, textInput: payload))
        let outcome = buildBox()
        if action == TextBoxEnterBehavior.Submit:
          require(outcome == TextBoxResult.Submitted and text == "abc",
            "configured Enter submission should preserve text and not insert a newline")
          require(b.focusedNode == noneNodeId(), "submission should clear focus")
        else:
          require(outcome == TextBoxResult.TextChanged and text == "a\n",
            "configured Enter newline should replace the selection exactly once")
          require(b.focusedNode != noneNodeId(), "newline insertion should keep focus")
        b.endUiFrame(buildRenderCommands = false)
        if action == TextBoxEnterBehavior.Submit:
          require(not b.textInputRequest.active and not b.hasTextCursor(),
            "submitted textbox should stop text input and hide its caret")
        else:
          discard b.beginUiFrame(200, 120, input = UiInputSnapshot(
            keysRepeated: {KeyEnter}, modsDown: mods, textInput: payload))
          require(buildBox() == TextBoxResult.TextChanged and text == "a\n\n",
            "configured newline should support key repeat without duplicate newlines")
          b.endUiFrame(buildRenderCommands = false)

proc testTextBoxResultPrecedenceAndRepeats() =
  var b = newBuilder(fixedMeasureText)
  var text = "a"
  let state = TextBoxStorage(cursorPos: 1)
  template buildBox(): TextBoxResult =
    b.textBox(text, "Box", state, enterBehavior = TextBoxEnterBehavior.Submit)
  discard b.beginUiFrame(200, 120)
  discard buildBox()
  b.endUiFrame(buildRenderCommands = false)
  discard b.beginUiFrame(200, 120, input = UiInputSnapshot(keysPressed: {KeyTab}))
  discard buildBox()
  b.endUiFrame(buildRenderCommands = false)
  discard b.beginUiFrame(200, 120, input = UiInputSnapshot(keysRepeated: {KeyEnter}, textInput: "\n"))
  require(buildBox() == TextBoxResult.NoChange and text == "a",
    "repeated submit key should neither submit nor insert a newline")
  b.endUiFrame(buildRenderCommands = false)
  discard b.beginUiFrame(200, 120, input = UiInputSnapshot(keysPressed: {KeyEnter}, textInput: "b\n"))
  require(buildBox() == TextBoxResult.Submitted and text == "ab",
    "submission should take precedence over a same-frame text edit")
  b.endUiFrame(buildRenderCommands = false)
  discard b.beginUiFrame(200, 120, input = UiInputSnapshot(keysPressed: {KeyTab}))
  discard buildBox()
  b.endUiFrame(buildRenderCommands = false)
  discard b.beginUiFrame(200, 120, input = UiInputSnapshot(keysPressed: {KeyEscape}, textInput: "c"))
  require(buildBox() == TextBoxResult.Cancelled and text == "abc",
    "cancellation should take precedence without reverting edits")
  b.endUiFrame(buildRenderCommands = false)
  require(not b.textInputRequest.active and not b.hasTextCursor(),
    "cancelled textbox should stop text input and hide its caret")
  discard b.beginUiFrame(200, 120, input = UiInputSnapshot(keysPressed: {KeyTab}))
  discard buildBox()
  b.endUiFrame(buildRenderCommands = false)
  discard b.beginUiFrame(200, 120, input = UiInputSnapshot(keysPressed: {KeyEnter, KeyEscape}))
  require(buildBox() == TextBoxResult.Cancelled and text == "abc",
    "cancellation should take precedence over a same-frame submission")
  b.endUiFrame(buildRenderCommands = false)
  discard b.beginUiFrame(200, 120, input = UiInputSnapshot(keysPressed: {KeyEscape}))
  require(buildBox() == TextBoxResult.NoChange, "unfocused textbox should ignore Escape")
  b.endUiFrame(buildRenderCommands = false)

proc keyEvent(key: UiKey, kind = ueKeyDown, mods: UiModifiers = {}): UiEvent =
  UiEvent(kind: kind, key: key, mods: mods)

proc textEvent(text: string): UiEvent =
  UiEvent(kind: ueText, text: text)

proc testTextFieldHandlesAllEventsOfAFrame() =
  var b = newBuilder(fixedMeasureText)
  var text = ""
  let state = TextFieldStorage()
  discard b.beginUiFrame(200.0, 120.0)
  discard b.textField(text, "Name", state)
  b.endUiFrame(buildRenderCommands = false)
  discard b.beginUiFrame(200.0, 120.0, input = UiInputSnapshot(keysPressed: {KeyTab}))
  discard b.textField(text, "Name", state)
  b.endUiFrame(buildRenderCommands = false)

  discard b.beginUiFrame(200.0, 120.0, input = UiInputSnapshot(events: @[
    textEvent("a"), textEvent("b"), keyEvent(KeyBackspace), keyEvent(KeyBackspace, ueKeyRepeat),
    textEvent("c"), keyEvent(KeyLeft), textEvent("d")]))
  discard b.textField(text, "Name", state)
  require(text == "dc", "ordered events of one frame must all apply: a, b, 2x Backspace, c, Left, d")
  b.endUiFrame(buildRenderCommands = false)

  discard b.beginUiFrame(200.0, 120.0, input = UiInputSnapshot(events: @[
    keyEvent(KeyEnter), textEvent("x")]))
  require(b.textField(text, "Name", state) and text == "dxc",
    "submitting must not drop later events of the same frame")
  b.endUiFrame(buildRenderCommands = false)

proc testTextBoxHandlesAllEventsOfAFrame() =
  var b = newBuilder(fixedMeasureText)
  var text = ""
  let state = TextBoxStorage()
  discard b.beginUiFrame(200.0, 120.0)
  discard b.textBox(text, "Box", state)
  b.endUiFrame(buildRenderCommands = false)
  discard b.beginUiFrame(200.0, 120.0, input = UiInputSnapshot(keysPressed: {KeyTab}))
  discard b.textBox(text, "Box", state)
  b.endUiFrame(buildRenderCommands = false)

  discard b.beginUiFrame(200.0, 120.0, input = UiInputSnapshot(events: @[
    textEvent("ab"), keyEvent(KeyEnter), textEvent("c"), keyEvent(KeyUp), textEvent("X"),
    keyEvent(KeyDown), keyEvent(KeyBackspace)]))
  require(b.textBox(text, "Box", state) == TextBoxResult.TextChanged and text == "aXb\n",
    "ordered edits and navigation in one frame must apply in sequence")
  b.endUiFrame(buildRenderCommands = false)

proc testTextFieldClickAndDragInOneFrame() =
  var b = newBuilder(fixedMeasureText)
  var text = "abcdef"
  let state = TextFieldStorage()
  discard b.beginUiFrame(200.0, 120.0)
  discard b.textField(text, "Name", state)
  b.endUiFrame(buildRenderCommands = false)
  let fieldIndex = b.textFieldIndex()
  let origin = b.absoluteNodePos(fieldIndex)
  let padding = b.nodeStyle(fieldIndex)
  let startX = origin.x + padding.paddingX + 5.0'f32
  let y = origin.y + padding.paddingY + 5.0'f32
  discard b.beginUiFrame(200.0, 120.0, input = UiInputSnapshot(events: @[
    UiEvent(kind: ueMouseDown, mouse: vec2(startX, y), clickCount: 1),
    UiEvent(kind: ueMouseMove, mouse: vec2(startX + 30.0'f32, y)),
    UiEvent(kind: ueMouseUp, mouse: vec2(startX + 30.0'f32, y)),
    UiEvent(kind: ueMouseMove, mouse: vec2(startX + 50.0'f32, y))]))
  discard b.textField(text, "Name", state)
  require(state.selectionActive and state.selectionAnchor != state.cursorPos,
    "press, drag and release within one frame must select text")
  let cursor = state.cursorPos
  b.endUiFrame(buildRenderCommands = false)
  require(cursor > 0, "dragging should move the cursor")

proc testTextFieldPressAndReleaseInOneFrameFocuses() =
  for withEvents in [false, true]:
    var b = newBuilder(fixedMeasureText)
    var text = "abcdef"
    let state = TextFieldStorage()
    discard b.beginUiFrame(200.0, 120.0)
    discard b.textField(text, "Name", state)
    b.endUiFrame(buildRenderCommands = false)
    let fieldIndex = b.textFieldIndex()
    let origin = b.absoluteNodePos(fieldIndex)
    let padding = b.nodeStyle(fieldIndex)
    let position = origin + vec2(padding.paddingX + 25.0'f32, padding.paddingY + 5.0'f32)
    var input = UiInputSnapshot(mouse: position, mousePressed: {MouseLeft},
      mouseReleased: {MouseLeft}, mouseClickCount: 1)
    if withEvents:
      input.events = @[UiEvent(kind: ueMouseDown, mouse: position, clickCount: 1),
        UiEvent(kind: ueMouseUp, mouse: position, clickCount: 1)]
    discard b.beginUiFrame(200.0, 120.0, input = input)
    discard b.textField(text, "Name", state)
    require(b.focusedNode == b.frame.nodes[fieldIndex].id and state.cursorPos > 0,
      "a press and release in one frame must focus the text field and place the caret")
    b.endUiFrame(buildRenderCommands = false)

proc runTests() =
  testTextFieldPressAndReleaseInOneFrameFocuses()
  testTextFieldHandlesAllEventsOfAFrame()
  testTextBoxHandlesAllEventsOfAFrame()
  testTextFieldClickAndDragInOneFrame()
  testTerminalTextFieldIsOneRowHigh()
  testTextFieldKeyboardFocus()
  testTextFieldShowsFocus()
  testUnicodeSelectionAndReplacement()
  testClipboardShortcuts()
  testMouseSelection()
  testMultipleClickSelection()
  testHorizontalScrollAndTextInputRequest()
  testMinimumWidth()
  testFractionalWidthDoesNotScroll()
  testTextBoxEditing()
  testTextBoxNavigationAndViewport()
  testTextBoxMouseAndWheel()
  testTextBoxExistingCrLf()
  testTextBoxWrapFitLayout()
  testTextBoxFitNestedLayout()
  testTerminalWrappedTextBox()
  testWrappedTextBoxInTable()
  testWrappedTextBoxInScrollBox()
  testTextBoxWrapNavigation()
  testTextBoxEnterBehaviors()
  testTextBoxResultPrecedenceAndRepeats()

when isMainModule:
  runTests()
