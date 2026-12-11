## Standard controls built from nuigi's low-level node API.
##
## Contains labels, buttons, checkboxes, sliders, text fields, tooltips,
## scroll boxes, fixed-height virtual lists, and related helpers. Stateful
## controls use stable node IDs and `UiNodeStorageData`; many scrolling widgets
## defer child construction until the viewport size is known.

import std/math
import nuigi
import nuigi/core/[vecmath, arena, array_view]
import nuigi/debug/profiler
import nuigi/widgets/collapsing_header
import nuigi/widgets/colorpicker
import nuigi/widgets/textfield

import nuigi/layout/flex
export collapsing_header, colorpicker, textfield

include nuigi/util/compat2

type UiVirtualListItemProc* = proc(b: var UiBuilder, itemIndex: int, userData: int) {.nimcall, gcsafe, raises: [].}

proc virtualList*(b: var UiBuilder,
    scrollOffset: var float,
    inItemCount: int,
    inItemHeight: float32,
    inBuildItem: UiVirtualListItemProc,
    inItemUserData: int = 0)

template label*(b: var UiBuilder, inText: string, body: untyped): untyped =
  b.node:
    discard b.fitX().fitY()
    discard b.copyTextStyleIndex(UiStyleIndexLabelText)
    body
    discard b.text(inText)

template labelWrapped*(b: var UiBuilder, inText: string, body: untyped): untyped =
  b.node:
    discard b.wrapText().fitY()
    discard b.copyTextStyleIndex(UiStyleIndexLabelText)
    body
    discard b.text(inText)

proc label*(b: var UiBuilder, inText: string) =
  b.node:
    discard b.fitX().fitY()
    discard b.copyTextStyleIndex(UiStyleIndexLabelText)
    discard b.text(inText)

func containsHighlight(indices: openArray[int], byteOffset: int): bool =
  for i in 0 ..< indices.len:
    if indices[i] == byteOffset:
      return true
  return false

func utf8RuneByteLen(first: char): int {.inline.} =
  let value = first.ord
  if value < 0x80: 1
  elif (value and 0xe0) == 0xc0: 2
  elif (value and 0xf0) == 0xe0: 3
  elif (value and 0xf8) == 0xf0: 4
  else: 1

proc addHighlightedTextSpan(b: var UiBuilder, inText: string,
  runeStarts: openArray[int], startRune, endRune: int, highlighted: bool,
    color, highlightColor: UiColor, fontScale: float32, oversize: var int) =
  const ellipsis = "…"
  const ellipsisRunes = 1
  var prefixRunes = endRune - startRune
  var suffixRunes = 0
  var abbreviated = false
  if not highlighted and oversize > 0 and prefixRunes > ellipsisRunes + 2:
    let reduction = min(oversize, prefixRunes - ellipsisRunes - 2)
    let keptRunes = prefixRunes - reduction - ellipsisRunes
    prefixRunes = (keptRunes + 1) div 2
    suffixRunes = keptRunes - prefixRunes
    oversize -= reduction
    abbreviated = true

  let spanColor = if highlighted: highlightColor else: color
  let labelFontSize = b.themeTextStyle(UiStyleIndexLabelText)[].fontSize * fontScale
  if prefixRunes > 0:
    b.node:
      discard b.fit().copyTextStyleIndex(UiStyleIndexLabelText)
        .textColor(spanColor).fontSize(labelFontSize)
      discard b.text(inText[runeStarts[startRune] ..< runeStarts[startRune + prefixRunes]])
  if abbreviated:
    b.node:
      discard b.fit().copyTextStyleIndex(UiStyleIndexLabelText)
        .textColor(color).fontSize(labelFontSize)
      discard b.text(ellipsis)
    if suffixRunes > 0:
      b.node:
        discard b.fit().copyTextStyleIndex(UiStyleIndexLabelText)
          .textColor(color).fontSize(labelFontSize)
        discard b.text(inText[runeStarts[endRune - suffixRunes] ..< runeStarts[endRune]])

proc highlightedText*(b: var UiBuilder, inText: string,
    highlightedIndices: openArray[int], color, highlightColor: UiColor,
    maxWidth: int = int.high, fontScale: float32 = 1.0'f32) =
  ## Renders highlighted UTF-8 runes while abbreviating only ordinary spans.
  var runeStarts = b.frame.arena[].allocEmptyArray(inText.len + 1, int)
  var byteOffset = 0
  while byteOffset < inText.len:
    runeStarts.add(byteOffset)
    byteOffset += min(utf8RuneByteLen(inText[byteOffset]), inText.len - byteOffset)
  runeStarts.add(inText.len)

  b.layoutHorizontal:
    b.debugName("highlighted-text")
    discard b.fit()
    var oversize = max(0, runeStarts.len - 1 - max(0, maxWidth))
    var spanStart = 0
    while spanStart < runeStarts.len - 1:
      let highlighted = containsHighlight(highlightedIndices, runeStarts[spanStart])
      var spanEnd = spanStart + 1
      while spanEnd < runeStarts.len - 1 and
        containsHighlight(highlightedIndices, runeStarts[spanEnd]) == highlighted:
        inc spanEnd
      addHighlightedTextSpan(b, inText, runeStarts.toOpenArray(), spanStart, spanEnd,
        highlighted, color, highlightColor, fontScale, oversize)
      spanStart = spanEnd

template tooltip*(b: var UiBuilder, body: untyped): untyped =
  block:
    prof("tooltip")
    let input = b.frameCtx.input
    b.withParent(b.overlays):
      b.node("tooltip"):
        discard b.semanticRole(SemanticTooltip)
        discard b.semanticState({SemanticLiveRegion})
        body
        discard b.offsets(input.mouse.x, input.mouse.y, 0, 0).pivot(0, 1).finishAnchors().noHover()

template tabBar*(b: var UiBuilder, tabs: openArray[string], activeTab: var int, body: untyped): untyped =
  block:
    prof("tabBar")
    var focusTabContent = false
    if tabs.len <= 0:
      activeTab = 0
    else:
      activeTab = clamp(activeTab, 0, tabs.len - 1)

    b.layoutVertical("tab-bar"):
      discard b.sizeToParentX().sizeToParentY()

      b.node("tab-bar-header"):
        discard b.styleIndex(UiStyleIndexTabBarHeader)
        if b.backendType == UiBackendType.Terminal:
          discard b.padding(0)
          discard b.gap(1)
        else:
          discard b.gapRelative(4.0'f32 / 18.0'f32)
        discard b.fillX().fitY()
        discard b.flexLayout(true).flexFlow(FlexDirectionRow, FlexWrap)
        discard b.animateHeight().animateDelayed()
        discard b.fillBackground()
        discard b.semanticRole(SemanticTabList)

        var firstTabId = noneNodeId()
        var previousTabId = noneNodeId()
        var tabNodeIndices: seq[int] = @[]
        for i in 0 ..< tabs.len:
          let isActive = i == activeTab
          discard b.pushId(i.uint64)
          b.node("tab-bar-item"):
            let tabId = b.currentNode.id
            let tabNodeIdx = b.currentNodeIndex
            if firstTabId == noneNodeId():
              firstTabId = tabId
            tabNodeIndices.add(tabNodeIdx)
            discard b.styleIndex(if isActive: UiStyleIndexTabBarItemActive else: UiStyleIndexTabBarItem)
            discard b.copyTextStyleIndex(if isActive: UiStyleIndexTabBarItemActiveText else: UiStyleIndexTabBarItemText)
            if b.backendType == UiBackendType.Terminal:
              discard b.padding(0).borderWidth(0)
            discard b.fitX().fitY()
            discard b.fillBackground()
            discard b.text(tabs[i])
            discard b.semanticRole(SemanticTab)
            if isActive:
              discard b.semanticState({SemanticSelected})
            discard b.semanticActions({SemanticSelect})
            discard b.focusable({FocusTabStop, FocusActivatable})
            var request = default(UiSemanticRequest)
            while b.takeSemanticRequest(tabId, {SemanticSelect}, request):
              activeTab = i
            if previousTabId != noneNodeId():
              b.focusNavigationTarget(NavLeft, previousTabId)
              b.focusNavigationTarget(previousTabId, NavRight, tabId)
            if b.previousOutput.clickedId == tabId:
              b.requestFocus()
              activeTab = i
            elif b.wasFocusActivated():
              activeTab = i
              focusTabContent = true
            discard b.focusHighlight()
            discard b.animatePos().animateDelayed()
            previousTabId = tabId
          discard b.popId()

        when not defined(nuiNoSemantics):
          for i in 0 ..< tabNodeIndices.len:
            if tabNodeIndices[i] >= 0 and tabNodeIndices[i] < b.nodes.len:
              let semantics = b.ensureNodeSemantics(b.nodes[tabNodeIndices[i]].addr).addr
              semantics.states.excl {SemanticSelected}
              if i == activeTab:
                semantics.states.incl SemanticSelected

        if firstTabId != noneNodeId() and previousTabId != noneNodeId():
          b.focusNavigationTarget(firstTabId, NavLeft, previousTabId)
          b.focusNavigationTarget(previousTabId, NavRight, firstTabId)

      b.node("tab-bar-content"):
        discard b.styleIndex(UiStyleIndexTabBarContent)
        discard b.semanticRole(SemanticTabPanel)
        if b.backendType == UiBackendType.Terminal:
          discard b.padding(0)
        discard b.sizeToParentX().sizeToParentY()
        discard b.fillBackground()
        let firstContentFocusItem = b.frame.focusItems.len
        body
        if focusTabContent:
          for focusItemIndex in firstContentFocusItem ..< b.frame.focusItems.len:
            let focusItem = b.frame.focusItems[focusItemIndex]
            if FocusDisabled notin focusItem.flags:
              discard b.requestFocus(focusItem.nodeId)
              break

proc button*(b: var UiBuilder, text: string): bool =
  ## Returns true when activated; multiple semantic activations still return
  ## one boolean true.
  prof("button")
  let nodeIndex = b.nodes.len
  var focusActivated = false
  var semanticActivations = 0

  b.node:
    b.debugName("button")
    discard b.copyStyleIndex(UiStyleIndexButton)
    discard b.copyTextStyleIndex(UiStyleIndexButtonText)
    discard b.fitX().fitY()
    discard b.text(text)
    discard b.semanticRole(SemanticButton)
    let nodeId = b.currentNode.id
    semanticActivations = b.semanticActivateCount(nodeId)
    discard b.focusable({FocusTabStop, FocusActivatable})
    if b.previousOutput.clickedId == nodeId:
      b.requestFocus()
    focusActivated = b.wasFocusActivated()
    let wasHovered = b.previousOutput.hoveredId == nodeId
    discard b.fillBackground()
    b.animate(b.previousOutput.clickedId == nodeId or
        b.previousOutput.hoverBeganId == nodeId or
        b.previousOutput.hoverEndedId == nodeId):
      discard b.backgroundColorAnim(if wasHovered:
        b.themeStyle(UiStyleIndexButtonHover)[].fillColor
      else:
        b.themeStyle(UiStyleIndexButton)[].fillColor)
      if b.previousOutput.clickedId == nodeId:
        b.ensureNodeStyle(b.currentNode).fillColor = b.themeTextStyle(UiStyleIndexButtonText)[].textColor
    discard b.focusHighlight()

  let id = b.nodes[nodeIndex].id
  b.previousOutput.clickedId == id or focusActivated or semanticActivations > 0

template menuItem*(b: var UiBuilder, inBody: untyped, inHovered: untyped, inClicked: untyped): untyped =
  block:
    prof("menuItem")
    b.layoutVertical:
      discard b.copyStyleIndex(UiStyleIndexMenuItem)
      discard b.semanticRole(SemanticMenuItem)
      let menuItemId = b.currentNode.id
      discard b.semanticActions({SemanticActivate})
      discard b.fitX().fitY().fillX()
      inBody
      let wasHovered = b.wasHovered(b.stack[^1], includeChildren = true)
      discard b.fillBackground()
      discard b.backgroundColor(if wasHovered:
        b.themeStyle(UiStyleIndexMenuItemHover)[].fillColor
      else:
        b.themeStyle(UiStyleIndexMenuItem)[].fillColor)
      if wasHovered:
        b.ensureNodeText(b.currentNode).textColor = b.themeTextStyle(UiStyleIndexMenuItemHoverText)[].textColor
        inHovered
        discard
      else:
        b.ensureNodeText(b.currentNode).textColor = b.themeTextStyle(UiStyleIndexMenuItemText)[].textColor
      if b.wasClicked(includeChildren = true):
        inClicked
        discard
      var request = default(UiSemanticRequest)
      while b.takeSemanticRequest(menuItemId, {SemanticActivate}, request):
        b.anythingAnimating = true
        inClicked
        discard

template menuItem*(b: var UiBuilder, inBody: untyped): untyped =
  menuItem(b, inBody):
    discard
  do:
    discard

template menuBarItem*(b: var UiBuilder, inOpen: var bool, inBody: untyped, inHovered: untyped, inClicked: untyped, onOpen: untyped): untyped =
  block:
    prof("menuBarItem")
    b.node:
      discard b.copyStyleIndex(UiStyleIndexMenuItem)
      discard b.semanticRole(SemanticMenuItem)
      let menuItemId = b.currentNode.id
      discard b.semanticActions({SemanticActivate})
      discard b.fitX().fitY().paddingRelative(4.0'f32 / 18.0'f32)
      inBody
      let wasHovered = b.wasHovered(b.stack[^1], includeChildren = true)
      discard b.fillBackground()
      discard b.backgroundColor(if wasHovered:
        b.themeStyle(UiStyleIndexMenuItemHover)[].fillColor
      else:
        b.themeStyle(UiStyleIndexMenuItem)[].fillColor)
      if wasHovered:
        b.ensureNodeText(b.currentNode).textColor = b.themeTextStyle(UiStyleIndexMenuItemHoverText)[].textColor
        inHovered
        discard
      else:
        b.ensureNodeText(b.currentNode).textColor = b.themeTextStyle(UiStyleIndexMenuItemText)[].textColor
      if b.wasPressed(includeChildren = true):
        inOpen = not inOpen
        inClicked
        discard
      var request = default(UiSemanticRequest)
      while b.takeSemanticRequest(menuItemId, {SemanticActivate}, request):
        b.anythingAnimating = true
        inOpen = not inOpen
        inClicked
        discard

    if inOpen:
      onOpen

template menuBar*(b: var UiBuilder, inBody: untyped): untyped =
  block:
    prof("menuBar")
    b.node("menu-bar"):
      discard b.semanticRole(SemanticMenuBar)
      discard b.fillX().fitY()
        .paddingRelative(4.0'f32 / 18.0'f32)
      if b.backendType == UiBackendType.Terminal:
        discard b.gap(1)
      else:
        discard b.gapRelative(4.0'f32 / 18.0'f32)
      discard b.flexLayout(true).flexFlow(FlexDirectionRow, FlexWrap)
      discard b.fillBackground().styleIndex(UiStyleIndexMenuBar)
      inBody

template menu*(b: var UiBuilder, inOpen: var bool, inAnchorX, inAnchorY: float32, inBody: untyped, inMinWidth: float32 = 160.0): untyped =
  block:
    prof("menu")
    if inOpen:
      var popupIdx = -1
      let input = b.frameCtx.input
      var previousNodeIndex = -1

      b.withParent(b.overlays):
        b.node("menu-popup"):
          popupIdx = b.stack[^1]
          discard b.deferPostProcess()
          discard b.position(inAnchorX, inAnchorY)
          discard b.layout(LayoutVertical)
          discard b.minWidth(inMinWidth)
          discard b.fitX().fitY()
          discard b.styleIndex(UiStyleIndexMenu)
          discard b.semanticRole(SemanticMenu)
          if b.backendType == UiBackendType.Terminal:
            let borderWidths = b.currentNodeStyle()[].resolvedBorderWidths
            if borderWidths.left > 0.0'f32 or borderWidths.top > 0.0'f32 or
                borderWidths.right > 0.0'f32 or borderWidths.bottom > 0.0'f32:
              discard b.padding(1)
          discard b.fillBackground()
          # When the window is removed from the live tree it is promoted to a virtual node;
          # animate its transform scale from 1 down to 0 so it shrinks away, then gets dropped.
          previousNodeIndex = b.previousNodeIndex(b.currentNode.id, b.currentNodeIndex)
          var previousScale = vecmath.vec2(1.0'f32)
          if previousNodeIndex != -1:
            let n = b.previousFrame.nodes[previousNodeIndex]
            let transformSlot = int(n.transformIndex)
            if transformSlot > 0 and transformSlot <= b.previousFrame.transforms.len:
              previousScale = b.previousFrame.transforms[transformSlot - 1].scale
          let closeScaleAnim = @[
            UiFieldAnimation(
              currentValue: previousScale.x,
              targetValue: 0.0'f32,
              speed: 18.0'f32,
              fieldOffset: UiNodeFieldTransformScaleX,
            ),
            UiFieldAnimation(
              currentValue: previousScale.y,
              targetValue: 0.0'f32,
              speed: 18.0'f32,
              fieldOffset: UiNodeFieldTransformScaleY,
            ),
          ]
          discard b.virtualizeNode(closeScaleAnim)
          discard b.transformPivot(0, 0)
          b.animate:
            discard b.transformScaleAnim(1)
            if b.previousNodeIndex(b.currentNode.id, b.currentNodeIndex) == -1:
              discard b.transformScale(0)
          inBody

      if KeyEscape in input.keysPressed:
        inOpen = false

      if previousNodeIndex != -1 and VirtualTree notin b.previousFrame.nodes[previousNodeIndex].flags:
        if MouseLeft in input.mousePressed and popupIdx >= 0 and not b.wasHovered(popupIdx, includeChildren = true):
          inOpen = false

proc checkbox*(b: var UiBuilder, label: string, value: var bool,
    fillXInVertical = false, labelledBy = UiNodeId(0)): bool =
  ## `labelledBy` names the checkbox after another node (e.g. a table-cell
  ## label) for accessibility when `label` is empty.
  prof("checkbox")
  var boxNodeId = noneNodeId()
  var checkboxNodeIdx = -1
  var previousBoxNodeIndex = -1
  var boxNodeIdx = -1
  var focusActivated = false
  var isFocused = false
  var semanticActivations = 0

  discard b.pushId(label)
  b.layoutHorizontal:
    b.debugName("checkbox")
    discard b.fitX().fitY()
    if b.backendType == UiBackendType.Terminal:
      discard b.gap(1)
    else:
      discard b.gapRelative(6.0'f32 / 18.0'f32)
    discard b.focusable({FocusTabStop, FocusActivatable})
    discard b.semanticRole(SemanticCheckBox)
    checkboxNodeIdx = b.currentNodeIndex
    semanticActivations = b.semanticActivateCount(b.currentNode.id)
    if value:
      discard b.semanticState({SemanticChecked})
    if labelledBy != noneNodeId():
      discard b.semanticLabelledBy(labelledBy)
    isFocused = b.isFocused()

    let parent = b.currentParent
    if fillXInVertical and parent != nil and LayoutVertical in parent.flags:
      discard b.fillX()

    if b.backendType == UiBackendType.Terminal:
      b.node("checkbox-box"):
        b.debugName("checkbox-box")
        discard b.copyTextStyleIndex(UiStyleIndexCheckboxMarkText)
        # The textual mark is decorative; the checked state is reported by
        # the row's semantics.
        discard b.semanticHidden()
        discard b.fitX().fitY()
        discard b.text(if value: "[x]" else: "[ ]")
        boxNodeIdx = b.nodes.high
        boxNodeId = b.currentNode.id
      if label != "":
        b.node("checkbox-label"):
          discard b.copyTextStyleIndex(UiStyleIndexLabelText)
          discard b.fitX().fitY().alignCenter()
          discard b.text(label)
      discard b.focusHighlight()
    else:
      if label != "":
        b.node("checkbox-label"):
          discard b.copyTextStyleIndex(UiStyleIndexLabelText)
          discard b.fitX().fitY().alignCenter()
          discard b.text(label)

      b.node():
        discard b.padding(2.0).fit()
        b.node:
          b.debugName("checkbox-box")
          discard b.styleIndex(UiStyleIndexCheckbox)
          let defaultTextSize = b.themeTextStyle(UiStyleIndexDefaultText)[].fontSize
          discard b.size(defaultTextSize, defaultTextSize)
          discard b.fillBackground()
          if isFocused:
            discard b.copyStyleIndex(UiStyleIndexCheckbox)
            discard b.borderWidth(2.0'f32)
            discard b.borderColor(b.themeStyle(UiStyleIndexAccent)[].borderColor)
          discard b.alignCenter()
          boxNodeIdx = b.nodes.high
          boxNodeId = b.currentNode.id

          b.node("checkbox-mark"):
            discard b.styleIndex(UiStyleIndexCheckboxMark)
            discard b.alignCenter()
            b.animate(b.wasClicked(boxNodeIdx, includeChildren = true)):
              if value:
                discard b.sizeAnim(defaultTextSize - 6, defaultTextSize - 6)
              else:
                discard b.sizeAnim(0, 0)
            discard b.fillBackground()

          if b.wasHovered(boxNodeIdx, includeChildren = true):
            discard b.styleIndex(UiStyleIndexCheckboxHover)
    if b.wasClicked(boxNodeIdx, includeChildren = true):
      b.requestFocus()
    focusActivated = b.wasFocusActivated()
  discard b.popId()

  previousBoxNodeIndex = b.previousNodeIndex(boxNodeId, boxNodeIdx)
  let clicked =
    if previousBoxNodeIndex < 0:
      false
    else:
      b.wasClicked(boxNodeIdx, includeChildren = true)
  let activated = clicked or focusActivated or semanticActivations > 0
  if clicked or focusActivated:
    value = not value
  for _ in 0 ..< semanticActivations:
    value = not value
  when not defined(nuiNoSemantics):
    if checkboxNodeIdx >= 0 and checkboxNodeIdx < b.nodes.len:
      let semantics = b.ensureNodeSemantics(b.nodes[checkboxNodeIdx].addr).addr
      semantics.states.excl {SemanticChecked}
      if value:
        semantics.states.incl SemanticChecked
  activated

proc slider*(b: var UiBuilder, value: var float32, minValue = 0.0'f32,
    maxValue = 1.0'f32, defaultValue = 0.5'f32,
    labelledBy = UiNodeId(0)): bool =
  ## `labelledBy` names the slider after another node for accessibility.
  prof("slider")
  let trackWidth = 160.0'f32
  let trackHeight = if b.backendType == UiBackendType.Terminal: 1.0'f32 else: 18.0'f32
  let lineThickness = if b.backendType == UiBackendType.Terminal: 1.0'f32 else: 4.0'f32
  let handleDiameter = if b.backendType == UiBackendType.Terminal: 1.0'f32 else: 14.0'f32
  let low = min(minValue, maxValue)
  let high = max(minValue, maxValue)
  let span = max(0.0001'f32, high - low)
  value = clamp(value, low, high)
  let initialValue = value

  var trackNodeId = noneNodeId()
  var trackNodeIdx = -1
  var previousTrackIndex = -1
  var normalized = clamp((value - low) / span, 0.0'f32, 1.0'f32)
  let handleCenter = clamp(
    normalized * trackWidth,
    handleDiameter / 2.0'f32,
    max(handleDiameter / 2.0'f32, trackWidth - handleDiameter / 2.0'f32))
  let thumbX = handleCenter - handleDiameter / 2.0'f32
  let fillWidth = thumbX + 2
  let lineY = (trackHeight - lineThickness) / 2.0'f32
  let handleY = (trackHeight - handleDiameter) / 2.0'f32

  discard b.pushId(cast[uint64](value.addr))
  b.layoutHorizontal("slider"):
    discard b.fitX().fitY().gapRelative(6.0'f32 / 18.0'f32)

    b.node("slider-track"):
      discard b.styleIndex(UiStyleIndexSliderTrack)
      discard b.size(trackWidth, trackHeight)

      trackNodeId = b.currentNode.id
      trackNodeIdx = b.stack[^1]
      discard b.focusable({FocusTabStop, FocusDirectionalInput})
      discard b.semanticRole(SemanticSlider)
      discard b.semanticValue(value, low, high)
      if labelledBy != noneNodeId():
        discard b.semanticLabelledBy(labelledBy)
      if b.wasClicked(trackNodeId, includeChildren = true, indexHint = trackNodeIdx):
        b.requestFocus()
      previousTrackIndex = b.previousNodeIndex(trackNodeId, trackNodeIdx)
      let trackHovered = b.wasHovered(trackNodeIdx, includeChildren = true)
      discard b.styleIndex(if trackHovered: UiStyleIndexSliderTrackHover else: UiStyleIndexSliderTrack)
      discard b.focusHighlight()

      b.node("slider-line"):
        discard b.styleIndex(if trackHovered: UiStyleIndexSliderTrackHover else: UiStyleIndexSliderTrack)
        discard b.position(0, lineY)
        discard b.size(trackWidth, lineThickness)
        discard b.cornerRadius(lineThickness / 2.0'f32)
        discard b.fillBackground()

      b.node("slider-fill"):
        discard b.styleIndex(UiStyleIndexSliderFill)
        discard b.position(0, lineY)
        discard b.size(max(0.0'f32, fillWidth), lineThickness)
        discard b.cornerRadius(lineThickness / 2.0'f32)
        discard b.fillBackground()

      b.node("slider-thumb"):
        let handleColor = b.themeStyle(UiStyleIndexSliderHandle)[].fillColor
        discard b.styleIndex(UiStyleIndexSliderHandle)
        discard b.position(thumbX, handleY)
        discard b.size(handleDiameter, handleDiameter)
        discard b.cornerRadius(handleDiameter / 2.0'f32)
        discard b.borderWidth(2.0'f32)
        discard b.borderColor(handleColor)
        discard b.backgroundColor(UiColor(r: 0.0'f32, g: 0.0'f32, b: 0.0'f32, a: 0.0'f32))
        discard b.fillBackground()

    b.node("slider-value"):
      discard b.copyTextStyleIndex(UiStyleIndexSliderText)
      discard b.fitX().fitY()
      discard b.text(fmt2(value))
  discard b.popId()

  let input = b.frameCtx.input
  previousTrackIndex = b.previousNodeIndex(trackNodeId, trackNodeIdx)
  let dragging =
    previousTrackIndex >= 0 and
    MouseLeft in input.mouseDown and
    b.wasHeld(trackNodeIdx, includeChildren = true)
  let clicked =
    previousTrackIndex >= 0 and
    b.wasClicked(trackNodeIdx, includeChildren = true)

  let rightClicked =
    previousTrackIndex >= 0 and
    b.wasRightClicked(trackNodeIdx, includeChildren = true)

  var keyboardChanged = false
  if b.focusedNode == trackNodeId:
    let decrease = KeyLeft in input.keysPressed or KeyDown in input.keysPressed or
      KeyLeft in input.keysRepeated or KeyDown in input.keysRepeated or
      NavLeft in input.navigationPressed or NavDown in input.navigationPressed
    let increase = KeyRight in input.keysPressed or KeyUp in input.keysPressed or
      KeyRight in input.keysRepeated or KeyUp in input.keysRepeated or
      NavRight in input.navigationPressed or NavUp in input.navigationPressed
    if decrease != increase:
      let newValue = clamp(value + (if increase: span / 100.0'f32 else: -span / 100.0'f32), low, high)
      keyboardChanged = abs(newValue - value) > 0.0001'f32
      value = newValue

  if rightClicked and trackNodeIdx >= 0 and trackNodeIdx < b.nodes.len:
    value = defaultValue

  var pointerChanged = false
  if (dragging or clicked) and trackNodeIdx >= 0 and trackNodeIdx < b.nodes.len:
    let track = b.nodes[trackNodeIdx].addr
    let trackPos = b.absoluteNodePosPrev(b.nodes[trackNodeIdx].id, trackNodeIdx)
    let pointerT =
      if track.size.x <= 0.0'f32:
        0.0'f32
      else:
        clamp((input.mouse.x - trackPos.x) / track.size.x, 0.0'f32, 1.0'f32)
    let newValue = low + pointerT * span
    pointerChanged = abs(newValue - value) > 0.0001'f32
    value = newValue
  let semanticChanged = b.applySemanticNumeric(trackNodeId, value, low, high)
  if semanticChanged:
    value != initialValue
  else:
    pointerChanged or keyboardChanged

const dragFloatNegInf: float32 = -Inf.float32
const dragFloatInf: float32 = Inf.float32
const dragFloatHeight*: float32 = 18.0'f32
const dragFloatDefaultWidth*: float32 = 160.0'f32
const dragFloatMultiWidth*: float32 = 64.0'f32

type DragFloatLabelMode* = enum
  ## Per-component label style for the multi-component dragFloat widgets.
  dfNoLabel
  dfXYZW
  dfRGBA
  dfCustom

proc dragFloat*(b: var UiBuilder, value: var float32,
    default: float32,
    minValue: float32 = dragFloatNegInf.float32,
    maxValue: float32 = dragFloatInf.float32,
    trackWidth: float32 = dragFloatDefaultWidth.float32,
    labelledBy = UiNodeId(0)): bool =
  ## `labelledBy` names the control after another node for accessibility.
  prof("dragFloat")
  let trackHeight = if b.backendType == UiBackendType.Terminal: 1.0'f32 else: dragFloatHeight

  let hasMin = minValue != dragFloatNegInf
  let hasMax = maxValue != dragFloatInf
  let low = if hasMin: minValue else: -3.4028235e38'f32
  let high = if hasMax: maxValue else: 3.4028235e38'f32
  let span = max(0.0001'f32, high - low)
  let initialValue = value

  var trackNodeId = noneNodeId()
  var trackNodeIdx = -1
  var previousTrackIndex = -1

  var normalized = 0.0'f32
  if hasMin and hasMax and high > low:
    normalized = clamp((value - low) / (high - low), 0.0'f32, 1.0'f32).float32
  let fillWidth = normalized * trackWidth

  b.node:
    b.debugName("dragfloat-track")
    discard b.styleIndex(UiStyleIndexSliderTrack)
    discard b.size(trackWidth, trackHeight)
    discard b.fillBackground()
    trackNodeId = b.currentNode.id
    trackNodeIdx = b.stack[^1]
    discard b.focusable({FocusTabStop, FocusDirectionalInput})
    discard b.semanticRole(SemanticSpinButton)
    if hasMin and hasMax:
      discard b.semanticValue(value, low, high)
    else:
      discard b.semanticValue(value)
    if labelledBy != noneNodeId():
      discard b.semanticLabelledBy(labelledBy)
    if b.wasClicked(trackNodeId, includeChildren = true, indexHint = trackNodeIdx):
      b.requestFocus()
    previousTrackIndex = b.previousNodeIndex(trackNodeId, trackNodeIdx)
    let trackHovered = b.wasHovered(trackNodeIdx, includeChildren = true)
    discard b.styleIndex(if trackHovered: UiStyleIndexSliderTrackHover else: UiStyleIndexSliderTrack)
    discard b.focusHighlight()

    if hasMin and hasMax:
      b.node("dragfloat-fill"):
        discard b.styleIndex(UiStyleIndexSliderFill)
        discard b.size(max(0.0'f32, fillWidth), trackHeight)
        discard b.fillBackground()

    b.node("dragfloat-text"):
      discard b.copyTextStyleIndex(UiStyleIndexSliderText)
      # Decorative value text; the value is reported by the track semantics.
      discard b.semanticHidden()
      discard b.fitX().fitY().alignCenter().noHover()
      discard b.text(fmt2(value))


  let input = b.frameCtx.input
  previousTrackIndex = b.previousNodeIndex(trackNodeId, trackNodeIdx)
  let dragging =
    previousTrackIndex >= 0 and
    MouseLeft in input.mouseDown and
    b.wasHeld(trackNodeIdx, includeChildren = true)

  let clicked =
    previousTrackIndex >= 0 and
    b.wasClicked(trackNodeIdx, includeChildren = true)

  let dragged =
    previousTrackIndex >= 0 and
    b.wasDragged(trackNodeIdx, includeChildren = true)

  let rightClicked =
    previousTrackIndex >= 0 and
    b.wasRightClicked(trackNodeIdx, includeChildren = true)

  var changed = false
  if b.focusedNode == trackNodeId:
    let decrease = KeyLeft in input.keysPressed or KeyDown in input.keysPressed or
      KeyLeft in input.keysRepeated or KeyDown in input.keysRepeated or
      NavLeft in input.navigationPressed or NavDown in input.navigationPressed
    let increase = KeyRight in input.keysPressed or KeyUp in input.keysPressed or
      KeyRight in input.keysRepeated or KeyUp in input.keysRepeated or
      NavRight in input.navigationPressed or NavUp in input.navigationPressed
    if decrease != increase:
      let step = if hasMin and hasMax: span / 100.0'f32 else: 1.0'f32
      let newValue = clamp(value + (if increase: step else: -step), low, high)
      if abs(newValue - value) > 0.0001'f32:
        value = newValue.float32
        changed = true
  if rightClicked and trackNodeIdx >= 0 and trackNodeIdx < b.nodes.len:
    if value != default:
      value = default
      changed = true

  if (dragging or clicked) and trackNodeIdx >= 0 and trackNodeIdx < b.nodes.len:
    if hasMin and hasMax and high > low:
      if clicked and not dragging and not dragged:
        # click-to-set: map pointer position along the track to the value
        let track = b.nodes[trackNodeIdx].addr
        let trackPos = b.absoluteNodePosPrev(trackNodeId, trackNodeIdx)
        let pointerT =
          if track.size.x <= 0.0'f32:
            0.0'f32
          else:
            clamp((input.mouse.x - trackPos.x) / track.size.x, 0.0'f32, 1.0'f32)
        let newValue = low + pointerT * span
        if abs(newValue - value) > 0.0001'f32:
          value = newValue.float32
          changed = true
      elif dragging:
        let delta = input.mouseDelta.x * (span / 200.0'f32)
        if delta != 0.0'f32:
          value += delta.float32
          if value < low: value = low.float32
          if value > high: value = high.float32
          changed = true
    else:
      if dragging:
        let delta = input.mouseDelta.x * 1.0'f32
        if delta != 0.0'f32:
          value += delta.float32
          if hasMin and value < low: value = low.float32
          if hasMax and value > high: value = high.float32
          changed = true

  let semanticChanged = b.applySemanticNumeric(trackNodeId, value, low, high)
  if semanticChanged:
    changed = value != initialValue
  changed

proc dragFloatLabelStrings(mode: DragFloatLabelMode, n: int, custom: seq[string]): seq[string] =
  result = newSeq[string](n)
  case mode
  of dfNoLabel:
    discard
  of dfXYZW:
    let all = ["X", "Y", "Z", "W"]
    for i in 0 ..< n:
      result[i] = all[i]
  of dfRGBA:
    let all = ["R", "G", "B", "A"]
    for i in 0 ..< n:
      result[i] = all[i]
  of dfCustom:
    for i in 0 ..< n:
      result[i] = if i < custom.len: custom[i] else: ""

proc dragFloatComponent(b: var UiBuilder, value: var float32,
    default: float32,
    minValue: float32,
    maxValue: float32,
    trackWidth: float32,
    labelText: string): bool =
  prof("dragFloatComponent")
  if labelText.len > 0:
    let componentHeight = if b.backendType == UiBackendType.Terminal: 1.0'f32 else: dragFloatHeight
    b.node:
      discard b.size(dragFloatHeight * labelText.len.float32, componentHeight)
      b.node:
        discard b.fitX().fitY().alignCenter().noHover()
        discard b.copyTextStyleIndex(UiStyleIndexSliderText)
        discard b.text(labelText)
  let changed = b.dragFloat(value, default, minValue, maxValue, trackWidth = trackWidth)
  changed

proc dragFloat2*(b: var UiBuilder, v: var Vec2,
    defaults, mins, maxs: array[2, float32],
    labelMode: DragFloatLabelMode = dfXYZW,
    customLabels: seq[string] = @[],
    trackWidth: float32 = dragFloatMultiWidth): bool =
  prof("dragFloat2")
  let labels = dragFloatLabelStrings(labelMode, 2, customLabels)
  var changed = false
  b.layoutHorizontal:
    discard b.fit()
    let c0 = b.dragFloatComponent(v.x, defaults[0], mins[0], maxs[0], trackWidth, labels[0])
    let c1 = b.dragFloatComponent(v.y, defaults[1], mins[1], maxs[1], trackWidth, labels[1])
    changed = c0 or c1
  changed

proc dragFloat2*(b: var UiBuilder, v: var Vec2,
    default: float32,
    minValue: float32 = dragFloatNegInf.float32,
    maxValue: float32 = dragFloatInf.float32,
    labelMode: DragFloatLabelMode = dfXYZW,
    customLabels: seq[string] = @[],
    trackWidth: float32 = dragFloatMultiWidth): bool =
  let defaults = [default.float32, default.float32]
  let mins = [minValue.float32, minValue.float32]
  let maxs = [maxValue.float32, maxValue.float32]
  b.dragFloat2(v, defaults, mins, maxs, labelMode, customLabels, trackWidth)

proc dragFloat3*(b: var UiBuilder, v: var Vec3,
    defaults, mins, maxs: array[3, float32],
    labelMode: DragFloatLabelMode = dfXYZW,
    customLabels: seq[string] = @[],
    trackWidth: float32 = dragFloatMultiWidth): bool =
  prof("dragFloat3")
  let labels = dragFloatLabelStrings(labelMode, 3, customLabels)
  var changed = false
  b.layoutHorizontal:
    discard b.fit()
    let c0 = b.dragFloatComponent(v.x, defaults[0], mins[0], maxs[0], trackWidth, labels[0])
    let c1 = b.dragFloatComponent(v.y, defaults[1], mins[1], maxs[1], trackWidth, labels[1])
    let c2 = b.dragFloatComponent(v.z, defaults[2], mins[2], maxs[2], trackWidth, labels[2])
    changed = c0 or c1 or c2
  changed

proc dragFloat3*(b: var UiBuilder, v: var Vec3,
    default: float32,
    minValue: float32 = dragFloatNegInf.float32,
    maxValue: float32 = dragFloatInf.float32,
    labelMode: DragFloatLabelMode = dfXYZW,
    customLabels: seq[string] = @[],
    trackWidth: float32 = dragFloatMultiWidth): bool =
  let defaults = [default.float32, default.float32, default.float32]
  let mins = [minValue.float32, minValue.float32, minValue.float32]
  let maxs = [maxValue.float32, maxValue.float32, maxValue.float32]
  b.dragFloat3(v, defaults, mins, maxs, labelMode, customLabels, trackWidth)

proc dragFloat4*(b: var UiBuilder, v: var Vec4,
    defaults, mins, maxs: array[4, float32],
    labelMode: DragFloatLabelMode = dfXYZW,
    customLabels: seq[string] = @[],
    trackWidth: float32 = dragFloatMultiWidth): bool =
  prof("dragFloat4")
  let labels = dragFloatLabelStrings(labelMode, 4, customLabels)
  var changed = false
  b.layoutHorizontal:
    discard b.fit()
    let c0 = b.dragFloatComponent(v.x, defaults[0], mins[0], maxs[0], trackWidth, labels[0])
    let c1 = b.dragFloatComponent(v.y, defaults[1], mins[1], maxs[1], trackWidth, labels[1])
    let c2 = b.dragFloatComponent(v.z, defaults[2], mins[2], maxs[2], trackWidth, labels[2])
    let c3 = b.dragFloatComponent(v.w, defaults[3], mins[3], maxs[3], trackWidth, labels[3])
    changed = c0 or c1 or c2 or c3
  changed

proc dragFloat4*(b: var UiBuilder, v: var Vec4,
    default: float32,
    minValue: float32 = dragFloatNegInf.float32,
    maxValue: float32 = dragFloatInf.float32,
    labelMode: DragFloatLabelMode = dfXYZW,
    customLabels: seq[string] = @[],
    trackWidth: float32 = dragFloatMultiWidth): bool =
  let defaults: array[4, float32] = [default.float32, default.float32, default.float32, default.float32]
  let mins: array[4, float32] = [minValue.float32, minValue.float32, minValue.float32, minValue.float32]
  let maxs: array[4, float32] = [maxValue.float32, maxValue.float32, maxValue.float32, maxValue.float32]
  b.dragFloat4(v, defaults, mins, maxs, labelMode, customLabels, trackWidth)

type DropdownStorage = ref object of UiNodeStorageData
  open: bool
  btnAbsPos: Vec2
  btnHeight: float32

proc getOrCreateDropdownStorage(b: var UiBuilder, node: ptr UiNode): DropdownStorage =
  let existing = nodeStorageGet(b, node)
  if existing != nil:
    return cast[DropdownStorage](existing)
  var storage = DropdownStorage()
  nodeStorage(b, node, storage)
  return storage

proc dropdownPopupReposition(b: var UiBuilder, nodeIdx: int, rawData: int) {.nimcall, gcsafe, raises: [].} =
  if rawData == 0:
    return
  let ownerId = UiNodeId(uint64(rawData))
  let ownerIdx = b.currentNodeIndex(ownerId)
  if ownerIdx < 0 or ownerIdx >= b.frame.nodes.len:
    return
  let storage = cast[DropdownStorage](nodeStorageGet(b, b.frame.nodes[ownerIdx].addr))
  if storage == nil:
    return
  if nodeIdx < 0 or nodeIdx >= b.frame.nodes.len:
    return
  let popup = b.frame.nodes[nodeIdx].addr
  let popupW = popup.size.x
  let popupH = popup.size.y

  let overlayIdx = b.currentNodeIndex(b.overlays)
  let overlaySize = if overlayIdx >= 0 and overlayIdx < b.nodes.len:
    b.nodes[overlayIdx].size
  else:
    vecmath.vec2(100000.0'f32, 100000.0'f32)
  var popupX = storage.btnAbsPos.x
  var popupY = storage.btnAbsPos.y + storage.btnHeight + 2.0'f32
  if popupY + popupH > overlaySize.y:
    let aboveY = storage.btnAbsPos.y - 2.0'f32 - popupH
    popupY = if aboveY >= 0: aboveY else: max(0.0'f32, overlaySize.y - popupH)
  if popupY < 0.0'f32:
    popupY = 0.0'f32
  if popupX + popupW > overlaySize.x:
    popupX = max(0.0'f32, overlaySize.x - popupW)
  if popupX < 0.0'f32:
    popupX = 0.0'f32

  popup.pos.x = popupX
  popup.pos.y = popupY

proc dropdown*(b: var UiBuilder, options: openArray[string], selected: var int,
    hint: string = "Select", labelledBy = UiNodeId(0)): bool =
  ## `labelledBy` names the dropdown after another node for accessibility.
  prof("dropdown")
  var changed = false

  b.node:
    b.debugName("dropdown")
    discard b.fitX().fitY()
    let dropdownNode = b.currentNode
    let dropdownId = dropdownNode.id
    let storage = getOrCreateDropdownStorage(b, dropdownNode)

    if options.len > 0:
      selected = clamp(selected, 0, options.len - 1)
    let selectedLabel =
      if options.len > 0 and selected >= 0 and selected < options.len:
        options[selected]
      else:
        hint

    var btnIdx = -1
    var btnId = noneNodeId()
    discard b.pushId("dropdown-toggle")
    b.node("dropdown-button"):
      btnIdx = b.stack[^1]
      btnId = b.currentNode.id
      discard b.fitX().fitY()
        .paddingRelative(4.0'f32 / 18.0'f32)
        .gapRelative(6.0'f32 / 18.0'f32)
      discard b.copyStyleIndex(UiStyleIndexButton)
      discard b.fillBackground().noChildHover()
      discard b.semanticRole(SemanticComboBox)
      discard b.semanticValueText(selectedLabel)
      discard b.semanticState(
        if storage.open: {SemanticExpanded} else: {SemanticCollapsed})
      if labelledBy != noneNodeId():
        discard b.semanticLabelledBy(labelledBy)

      b.layoutHorizontal("dropdown-button-row"):
        # Decorative; the selected entry is reported as the combo box value.
        discard b.semanticHidden()
        discard b.fit().gapRelative(6.0'f32 / 18.0'f32)
        b.node("dropdown-button-label"):
          discard b.fit()
          discard b.copyTextStyleIndex(UiStyleIndexButtonText)
          discard b.text(selectedLabel)
        b.node("dropdown-button-arrow"):
          discard b.fitX().fitY().alignCenter()
          discard b.copyTextStyleIndex(UiStyleIndexButtonText)
          discard b.text(if storage.open: "^" else: "v")
    discard b.popId()

    if b.previousOutput.clickedId == btnId:
      storage.open = not storage.open
    discard b.applySemanticExpanded(btnId, storage.open, activate = true)

    if storage.open and btnIdx >= 0 and btnIdx < b.nodes.len:
      let btnAbsPos = b.absoluteNodePosPrev(btnId, btnIdx)
      let btnNode = b.nodes[btnIdx].addr
      let input = b.frameCtx.input
      var popupIdx = -1

      storage.btnAbsPos = btnAbsPos
      storage.btnHeight = btnNode.size.y

      b.withParent(b.overlays):
        b.node("dropdown-popup"):
          popupIdx = b.stack[^1]
          discard b.deferPostProcess()
          discard b.deferBuild(dropdownPopupReposition, cast[int](dropdownId))
          discard b.position(btnAbsPos.x, btnAbsPos.y + btnNode.size.y + 2.0'f32)
          discard b.layout(LayoutVertical)
          discard b.minWidth(btnNode.size.x)
          discard b.fitX().fitY()
          discard b.styleIndex(UiStyleIndexMenu)
          discard b.semanticRole(SemanticListBox)
          if b.backendType == UiBackendType.Terminal:
            let borderWidths = b.currentNodeStyle()[].resolvedBorderWidths
            if borderWidths.left > 0.0'f32 or borderWidths.top > 0.0'f32 or
                borderWidths.right > 0.0'f32 or borderWidths.bottom > 0.0'f32:
              discard b.padding(1)
          discard b.fillBackground()

          var optionNodeIndices: seq[int] = @[]
          for i in 0 ..< options.len:
            let optIdx = i
            discard b.pushId(i.uint64)
            b.layoutVertical("dropdown-option"):
              let optionNodeIdx = b.currentNodeIndex
              optionNodeIndices.add(optionNodeIdx)
              discard b.copyStyleIndex(UiStyleIndexMenuItem)
              discard b.semanticRole(SemanticListItem)
              discard b.semanticActions({SemanticSelect, SemanticActivate})
              if optIdx == selected:
                discard b.semanticState({SemanticSelected})
              if b.backendType == UiBackendType.Terminal:
                discard b.padding(0)
              discard b.fitX().fitY().fillX()
              discard b.text(options[i])
              let wasHovered = b.wasHovered(b.stack[^1], includeChildren = true)
              discard b.fillBackground()
              discard b.backgroundColor(if wasHovered:
                b.themeStyle(UiStyleIndexMenuItemHover)[].fillColor
              else:
                b.themeStyle(UiStyleIndexMenuItem)[].fillColor)
              if wasHovered:
                b.ensureNodeText(b.currentNode).textColor = b.themeTextStyle(UiStyleIndexMenuItemHoverText)[].textColor
              else:
                b.ensureNodeText(b.currentNode).textColor = b.themeTextStyle(UiStyleIndexMenuItemText)[].textColor
              var request = default(UiSemanticRequest)
              var wasSelected = false
              while b.takeSemanticRequest(b.currentNode.id,
                  {SemanticSelect, SemanticActivate}, request):
                wasSelected = true
              if b.wasClicked(includeChildren = true) or wasSelected:
                if selected != optIdx:
                  selected = optIdx
                  changed = true
                storage.open = false
            discard b.popId()

          when not defined(nuiNoSemantics):
            for i in 0 ..< optionNodeIndices.len:
              if optionNodeIndices[i] >= 0 and optionNodeIndices[i] < b.nodes.len:
                let semantics = b.ensureNodeSemantics(b.nodes[optionNodeIndices[i]].addr).addr
                semantics.states.excl {SemanticSelected}
                if i == selected:
                  semantics.states.incl SemanticSelected

      if KeyEscape in input.keysPressed:
        storage.open = false

      if MouseLeft in input.mousePressed:
        let popupHovered = popupIdx >= 0 and b.wasHovered(popupIdx, includeChildren = true)
        let btnHovered = b.wasHovered(btnIdx, includeChildren = true)
        if not popupHovered and not btnHovered:
          storage.open = false

    discard b.applySemanticExpanded(btnId, storage.open, activate = true)
    when not defined(nuiNoSemantics):
      if btnIdx >= 0 and btnIdx < b.nodes.len:
        let semantics = b.ensureNodeSemantics(b.nodes[btnIdx].addr).addr
        let selectedLabel =
          if options.len > 0 and selected >= 0 and selected < options.len:
            options[selected]
          else:
            hint
        semantics.valueText = selectedLabel.uiString

  changed

type ScrollStorage = ref object of UiNodeStorageData
  scrollOffset: float
  scrollVelocity: float
  scrollRemaining: float

proc cancelScrollAnimation(storage: ScrollStorage) =
  storage.scrollVelocity = 0.0
  storage.scrollRemaining = 0.0

proc animateScroll(storage: ScrollStorage, frameTime: float32) =
  const frequency = 40.0
  let decay = exp(-frequency * frameTime.float)
  let transition = frequency * storage.scrollRemaining - storage.scrollVelocity
  let remaining =
    (storage.scrollRemaining + transition * frameTime.float) * decay
  storage.scrollVelocity =
    (storage.scrollVelocity + frequency * transition * frameTime.float) * decay
  storage.scrollOffset += storage.scrollRemaining - remaining
  storage.scrollRemaining = remaining
  if abs(remaining) < 0.01 and abs(storage.scrollVelocity) < 0.5:
    storage.scrollOffset += remaining
    storage.cancelScrollAnimation()

proc scrollBoxDeferred(b: var UiBuilder, nodeIdx: int, rawData: int) =
  prof("scrollBoxDeferred")
  if rawData == 0:
    return

  let scrollOffset = cast[ptr float](rawData)
  let storage = cast[ScrollStorage](nodeStorageGet(b, b.nodes[nodeIdx].addr))
  assert storage != nil

  let scrollSpeed =
    if b.backendType == UiBackendType.Terminal: 1.0'f32 else: 28.0'f32
  let scrollbarWidth =
    if b.backendType == UiBackendType.Terminal: 1.0'f32 else: 10.0'f32
  let thumbMinHeight =
    if b.backendType == UiBackendType.Terminal: 1.0'f32 else: 24.0'f32
  let thumbInset =
    if b.backendType == UiBackendType.Terminal: 0.0'f32 else: 1.0'f32
  var viewportIdx = -1
  var contentIdx = -1
  var trackIdx = -1
  var thumbIdx = -1

  viewportIdx = nodeIdx
  contentIdx = b.firstChildIndex(viewportIdx)

  if viewportIdx >= 0 and contentIdx >= 0 and
      viewportIdx < b.nodes.len and contentIdx < b.nodes.len:
    let viewportNode = b.nodes[viewportIdx].addr
    let contentNode = b.nodes[contentIdx].addr
    let viewportHeight = max(0.0'f32, viewportNode.size.y)
    let contentHeight = max(contentNode.size.y, contentNode.contentExtent.y)
    let scrollRange = max(0.0'f32, contentHeight - viewportHeight)

    if scrollRange > 0.0'f32:
      let viewportHovered = b.previousOutput.scrolledId == b.nodes[nodeIdx].id
      let dragScroll = b.middleDragScroll.y
      if viewportHovered:
        let wheelY = b.frameCtx.input.wheel.y
        if abs(wheelY) > 0.0001'f32:
          let wheelDelta = (wheelY * scrollSpeed).float
          if b.backendType == UiBackendType.Terminal:
            scrollOffset[] += wheelDelta
            storage.cancelScrollAnimation()
          else:
            if wheelDelta * storage.scrollRemaining < 0.0:
              storage.cancelScrollAnimation()
            storage.scrollRemaining += wheelDelta
        if dragScroll != 0.0'f32:
          scrollOffset[] -= dragScroll.float
          storage.cancelScrollAnimation()

    let minOffset = -scrollRange
    if scrollRange <= 0.0'f32:
      scrollOffset[] = 0.0
      storage.cancelScrollAnimation()
    else:
      let boundedOffset =
        if b.backendType == UiBackendType.Terminal: scrollOffset[].floor
        else: scrollOffset[]
      scrollOffset[] = clamp(boundedOffset, minOffset.float, 0.0)
      let targetOffset = clamp(
        scrollOffset[] + storage.scrollRemaining, minOffset.float, 0.0)
      storage.scrollRemaining = targetOffset - scrollOffset[]
      if b.backendType != UiBackendType.Terminal:
        storage.animateScroll(max(0.0'f32, b.frameCtx.animationTick))
      if storage.scrollRemaining != 0.0 or storage.scrollVelocity != 0.0:
        b.anythingAnimating = true
      scrollOffset[] = clamp(scrollOffset[], minOffset.float, 0.0)
    contentNode.pos.y = scrollOffset[].float32

    if scrollRange > 0.0'f32 and viewportHeight > 0.0'f32:
      let trackX = max(0.0'f32, viewportNode.size.x - scrollbarWidth)
      let thumbHeight = max(thumbMinHeight, viewportHeight * (viewportHeight / contentHeight))
      let travel = max(0.0'f32, viewportHeight - thumbHeight)
      let normalized = clamp((-scrollOffset[].float32) / scrollRange, 0.0'f32, 1.0'f32)
      let thumbY = travel * normalized

      b.node("scrollbar-track"):
        trackIdx = b.stack[^1]
        discard b.styleIndex(UiStyleIndexScrollBar)
        discard b.position(trackX, 0)
        discard b.size(scrollbarWidth, viewportHeight)
        discard b.fillBackground()

        b.node("scrollbar-thumb"):
          thumbIdx = b.stack[^1]
          discard b.styleIndex(if b.wasHovered(thumbIdx, includeChildren = true): UiStyleIndexScrollBarHandleHover else: UiStyleIndexScrollBarHandle)
          discard b.position(thumbInset, thumbY)
          discard b.size(scrollbarWidth - thumbInset * 2.0'f32, thumbHeight)
          discard b.fillBackground()

      let draggingThumb =
        thumbIdx >= 0 and
        MouseLeft in b.frameCtx.input.mouseDown and
        b.wasHeld(thumbIdx, includeChildren = true)
      let clickedTrack =
        trackIdx >= 0 and
        b.wasHeld(trackIdx, includeChildren = true)

      if draggingThumb or clickedTrack:
        storage.cancelScrollAnimation()
        let viewportId = b.nodes[viewportIdx].id
        let viewportPos = b.absoluteNodePosPrev(viewportId, viewportIdx)
        let pointerNorm =
          if travel <= 0.0'f32:
            0.0'f32
          else:
            clamp((b.frameCtx.input.mouse.y - viewportPos.y - thumbHeight * 0.5'f32) / travel, 0.0'f32, 1.0'f32)
        scrollOffset[] = (-pointerNorm * scrollRange).float.floor
        contentNode.pos.y = scrollOffset[].float32

proc getOrCreateScrollStorage(b: var UiBuilder, node: ptr UiNode): ScrollStorage =
  let existing = nodeStorageGet(b, node)
  if existing != nil:
    return cast[ScrollStorage](existing)
  var storage = ScrollStorage()
  nodeStorage(b, node, storage)
  return storage

template scrollBox*(b: var UiBuilder, body: untyped): untyped =
  block:
    prof("scrollBox")
    var viewportIdx = -1
    var contentIdx = -1

    b.node("scroll-box"):
      viewportIdx = b.previousNodeIndex(b.currentNode.id)
      if b.backendType == UiBackendType.Terminal:
        discard b.padding(0)
      discard b.sizeToParent()
      discard b.maskChildren()
      b.currentNode.flags.incl Scrollable
      let storage = b.getOrCreateScrollStorage(b.currentNode)

      b.node("scroll-content"):
        contentIdx = b.stack[^1]
        if b.backendType == UiBackendType.Terminal:
          discard b.padding(0)
        discard b.position(0, storage.scrollOffset.float32)
        body

      discard b.deferBuild(scrollBoxDeferred, cast[int](storage.scrollOffset.addr))

type
  TableColumnWidthKind* = enum
    TableColumnFixed
    TableColumnFit
    TableColumnFill
    TableColumnProportional

  TableColumn* = object
    kind*: TableColumnWidthKind
    fixedWidth*: float32
    proportional*: float32

  UiTableLayout* = object
    columnGap*: float32
    rowGap*: float32
    columnCount*: int
    columns*: ptr UncheckedArray[TableColumn]

proc tableColumnFixed*(width: float32): TableColumn =
  TableColumn(kind: TableColumnFixed, fixedWidth: width)

proc tableColumnFit*(): TableColumn =
  TableColumn(kind: TableColumnFit)

proc tableColumnFill*(): TableColumn =
  TableColumn(kind: TableColumnFill)

proc tableColumnProportional*(weight: float32): TableColumn =
  TableColumn(kind: TableColumnProportional, proportional: weight)

proc tableColumnsFill*(count: int): seq[TableColumn] =
  result = newSeq[TableColumn](count)
  for i in 0 ..< count:
    result[i] = tableColumnFill()

proc tableCustomLayout(b: var UiBuilder, nodeIdx: int, userData: int) {.raises: [].} =
  prof("tableCustomLayout")
  if userData == 0:
    return
  let data = cast[ptr UiTableLayout](userData)
  let cols = max(1, data.columnCount)
  let colGap = max(0.0'f32, data.columnGap)
  let rowGap = max(0.0'f32, data.rowGap)

  let n = b.frame.nodes[nodeIdx].addr
  let nodeStyle = b.nodeStyle(n)
  let contentW = max(0.0'f32, n.size.x - nodeStyle.paddingX * 2)
  let totalColGap = colGap * max(0, cols - 1).float32

  let childCount = b.childCount(nodeIdx)
  if childCount == 0:
    return
  let rowCount = (childCount + cols - 1) div cols

  var colWidths = b.frame.arena[].allocArray(cols, float32)
  var colWeights = b.frame.arena[].allocArray(cols, float32)
  var anyFit = false
  for c in 0 ..< cols:
    let col = data.columns[c]
    case col.kind
    of TableColumnFixed:
      colWidths[c] = max(0.0'f32, col.fixedWidth.round())
      colWeights[c] = 0.0'f32
    of TableColumnFit:
      colWidths[c] = 0.0'f32
      colWeights[c] = 0.0'f32
      anyFit = true
    of TableColumnFill:
      colWidths[c] = 0.0'f32
      colWeights[c] = 1.0'f32
    of TableColumnProportional:
      let w = max(0.0001'f32, col.proportional)
      colWidths[c] = 0.0'f32
      colWeights[c] = w

  # Resolve size-to-content column widths from the children's natural widths,
  # which were already measured during the normal size-to-content passes.
  if anyFit:
    var i = 0
    for childIdx in b.children(nodeIdx):
      let child = b.frame.nodes[childIdx].addr
      let c = i mod cols
      if colWeights[c] == 0.0'f32 and data.columns[c].kind == TableColumnFit:
        colWidths[c] = max(colWidths[c], child.size.x).round()
      inc i

  var usedByBase = 0.0'f32
  var totalWeight = 0.0'f32
  for c in 0 ..< cols:
    if colWeights[c] == 0.0'f32:
      usedByBase += colWidths[c]
    else:
      totalWeight += colWeights[c]

  let freeSpace = contentW - totalColGap - usedByBase
  if totalWeight > 0.0'f32 and freeSpace > 0.0'f32:
    for c in 0 ..< cols:
      if colWeights[c] > 0.0'f32:
        colWidths[c] = max(0.0'f32, freeSpace * (colWeights[c] / totalWeight)).round()

  let layoutCheckpoint = b.frame.arena[].checkpoint()
  var rowHeights = b.frame.arena[].allocArray(rowCount, float32)
  for r in 0 ..< rowCount:
    rowHeights[r] = 0.0'f32

  var i = 0
  for childIdx in b.children(nodeIdx):
    let child = b.frame.nodes[childIdx].addr
    let col = i mod cols
    let row = i div cols
    child.size.x = colWidths[col]
    child.flags.incl {SizeXKnown, SizeDirty}
    rowHeights[row] = max(rowHeights[row], child.size.y)
    inc i

  var rowStartY = b.frame.arena[].allocArray(rowCount, float32)
  rowStartY[0] = 0.0'f32
  for row in 1 ..< rowCount:
    rowStartY[row] = rowStartY[row - 1] + rowHeights[row - 1] + rowGap

  i = 0
  for childIdx in b.children(nodeIdx):
    let child = b.frame.nodes[childIdx].addr
    let col = i mod cols
    let row = i div cols
    child.pos.x = 0.0'f32
    for c in 0 ..< col:
      child.pos.x += colWidths[c] + colGap
    child.pos.y = rowStartY[row]
    inc i

  let totalH = rowStartY[rowCount - 1] + rowHeights[rowCount - 1]
  n.contentExtent.y = totalH
  if FitY in n.flags:
    n.size.y = max(0.0'f32, totalH + nodeStyle.paddingY * 2)

  b.frame.arena[].restoreCheckpoint(layoutCheckpoint)

template tableLayout*(b: var UiBuilder, inColumns: openArray[TableColumn], inColumnGap, inRowGap: float32, body: untyped): untyped =
  block:
    prof("tableLayout")
    var colArr = b.frame.arena[].allocArray(inColumns.len, TableColumn)
    for ci in 0 ..< inColumns.len:
      colArr[ci] = inColumns[ci]
    var tableDataArr = b.frame.arena[].allocArray(1, UiTableLayout)
    tableDataArr[0] = UiTableLayout(
      columnGap: (if b.backendType == UiBackendType.Terminal: 1.0'f32 else: inColumnGap),
      rowGap: (if b.backendType == UiBackendType.Terminal: 0.0'f32 else: inRowGap),
      columnCount: inColumns.len,
      columns: colArr.data())
    b.node:
      discard b.customLayout(tableCustomLayout, cast[int](tableDataArr.data()))
      body

type UiVirtualListData* = object
  itemCount*: int
  itemHeight*: float32
  scrollOffsetY*: float32
  buildItem*: UiVirtualListItemProc
  buildItemUserData*: int

proc virtualListDeferredBuild(b: var UiBuilder, nodeIdx: int, rawData: int) {.gcsafe, raises: [].} =
  prof("virtualListDeferredBuild")
  if rawData == 0:
    return
  let data = cast[ptr UiVirtualListData](rawData)
  if data.itemCount <= 0 or data.buildItem == nil:
    return

  let n = b.frame.nodes[nodeIdx].addr
  let nodeStyle = b.nodeStyle(n)
  let contentH = max(0.0'f32, n.size.y - nodeStyle.paddingY * 2)

  let itemH = max(1.0'f32, data.itemHeight)
  let scrollY = max(0.0'f32, data.scrollOffsetY)

  let firstVisible = int(scrollY / itemH)
  let lastVisible = min(data.itemCount - 1, firstVisible + int(contentH / itemH) + 2)

  for i in firstVisible .. lastVisible:
    let itemY = i.float32 * itemH - scrollY
    b.node(i.uint64):
      discard b.position(0.0'f32, itemY).fillX().height(itemH)
      data.buildItem(b, i, data.buildItemUserData)

proc virtualList*(b: var UiBuilder,
    scrollOffset: var float,
    inItemCount: int,
    inItemHeight: float32,
    inBuildItem: UiVirtualListItemProc,
    inItemUserData: int = 0) =
  block:
    prof("virtualList")
    let vListScrollSpeed =
      if b.backendType == UiBackendType.Terminal: 1.0'f32 else: 40.0'f32
    let vListScrollbarW =
      if b.backendType == UiBackendType.Terminal: 1.0'f32 else: 10.0'f32
    let vListThumbMinH =
      if b.backendType == UiBackendType.Terminal: 1.0'f32 else: 20.0'f32
    let vListThumbInset =
      if b.backendType == UiBackendType.Terminal: 0.0'f32 else: 1.0'f32
    let vListTotalH = inItemCount.float32 * inItemHeight

    var vlDataArr = b.frame.arena[].allocEmptyArray(1, UiVirtualListData)
    vlDataArr.add(UiVirtualListData())
    let vlRaw = vlDataArr.data()
    vlRaw[0].itemCount = inItemCount
    vlRaw[0].itemHeight = inItemHeight
    vlRaw[0].buildItem = inBuildItem
    vlRaw[0].buildItemUserData = inItemUserData

    b.node("virtual-list"):
      discard b.fillX().sizeToParentY()

      var vlViewportIdx = -1

      b.node("virtual-list-viewport"):
        vlViewportIdx = b.stack[^1]
        discard b.anchorsX(0, 1).offsetsX(0, -vListScrollbarW).finishAnchors().fillY()
        discard b.maskChildren()
        b.currentNode.flags.incl Scrollable

        let input = b.frameCtx.input
        let dragScroll = b.middleDragScroll.y
        if b.previousOutput.scrolledId == b.currentNode.id and (abs(b.frameCtx.input.wheel.y) > 0.0001'f32 or dragScroll != 0.0'f32):
          scrollOffset -= (input.wheel.y * vListScrollSpeed - dragScroll).float

        let vlViewportH = max(1.0'f32, b.frame.nodes[vlViewportIdx].size.y)
        let vlMaxScroll = max(0.0'f32, vListTotalH - vlViewportH)
        scrollOffset = clamp(scrollOffset, 0.0, vlMaxScroll.float)

        vlRaw[0].scrollOffsetY = scrollOffset.float32

        discard b.deferBuild(virtualListDeferredBuild, cast[int](vlRaw))

      b.node("virtual-list-scrollbar"):
        let vlTrackIdx = b.stack[^1]
        var vlThumbIdx = -1
        var vlSbTravel = 0.0'f32
        var vlSbRange = 0.0'f32
        var vlSbThumbH = vListThumbMinH

        discard b.anchorsX(1, 1).offsetsX(-vListScrollbarW, 0).finishAnchors().fillY()
        discard b.styleIndex(UiStyleIndexScrollBar)
        discard b.fillBackground()

        if vlViewportIdx >= 0 and vlViewportIdx < b.nodes.len:
          let vlVH = max(1.0'f32, b.nodes[vlViewportIdx].size.y)
          if vListTotalH > vlVH:
            vlSbRange = max(1.0'f32, vListTotalH - vlVH)
            let thumbRatio = vlVH / vListTotalH
            vlSbThumbH = max(vListThumbMinH, thumbRatio * vlVH)
            vlSbTravel = max(0.0'f32, vlVH - vlSbThumbH)
            let thumbY = scrollOffset.float32 / vlSbRange * vlSbTravel
            b.node("virtual-list-scrollbar-thumb"):
              vlThumbIdx = b.stack[^1]
              discard b.styleIndex(if b.wasHovered(vlThumbIdx, includeChildren = true): UiStyleIndexScrollBarHandleHover else: UiStyleIndexScrollBarHandle)
              discard b.position(vListThumbInset, max(0.0'f32, thumbY))
              discard b.size(vListScrollbarW - vListThumbInset * 2.0'f32, vlSbThumbH)
              discard b.fillBackground()

        let sbInput = b.frameCtx.input
        let draggingThumb = vlThumbIdx >= 0 and MouseLeft in sbInput.mouseDown and b.wasHeld(vlThumbIdx, includeChildren = true)
        let clickedTrack = b.wasHeld(vlTrackIdx, includeChildren = true)

        if (draggingThumb or clickedTrack) and vlSbTravel > 0.0'f32:
          let vlTrackId = b.nodes[vlTrackIdx].id
          let sbAbsPos = b.absoluteNodePosPrev(vlTrackId, vlTrackIdx)
          let pointerNorm = clamp(
            (sbInput.mouse.y - sbAbsPos.y - vlSbThumbH * 0.5'f32) / vlSbTravel,
            0.0'f32, 1.0'f32)
          scrollOffset = (pointerNorm * vlSbRange).float
          vlRaw[0].scrollOffsetY = scrollOffset.float32
