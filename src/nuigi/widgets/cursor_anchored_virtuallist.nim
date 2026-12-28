## Variable-height virtual list anchored to a position in a bidirectional source.
## Counts are estimates for the scrollbar; traversal determines the actual bounds.

import std/[algorithm, math]
import nuigi
import nuigi/widgets/dynamic_virtuallist

include nuigi/util/compat2

when defined(nimony):
  import std/assertions

{.push gcsafe, raises: [].}

type
  UiListCursor* = ref object of RootRef
  UiCursorListItemProc* = proc(b: var UiBuilder, cursor: UiListCursor,
    userData: int) {.nimcall, gcsafe, raises: [].}
  UiCursorListPosition* = object
    cursor*: UiListCursor
    pixelOffset*: float32
  UiCursorAnchoredListStorage* = ref object of UiVariableListStorage
    position: UiCursorListPosition
    pendingDelta: float32
    pendingEnd: bool
    normalizePosition: bool
    scrollVelocity, scrollRemaining: float32
    buildItem: UiCursorListItemProc
    userData: int
    renderedRows: seq[tuple[key: uint64, top, height: float32]]
    fitOverflow: bool
    synchronized: bool
    peers: seq[tuple[storage: UiCursorAnchoredListStorage, viewportIndex: int]]

method clone*(cursor: UiListCursor): UiListCursor {.base.} =
  ## Return an independent cursor at the same item.
  raiseAssert "UiListCursor.clone must be implemented"

method key*(cursor: UiListCursor): uint64 {.base.} =
  ## Stable, unique row identity, including across collection edits.
  raiseAssert "UiListCursor.key must be implemented"

method moveNext*(cursor: UiListCursor): bool {.base.} =
  ## On failure, leave the cursor at the last item.
  raiseAssert "UiListCursor.moveNext must be implemented"

method movePrev*(cursor: UiListCursor): bool {.base.} =
  ## On failure, leave the cursor at the first item.
  raiseAssert "UiListCursor.movePrev must be implemented"

method resolve*(cursor: UiListCursor): bool {.base.} =
  ## Refresh this position after source edits. False means its item was removed.
  raiseAssert "UiListCursor.resolve must be implemented"

method estimateBefore*(cursor: UiListCursor): int {.base.} =
  ## Estimated number of items strictly before this one.
  raiseAssert "UiListCursor.estimateBefore must be implemented"

method estimateAfter*(cursor: UiListCursor): int {.base.} =
  ## Estimated number of items strictly after this one.
  raiseAssert "UiListCursor.estimateAfter must be implemented"

method canSeek*(cursor: UiListCursor): bool {.base.} =
  ## If true, seekFraction must succeed for fractions in 0..1.
  false

method seekFraction*(cursor: UiListCursor, fraction: float32): bool {.base.} =
  ## Seek approximately through the source; failure must not move the cursor.
  false

method seekEnd*(cursor: UiListCursor): bool {.base.} =
  ## Seek to the actual last item; failure must not move the cursor.
  false

proc getOrCreateCursorAnchoredListStorage(b: var UiBuilder,
    node: ptr UiNode): UiCursorAnchoredListStorage =
  let existing = b.nodeStorageGet(node)
  if existing != nil:
    assert existing of UiCursorAnchoredListStorage
    return cast[UiCursorAnchoredListStorage](existing)
  result = UiCursorAnchoredListStorage(scrollFrequency: 40.0'f32,
    scrollSpeed: (if b.backendType == UiBackendType.Terminal: 2.0'f32 else: 80.0'f32),
    scrollbarTrackIndex: -1, scrollbarThumbIndex: -1,
    horizontalScrollbarTrackIndex: -1, horizontalScrollbarThumbIndex: -1)
  b.nodeStorage(node, result)

proc getViewportPosition*(storage: UiCursorAnchoredListStorage): UiCursorListPosition =
  result = UiCursorListPosition(cursor: nil, pixelOffset: storage.position.pixelOffset)
  let cursor = storage.position.cursor
  if cursor != nil:
    result.cursor = cursor.clone()

proc setViewportPosition*(storage: UiCursorAnchoredListStorage,
    cursor: UiListCursor, pixelOffset: float32) =
  ## Replacing the anchor preserves pending wheel distance and invalidates the geometry
  ## of the rows built for the previous anchor.
  storage.position.cursor = if cursor == nil: nil else: cursor.clone()
  storage.position.pixelOffset = pixelOffset
  storage.renderedRows.setLen(0)

proc cancelAnimation(storage: UiCursorAnchoredListStorage) =
  storage.scrollVelocity = 0
  storage.scrollRemaining = 0

proc scrollByY*(storage: UiCursorAnchoredListStorage, delta: float32) =
  storage.pendingDelta += delta
  storage.pendingEnd = false
  storage.normalizePosition = storage.normalizePosition or delta != 0
  storage.cancelAnimation()

proc scrollToCursor*(storage: UiCursorAnchoredListStorage, cursor: UiListCursor,
    pixelOffset: float32 = 0): bool =
  if cursor == nil:
    return false
  let target = cursor.clone()
  if not target.resolve():
    return false
  storage.setViewportPosition(target, pixelOffset)
  storage.normalizePosition = true
  storage.pendingDelta = 0
  storage.pendingEnd = false
  storage.cancelAnimation()
  true

proc scrollToEnd*(storage: UiCursorAnchoredListStorage): bool =
  ## Request bottom alignment; returns false if the cursor cannot seek to the end.
  let cursor = storage.position.cursor
  if cursor == nil:
    return false
  let target = cursor.clone()
  if not target.seekEnd():
    return false
  storage.setViewportPosition(target, 0)
  storage.pendingEnd = true
  storage.pendingDelta = 0
  storage.normalizePosition = true
  storage.cancelAnimation()
  true

proc visibleItemKeys*(storage: UiCursorAnchoredListStorage): seq[uint64] =
  result = @[]
  for i in 0..<storage.renderedRows.len:
    let row = storage.renderedRows[i]
    if row.height > 0 and row.top + row.height > 0 and row.top < storage.viewportHeight:
      result.add row.key

proc itemViewportTop*(storage: UiCursorAnchoredListStorage, key: uint64,
    top: var float32): bool =
  ## Returns the last built geometry, including rows just outside the viewport.
  for i in 0..<storage.renderedRows.len:
    let row = storage.renderedRows[i]
    if row.key == key:
      top = row.top
      return true
  false

proc itemViewportHeight*(storage: UiCursorAnchoredListStorage, key: uint64,
    height: var float32): bool =
  ## Returns the last built height, including rows just outside the viewport.
  for i in 0..<storage.renderedRows.len:
    let row = storage.renderedRows[i]
    if row.key == key:
      height = row.height
      return true
  false

proc animateScroll(storage: UiCursorAnchoredListStorage, frameTime: float32) =
  let decay = exp(-storage.scrollFrequency * frameTime)
  let transition = storage.scrollFrequency * storage.scrollRemaining - storage.scrollVelocity
  let remaining = (storage.scrollRemaining + transition * frameTime) * decay
  storage.scrollVelocity =
    (storage.scrollVelocity + storage.scrollFrequency * transition * frameTime) * decay
  storage.pendingDelta += storage.scrollRemaining - remaining
  storage.normalizePosition = storage.normalizePosition or storage.scrollRemaining != remaining
  storage.scrollRemaining = remaining
  if abs(remaining) < 0.01'f32 and abs(storage.scrollVelocity) < 0.5'f32:
    storage.pendingDelta += remaining
    storage.cancelAnimation()

proc copyPosition(source, target: UiCursorAnchoredListStorage) =
  target.position = source.getViewportPosition()
  target.normalizePosition = source.normalizePosition
  target.pendingDelta = source.pendingDelta
  target.pendingEnd = source.pendingEnd
  target.scrollVelocity = source.scrollVelocity
  target.scrollRemaining = source.scrollRemaining
  target.scrollOffsetX = source.scrollOffsetX
  target.fitOverflow = source.fitOverflow

proc estimatedGeometry(storage: UiCursorAnchoredListStorage): tuple[total, offset: float32] =
  result = (0.0'f32, 0.0'f32)
  let cursor = storage.position.cursor
  if cursor == nil:
    return (0.0'f32, 0.0'f32)
  let before = max(0, cursor.estimateBefore()).float32
  let after = max(0, cursor.estimateAfter()).float32
  result.total = (before + 1.0'f32 + after) * storage.heightHint
  if storage.fitOverflow:
    result.total = max(result.total, storage.viewportHeight + storage.heightHint)
  result.offset = before * storage.heightHint - storage.position.pixelOffset

proc updateScrollbar(b: var UiBuilder, viewportIndex: int,
    storage: UiCursorAnchoredListStorage) =
  let geometry = storage.estimatedGeometry()
  let padding = b.nodeStyle(b.nodes[viewportIndex].addr).paddingY * 2
  let range = max(0.0'f32, geometry.total - storage.viewportHeight)
  if storage.scrollbarTrackIndex >= 0:
    let track = b.nodes[storage.scrollbarTrackIndex].addr
    track.size.y = storage.viewportHeight + padding
    b.ensureNodeAnchor(track).bottomRightOffset.y =
      -b.horizontalScrollbarHeight(storage, storage.viewportWidth)
  if storage.scrollbarThumbIndex >= 0:
    let thumb = b.nodes[storage.scrollbarThumbIndex].addr
    let minHeight = if b.backendType == UiBackendType.Terminal: 1.0'f32 else: 20.0'f32
    thumb.size.y = if range > 0:
        min(storage.viewportHeight, max(minHeight,
          storage.viewportHeight * storage.viewportHeight / max(1.0'f32, geometry.total)))
      else: 0.0'f32
    thumb.pos.y = if range > 0:
        clamp(geometry.offset / range, 0.0'f32, 1.0'f32) *
          max(0.0'f32, storage.viewportHeight - thumb.size.y)
      else: 0.0'f32

type CursorRow = object
  cursor: UiListCursor
  key: uint64
  nodeIndex: int
  top, height: float32
  peerNodes: seq[int]

proc ensureRow(b: var UiBuilder, storage: UiCursorAnchoredListStorage,
    rows: var seq[CursorRow], viewportIndex: int, cursor: UiListCursor,
    top: float32): int =
  let key = cursor.key()
  for i in 0..<rows.len:
    if rows[i].key == key:
      rows[i].top = top
      return i
  var row = CursorRow(cursor: cursor.clone(), key: key, nodeIndex: b.nodes.len,
    top: top, peerNodes: @[])
  b.withParent(viewportIndex):
    b.node(key):
      discard b.position(0, 0).fillX()
      storage.buildItem(b, cursor.clone(), storage.userData)
  discard b.postProcessChildren(row.nodeIndex)
  row.height = max(0.0'f32, b.nodes[row.nodeIndex].size.y)
  for peerIndex in 0..<storage.peers.len:
    let peer = storage.peers[peerIndex]
    let nodeIndex = b.nodes.len
    b.withParent(peer.viewportIndex):
      b.node(key):
        discard b.position(0, 0).fillX()
        peer.storage.buildItem(b, cursor.clone(), peer.storage.userData)
    discard b.postProcessChildren(nodeIndex)
    row.height = max(row.height, b.nodes[nodeIndex].size.y)
    row.peerNodes.add nodeIndex
  if row.peerNodes.len > 0:
    b.withParent(row.nodeIndex):
      discard b.fitY(false).height(row.height)
    for nodeIndex in row.peerNodes:
      b.withParent(nodeIndex):
        discard b.fitY(false).height(row.height)
  if storage.horizontalScroll:
    storage.maxItemWidth = max(storage.maxItemWidth, b.renderedRowWidth(row.nodeIndex))
    for nodeIndex in row.peerNodes:
      storage.maxItemWidth = max(storage.maxItemWidth, b.renderedRowWidth(nodeIndex))
  result = rows.len
  rows.add row

proc cursorListBuild(b: var UiBuilder, viewportIndex: int, propagateFitSizes: bool) =
  let storage = b.getOrCreateCursorAnchoredListStorage(b.nodes[viewportIndex].addr)
  let rootIndex = int(b.nodes[viewportIndex].parent)
  let fit = FitY in b.nodes[rootIndex].flags
  let scrollbarWidth = if b.backendType == UiBackendType.Terminal: 1.0'f32 else: 10.0'f32
  let rootStyle = b.nodeStyle(b.nodes[rootIndex].addr)
  let viewportStyle = b.nodeStyle(b.nodes[viewportIndex].addr)
  let rootPadding = rootStyle.paddingY * 2
  let viewportPadding = viewportStyle.paddingY * 2
  let contentWidth = max(0.0'f32, b.nodes[rootIndex].size.x - rootStyle.paddingX * 2)
  let maxRowsHeight = max(0.0'f32, b.nodes[rootIndex].maxSize.y - rootPadding - viewportPadding)
  if fit:
    b.applyFitListSizes(viewportIndex, rootIndex, storage.scrollbarTrackIndex,
      maxRowsHeight, viewportPadding, rootPadding, contentWidth, scrollbarWidth,
      storage.estimatedGeometry().total > maxRowsHeight)
  storage.viewportHeight = max(0.0'f32, b.nodes[viewportIndex].size.y - viewportPadding)
  storage.renderedRows.setLen(0)
  var anchor = storage.position.cursor
  if anchor == nil:
    storage.pendingDelta = 0
    storage.pendingEnd = false
    storage.cancelAnimation()
    storage.setHorizontalScrolling(false)
    storage.maxItemWidth = 0
    storage.fitOverflow = false
    if fit:
      b.applyFitListSizes(viewportIndex, rootIndex, storage.scrollbarTrackIndex,
        0, viewportPadding, rootPadding, contentWidth, scrollbarWidth, false)
      storage.viewportHeight = 0
    b.updateHorizontalScrollbar(viewportIndex, storage)
    b.updateScrollbar(viewportIndex, storage)
    for i in 0..<storage.peers.len:
      let peer = storage.peers[i]
      storage.copyPosition(peer.storage)
      peer.storage.renderedRows.setLen(0)
      peer.storage.viewportHeight = storage.viewportHeight
      peer.storage.maxItemWidth = 0
      if fit:
        let peerRoot = int(b.nodes[peer.viewportIndex].parent)
        let peerRootStyle = b.nodeStyle(b.nodes[peerRoot].addr)
        let peerStyle = b.nodeStyle(b.nodes[peer.viewportIndex].addr)
        b.applyFitListSizes(peer.viewportIndex, peerRoot, peer.storage.scrollbarTrackIndex,
          0, peerStyle.paddingY * 2, peerRootStyle.paddingY * 2,
          max(0.0'f32, b.nodes[peerRoot].size.x - peerRootStyle.paddingX * 2),
          scrollbarWidth, false)
      b.updateHorizontalScrollbar(peer.viewportIndex, peer.storage)
      b.updateScrollbar(peer.viewportIndex, peer.storage)
    return

  if fit and maxRowsHeight >= 1.0e8'f32:
    let first = anchor.clone()
    while first.movePrev():
      discard
    storage.setViewportPosition(first, 0)
    anchor = storage.position.cursor
  var rows: seq[CursorRow] = @[]
  let alignEnd = storage.pendingEnd and not (fit and maxRowsHeight >= 1.0e8'f32)
  if storage.pendingEnd:
    let row = b.ensureRow(storage, rows, viewportIndex, anchor, 0)
    let horizontalHeight = b.horizontalScrollbarHeight(storage, b.nodes[viewportIndex].size.x)
    storage.viewportHeight = if fit:
        max(0.0'f32, maxRowsHeight - horizontalHeight)
      else:
        max(0.0'f32, b.nodes[rootIndex].size.y - rootPadding -
          viewportPadding - horizontalHeight)
    if alignEnd:
      storage.position.pixelOffset = storage.viewportHeight - rows[row].height
    storage.pendingEnd = false
  storage.position.pixelOffset -= storage.pendingDelta
  storage.pendingDelta = 0
  if b.backendType == UiBackendType.Terminal:
    storage.position.pixelOffset = -floor(-storage.position.pixelOffset + 0.5'f32)
  var first = anchor.clone()
  var firstTop = storage.position.pixelOffset
  var firstRow = b.ensureRow(storage, rows, viewportIndex, first, firstTop)
  var atStart = false
  while firstTop > 0:
    let previous = first.clone()
    if not previous.movePrev():
      atStart = true
      break
    let row = b.ensureRow(storage, rows, viewportIndex, previous, 0)
    firstTop -= rows[row].height
    rows[row].top = firstTop
    first = previous
    firstRow = row
  if not atStart:
    let previous = first.clone()
    atStart = not previous.movePrev()
  var shift = 0.0'f32
  if atStart and firstTop > 0:
    shift = -firstTop
    firstTop = 0
    storage.normalizePosition = true
    storage.cancelAnimation()
  while firstTop + rows[firstRow].height <= 0:
    let next = first.clone()
    if not next.moveNext():
      break
    firstTop += rows[firstRow].height
    first = next
    atStart = false
    firstRow = b.ensureRow(storage, rows, viewportIndex, first, firstTop - shift)

  var last = first.clone()
  var bottom = firstTop + rows[firstRow].height
  var atEnd = false
  while true:
    while bottom < storage.viewportHeight:
      let next = last.clone()
      if not next.moveNext():
        atEnd = true
        break
      let row = b.ensureRow(storage, rows, viewportIndex, next, bottom - shift)
      bottom += rows[row].height
      last = next
    if not atEnd:
      let next = last.clone()
      atEnd = not next.moveNext()
    let horizontalHeight = b.horizontalScrollbarHeight(storage, b.nodes[viewportIndex].size.x)
    let height = if fit:
        min(max(0.0'f32, maxRowsHeight - horizontalHeight),
          if atStart and atEnd: bottom - firstTop else: maxRowsHeight)
      else:
        max(0.0'f32, b.nodes[rootIndex].size.y - rootPadding -
          viewportPadding - horizontalHeight)
    storage.viewportHeight = height
    storage.fitOverflow = not atStart or not atEnd or firstTop < 0 or bottom > height
    if fit:
      b.applyFitListSizes(viewportIndex, rootIndex, storage.scrollbarTrackIndex,
        height, viewportPadding, rootPadding, contentWidth, scrollbarWidth,
        storage.fitOverflow, horizontalHeight)
    else:
      b.ensureNodeAnchor(b.nodes[viewportIndex].addr).bottomRightOffset.y = -horizontalHeight
      b.nodes[viewportIndex].size.y = height + viewportPadding
    if bottom >= height or atEnd:
      break

  if atEnd and (bottom < storage.viewportHeight or
      (alignEnd and bottom > storage.viewportHeight)):
    let correction = storage.viewportHeight - bottom
    shift += correction
    firstTop += correction
    bottom += correction
    while firstTop > 0:
      let previous = first.clone()
      if not previous.movePrev():
        atStart = true
        break
      let row = b.ensureRow(storage, rows, viewportIndex, previous, 0)
      firstTop -= rows[row].height
      rows[row].top = firstTop - shift
      first = previous
      firstRow = row
    if atStart and firstTop > 0:
      shift -= firstTop
      bottom -= firstTop
      firstTop = 0
    storage.cancelAnimation()
    storage.normalizePosition = true

  if fit:
    let horizontalHeight = b.horizontalScrollbarHeight(storage, b.nodes[viewportIndex].size.x)
    if atStart and atEnd and firstTop == 0:
      storage.viewportHeight = min(max(0.0'f32, maxRowsHeight - horizontalHeight), bottom)
    storage.fitOverflow = not atStart or not atEnd or firstTop < 0 or
      bottom > storage.viewportHeight
    b.applyFitListSizes(viewportIndex, rootIndex, storage.scrollbarTrackIndex,
      storage.viewportHeight, viewportPadding, rootPadding, contentWidth, scrollbarWidth,
      storage.fitOverflow, horizontalHeight)
  storage.position.pixelOffset += shift
  if storage.normalizePosition:
    storage.setViewportPosition(first, firstTop)
  storage.normalizePosition = false
  rows.sort(proc(a, b: CursorRow): int = cmp(a.top, b.top))
  for i in 0..<rows.len:
    let row = rows[i]
    let top = row.top + shift
    b.nodes[row.nodeIndex].pos.y = top
    for nodeIndex in row.peerNodes:
      b.nodes[nodeIndex].pos.y = top
    storage.renderedRows.add (row.key, top, row.height)
  b.updateHorizontalScrollbar(viewportIndex, storage, resolveRange = true)
  b.updateScrollbar(viewportIndex, storage)
  for i in 0..<storage.peers.len:
    let peer = storage.peers[i]
    storage.copyPosition(peer.storage)
    peer.storage.maxItemWidth = storage.maxItemWidth
    peer.storage.viewportHeight = storage.viewportHeight
    peer.storage.renderedRows = storage.renderedRows
    let peerRoot = int(b.nodes[peer.viewportIndex].parent)
    if fit:
      let peerRootStyle = b.nodeStyle(b.nodes[peerRoot].addr)
      let peerStyle = b.nodeStyle(b.nodes[peer.viewportIndex].addr)
      b.applyFitListSizes(peer.viewportIndex, peerRoot, peer.storage.scrollbarTrackIndex,
        storage.viewportHeight, peerStyle.paddingY * 2, peerRootStyle.paddingY * 2,
        max(0.0'f32, b.nodes[peerRoot].size.x - peerRootStyle.paddingX * 2),
        scrollbarWidth, storage.fitOverflow,
        b.horizontalScrollbarHeight(storage, storage.viewportWidth))
    else:
      b.nodes[peer.viewportIndex].size.y = b.nodes[viewportIndex].size.y
      let bottomOffset = b.ensureNodeAnchor(b.nodes[viewportIndex].addr).bottomRightOffset.y
      b.ensureNodeAnchor(b.nodes[peer.viewportIndex].addr).bottomRightOffset.y =
        bottomOffset
    b.updateHorizontalScrollbar(peer.viewportIndex, peer.storage)
    b.updateScrollbar(peer.viewportIndex, peer.storage)
  if fit and propagateFitSizes:
    var parent = rootIndex
    while parent >= 0:
      discard b.postProcessChildren(parent)
      parent = int(b.nodes[parent].parent)
      if parent < 0 or FitY notin b.nodes[parent].flags:
        break

proc cursorListDeferredBuild(b: var UiBuilder, nodeIdx, userData: int) =
  let storage = b.getOrCreateCursorAnchoredListStorage(b.nodes[nodeIdx].addr)
  if storage.synchronized:
    storage.animateScroll(max(0.0'f32, b.frameCtx.animationTick))
    if storage.scrollRemaining != 0 or storage.scrollVelocity != 0:
      b.anythingAnimating = true
  b.cursorListBuild(nodeIdx, true)

proc cursorAnchoredVirtualList*(b: var UiBuilder, initialCursor: UiListCursor,
    heightHint: float32, buildItem: UiCursorListItemProc, userData: int = 0,
    horizontalScroll = false, synchronized = false,
    synchronizeWith: UiCursorAnchoredListStorage = nil): UiCursorAnchoredListStorage {.discardable.} =
  ## initialCursor supplies a fallback when the saved anchor no longer resolves.
  ## Pass nil for an empty source. It must remain valid through deferred building.
  assert buildItem != nil or initialCursor == nil
  let scrollbarWidth = if b.backendType == UiBackendType.Terminal: 1.0'f32 else: 10.0'f32
  let inset = if b.backendType == UiBackendType.Terminal: 0.0'f32 else: 1.0'f32
  let fit = FitY in b.currentNode.flags
  var viewportIndex = -1
  var storage: UiCursorAnchoredListStorage = nil
  b.node("cursor-anchored-virtual-list"):
    discard b.fillX().sizeToParentY()
    b.nodeStorageParent()
    b.nodeStorageClearOldChildren(b.currentNode)
    b.node("cursor-anchored-virtual-list-viewport"):
      viewportIndex = b.currentNodeIndex
      discard b.anchorsX(0, 1).offsetsX(0, -scrollbarWidth).finishAnchors().fillY().maskChildren()
      b.currentNode.flags.incl Scrollable
      storage = b.getOrCreateCursorAnchoredListStorage(b.currentNode)
      storage.synchronized = synchronized
      storage.peers.setLen(0)
      storage.heightHint = max(1.0'f32, heightHint)
      storage.buildItem = buildItem
      storage.userData = userData
      storage.setHorizontalScrolling(horizontalScroll)
      storage.scrollbarTrackIndex = -1
      storage.scrollbarThumbIndex = -1
      storage.horizontalScrollbarTrackIndex = -1
      storage.horizontalScrollbarThumbIndex = -1
      if initialCursor == nil:
        storage.setViewportPosition(nil, 0)
      else:
        let current = storage.position.cursor
        if current == nil or not current.resolve():
          let fallback = initialCursor.clone()
          if not fallback.resolve():
            raiseAssert "initial cursor must resolve"
          storage.setViewportPosition(fallback, 0)
      if synchronizeWith != nil:
        assert synchronizeWith.synchronized
        assert synchronizeWith.heightHint == storage.heightHint
        assert synchronizeWith.horizontalScroll == horizontalScroll
        synchronizeWith.copyPosition(storage)
        storage.maxItemWidth = synchronizeWith.maxItemWidth
      let input = b.frameCtx.input
      let shiftWheel = horizontalScroll and ModShift in input.modsDown
      let wheel = if shiftWheel: 0.0'f32 else: input.wheel.y
      if b.previousOutput.scrolledId == b.currentNode.id:
        if abs(wheel) > 0.0001'f32:
          storage.pendingEnd = false
          let delta = -wheel * storage.scrollSpeed
          if b.backendType == UiBackendType.Terminal:
            storage.scrollByY(delta)
          else:
            if delta * storage.scrollRemaining < 0:
              storage.cancelAnimation()
            storage.scrollRemaining += delta
        if abs(b.middleDragScroll.y) > 0.0001'f32:
          storage.scrollByY(b.middleDragScroll.y)
        if horizontalScroll:
          let wheelX = input.wheel.x + (if shiftWheel: input.wheel.y else: 0.0'f32)
          storage.scrollByX(-wheelX * storage.scrollSpeed + b.middleDragScroll.x)
      if synchronizeWith == nil and not synchronized:
        storage.animateScroll(max(0.0'f32, b.frameCtx.animationTick))
      if storage.scrollRemaining != 0 or storage.scrollVelocity != 0:
        b.anythingAnimating = true
      if fit and not synchronized and synchronizeWith == nil:
        b.cursorListBuild(viewportIndex, false)
      elif synchronizeWith == nil:
        discard b.deferBuild(cursorListDeferredBuild)

    b.node("cursor-anchored-virtual-list-scrollbar"):
      let track = b.currentNodeIndex
      storage.scrollbarTrackIndex = track
      discard b.anchorsX(1, 1).offsetsX(-scrollbarWidth, 0).finishAnchors().fillY()
        .styleIndex(UiStyleIndexScrollBar).fillBackground()
      b.node("cursor-anchored-virtual-list-scrollbar-background"):
        discard b.fill().noHover().deferBuild(dynamicVirtualListScrollbarMarkersBuild)
      b.node("cursor-anchored-virtual-list-scrollbar-thumb"):
        let thumb = b.currentNodeIndex
        storage.scrollbarThumbIndex = thumb
        discard b.position(inset, 0).size(scrollbarWidth - inset * 2, 0)
          .styleIndex(if b.wasHovered(thumb, includeChildren = true):
            UiStyleIndexScrollBarHandleHover else: UiStyleIndexScrollBarHandle).fillBackground()
      let thumb = storage.scrollbarThumbIndex
      let input = b.frameCtx.input
      let geometry = storage.estimatedGeometry()
      let range = max(0.0'f32, geometry.total - storage.viewportHeight)
      let travel = max(0.0'f32, storage.viewportHeight - b.nodes[thumb].size.y)
      let current = storage.position.cursor
      if current != nil and current.canSeek() and travel > 0:
        var target = 0.0'f32
        var seeking = false
        if MouseLeft in input.mouseDown and b.wasHeld(thumb, includeChildren = true):
          target = (geometry.offset + input.mouseDelta.y / travel * range) / max(1.0'f32, range)
          seeking = true
        elif b.wasGrabbed(track):
          let pos = b.absoluteNodePosPrev(b.nodes[track].id, track)
          target = (b.holdPointer().y - pos.y - b.nodes[thumb].size.y * 0.5'f32) / travel
          seeking = true
        if seeking:
          let cursor = current.clone()
          if not cursor.seekFraction(clamp(target, 0.0'f32, 1.0'f32)):
            raiseAssert "seekFraction failed after canSeek returned true"
          storage.setViewportPosition(cursor, 0)
          storage.normalizePosition = true
          storage.pendingDelta = 0
          storage.pendingEnd = false
          storage.cancelAnimation()

    if horizontalScroll:
      b.node("cursor-anchored-virtual-list-horizontal-scrollbar"):
        let track = b.currentNodeIndex
        storage.horizontalScrollbarTrackIndex = track
        discard b.anchors(0, 1, 1, 1).offsets(0, 0, -scrollbarWidth, 0)
          .finishAnchors().styleIndex(UiStyleIndexScrollBar).fillBackground()
        b.node("cursor-anchored-virtual-list-horizontal-scrollbar-thumb"):
          let thumb = b.currentNodeIndex
          storage.horizontalScrollbarThumbIndex = thumb
          discard b.size(0, 0).styleIndex(if b.wasHovered(thumb, includeChildren = true):
            UiStyleIndexScrollBarHandleHover else: UiStyleIndexScrollBarHandle).fillBackground()
        b.updateHorizontalScrollbar(viewportIndex, storage)
        let thumb = storage.horizontalScrollbarThumbIndex
        let input = b.frameCtx.input
        let travel = max(0.0'f32, b.nodes[track].size.x - b.nodes[thumb].size.x)
        let range = max(0.0'f32, storage.maxItemWidth - storage.viewportWidth)
        if travel > 0:
          if MouseLeft in input.mouseDown and b.wasHeld(thumb, includeChildren = true):
            storage.scrollByX(input.mouseDelta.x / travel * range)
          elif b.wasGrabbed(track):
            let pos = b.absoluteNodePosPrev(b.nodes[track].id, track)
            let target = clamp((b.holdPointer().x - pos.x - b.nodes[thumb].size.x * 0.5'f32) / travel,
              0.0'f32, 1.0'f32) * range
            storage.scrollByX(target - storage.scrollOffsetX)
    if synchronizeWith != nil:
      storage.copyPosition(synchronizeWith)
      synchronizeWith.peers.add (storage, viewportIndex)
    if fit and not synchronized and synchronizeWith == nil:
      let rootIndex = int(b.nodes[viewportIndex].parent)
      let rootStyle = b.nodeStyle(b.nodes[rootIndex].addr)
      let viewportStyle = b.nodeStyle(b.nodes[viewportIndex].addr)
      b.applyFitListSizes(viewportIndex, rootIndex, storage.scrollbarTrackIndex,
        storage.viewportHeight, viewportStyle.paddingY * 2, rootStyle.paddingY * 2,
        max(0.0'f32, b.nodes[rootIndex].size.x - rootStyle.paddingX * 2),
        scrollbarWidth, storage.fitOverflow,
        b.horizontalScrollbarHeight(storage, storage.viewportWidth))
      b.updateHorizontalScrollbar(viewportIndex, storage)
      b.updateScrollbar(viewportIndex, storage)
    result = storage

{.pop.}
