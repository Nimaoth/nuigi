## Variable-height virtualization whose viewport is an item plus a local offset.
## Callers remap the item through collection changes before the next build.
## Global height estimates are used only for scrollbar navigation/presentation.

import std/math
import nuigi
import nuigi/widgets/dynamic_virtuallist
import nuigi/debug/profiler

include nuigi/util/compat2

when defined(nimony):
  import std/assertions

{.push gcsafe, raises: [].}

type
  UiListViewportPosition* = object
    itemIndex*: int
    pixelOffset*: float32 ## Item top relative to the viewport top.

  UiAnchoredVirtualListStorage* = ref object of UiVariableListStorage
    position: UiListViewportPosition
    normalizePosition: bool
    pendingDelta: float32
    scrollVelocity: float32
    scrollRemaining: float32
    buildItem: UiDynamicVirtualListItemProc
    userData: int
    renderedRows: seq[tuple[itemIndex: int, top, height: float32]]
    pendingReveal: bool
    pendingEnd: bool
    revealItem: int
    revealMargin, revealHeight: float32
    revealCenter, revealCenterOffscreen: bool
    synchronized: bool
    peers: seq[tuple[storage: UiAnchoredVirtualListStorage, viewportIndex: int]]

proc getOrCreateAnchoredVirtualListStorage*(b: var UiBuilder,
    node: ptr UiNode): UiAnchoredVirtualListStorage =
  let existing = b.nodeStorageGet(node)
  if existing != nil:
    assert existing of UiAnchoredVirtualListStorage
    return cast[UiAnchoredVirtualListStorage](existing)
  result = UiAnchoredVirtualListStorage(scrollFrequency: 40.0'f32,
    scrollSpeed: (if b.backendType == UiBackendType.Terminal: 2.0'f32 else: 80.0'f32),
    scrollbarTrackIndex: -1, scrollbarThumbIndex: -1,
    horizontalScrollbarTrackIndex: -1, horizontalScrollbarThumbIndex: -1)
  b.nodeStorage(node, result)

proc getViewportPosition*(storage: UiAnchoredVirtualListStorage): UiListViewportPosition =
  storage.position

proc setViewportPosition*(storage: UiAnchoredVirtualListStorage,
    itemIndex: int, pixelOffset: float32) =
  ## Remapping preserves pending user scroll distance and animation.
  storage.position = UiListViewportPosition(
    itemIndex: max(0, itemIndex), pixelOffset: pixelOffset)

proc clearMeasuredHeights*(storage: UiAnchoredVirtualListStorage) =
  if storage != nil:
    storage.heights.setLen(0)
    storage.measuredHeightTotal = 0

proc itemViewportTop*(storage: UiAnchoredVirtualListStorage, itemIndex: int): float32 =
  ## Local geometry; measurements before the anchor never enter this sum.
  let anchor = storage.position.itemIndex
  result = storage.position.pixelOffset + (itemIndex - anchor).float32 * storage.heightHint
  let first = storage.sampleIndex(min(itemIndex, anchor))
  let last = storage.sampleIndex(max(itemIndex, anchor))
  let direction = if itemIndex >= anchor: 1.0'f32 else: -1.0'f32
  for i in first..<last:
    result += direction * (storage.heights[i].height - storage.heightHint)

proc scrollOffsetY*(storage: UiAnchoredVirtualListStorage): float32 =
  ## Approximate global coordinate for presentation only; not writable state.
  storage.itemTop(storage.position.itemIndex) - storage.position.pixelOffset

proc visibleItemRange*(storage: UiAnchoredVirtualListStorage): tuple[first, last: int] =
  result = (0, -1)
  if storage == nil:
    return
  for rowIndex in 0..<storage.renderedRows.len:
    let row = storage.renderedRows[rowIndex]
    if row.top + row.height <= 0 or row.top >= storage.viewportHeight:
      continue
    if result.last < result.first:
      result.first = row.itemIndex
    result.last = row.itemIndex

proc cancelAnimation(storage: UiAnchoredVirtualListStorage) =
  storage.scrollVelocity = 0
  storage.scrollRemaining = 0

proc scrollByY*(storage: UiAnchoredVirtualListStorage, delta: float32) =
  storage.pendingDelta += delta
  storage.normalizePosition = storage.normalizePosition or delta != 0
  storage.pendingReveal = false
  storage.pendingEnd = false
  storage.cancelAnimation()

proc scrollToEnd*(storage: UiAnchoredVirtualListStorage) =
  ## Aligns the last row using this frame's measured height and viewport.
  storage.pendingEnd = true
  storage.pendingReveal = false
  storage.pendingDelta = 0
  storage.cancelAnimation()

proc scrollToEstimatedOffset*(storage: UiAnchoredVirtualListStorage, offset: float32) =
  ## Scrollbar drag is an explicit approximate seek, not layout reconciliation.
  var low = 0
  var high = storage.itemCount
  let target = max(0.0'f32, offset)
  while low < high:
    let middle = (low + high) div 2
    if storage.itemTop(middle) + storage.itemHeight(middle) <= target:
      low = middle + 1
    else:
      high = middle
  let item = min(low, max(0, storage.itemCount - 1))
  storage.setViewportPosition(item, storage.itemTop(item) - target)
  storage.normalizePosition = true
  storage.pendingDelta = 0
  storage.pendingReveal = false
  storage.pendingEnd = false
  storage.cancelAnimation()

proc scrollToItemAtOffset*(storage: UiAnchoredVirtualListStorage, itemIndex: int,
    yOffset: float32, viewportHeight: float32 = 0): bool =
  if storage == nil or storage.itemCount <= 0 or
      max(viewportHeight, storage.viewportHeight) <= 0:
    return false
  storage.setViewportPosition(clamp(itemIndex, 0, storage.itemCount - 1), yOffset)
  storage.normalizePosition = true
  storage.pendingDelta = 0
  storage.pendingReveal = false
  storage.pendingEnd = false
  storage.cancelAnimation()
  true

proc scrollToItem*(storage: UiAnchoredVirtualListStorage, itemIndex: int,
    viewportHeight, margin: float32, center, centerOffscreen: bool,
    rangeHeight: float32 = 0): bool =
  ## rangeHeight can describe a caret instead of an entire tall item.
  if storage == nil or storage.itemCount <= 0 or
      max(viewportHeight, storage.viewportHeight) <= 0:
    return false
  storage.pendingReveal = true
  storage.pendingEnd = false
  storage.revealItem = clamp(itemIndex, 0, storage.itemCount - 1)
  storage.revealMargin = margin
  storage.revealHeight = rangeHeight
  storage.revealCenter = center
  storage.revealCenterOffscreen = centerOffscreen
  storage.pendingDelta = 0
  storage.cancelAnimation()
  true

proc animateScroll(storage: UiAnchoredVirtualListStorage, frameTime: float32) =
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

type AnchoredRow = object
  itemIndex, nodeIndex: int
  height: float32
  peerNodes: seq[int]

proc copyPosition(source, target: UiAnchoredVirtualListStorage) =
  target.position = source.position
  target.normalizePosition = source.normalizePosition
  target.pendingDelta = source.pendingDelta
  target.scrollVelocity = source.scrollVelocity
  target.scrollRemaining = source.scrollRemaining
  target.scrollOffsetX = source.scrollOffsetX

proc updateAnchoredScrollbar(b: var UiBuilder, viewportIndex: int,
    storage: UiAnchoredVirtualListStorage) =
  let padding = b.nodeStyle(b.nodes[viewportIndex].addr).paddingY * 2
  let total = storage.estimatedTotalHeight(storage.itemCount, storage.heightHint)
  let range = max(0.0'f32, total - storage.viewportHeight)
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
          storage.viewportHeight * storage.viewportHeight / max(1.0'f32, total)))
      else: 0.0'f32
    thumb.pos.y = if range > 0:
        clamp(storage.scrollOffsetY / range, 0.0'f32, 1.0'f32) *
          max(0.0'f32, storage.viewportHeight - thumb.size.y)
      else: 0.0'f32

proc ensureAnchoredRow(b: var UiBuilder, storage: UiAnchoredVirtualListStorage,
    rows: var seq[AnchoredRow], viewportIndex, item: int): float32 =
  for row in rows:
    if row.itemIndex == item:
      return row.height
  var row = AnchoredRow(itemIndex: item, nodeIndex: b.nodes.len,
    peerNodes: newSeq[int]())
  b.withParent(viewportIndex):
    b.node(item.uint64):
      discard b.position(0, 0).fillX()
      storage.buildItem(b, item, storage.userData)
  discard b.postProcessChildren(row.nodeIndex)
  row.height = max(0.0'f32, ceil(b.nodes[row.nodeIndex].size.y - 0.001'f32))
  for peerIndex in 0..<storage.peers.len:
    let peer = storage.peers[peerIndex]
    let peerNode = b.nodes.len
    b.withParent(peer.viewportIndex):
      b.node(item.uint64):
        discard b.position(0, 0).fillX()
        peer.storage.buildItem(b, item, peer.storage.userData)
    discard b.postProcessChildren(peerNode)
    row.height = max(row.height, ceil(b.nodes[peerNode].size.y - 0.001'f32))
    row.peerNodes.add peerNode
  if row.peerNodes.len > 0:
    b.withParent(row.nodeIndex):
      discard b.fitY(false).height(row.height)
    for peerNode in row.peerNodes:
      b.withParent(peerNode):
        discard b.fitY(false).height(row.height)
  discard storage.cacheHeight(item, row.height)
  if storage.horizontalScroll:
    storage.maxItemWidth = max(storage.maxItemWidth, b.renderedRowWidth(row.nodeIndex))
    for peerNode in row.peerNodes:
      storage.maxItemWidth = max(storage.maxItemWidth, b.renderedRowWidth(peerNode))
  result = row.height
  rows.add row

proc anchoredVirtualListBuild(b: var UiBuilder, viewportIndex: int,
    propagateFitSizes: bool) =
  prof("anchoredVirtualListBuild")
  let storage = b.getOrCreateAnchoredVirtualListStorage(b.frame.nodes[viewportIndex].addr)
  let rootIndex = int(b.frame.nodes[viewportIndex].parent)
  let fit = FitY in b.frame.nodes[rootIndex].flags
  let scrollbarWidth = if b.backendType == UiBackendType.Terminal: 1.0'f32 else: 10.0'f32
  let rootStyle = b.nodeStyle(b.frame.nodes[rootIndex].addr)
  let viewportStyle = b.nodeStyle(b.frame.nodes[viewportIndex].addr)
  let rootPadding = rootStyle.paddingY * 2
  let viewportPadding = viewportStyle.paddingY * 2
  let contentWidth = max(0.0'f32, b.frame.nodes[rootIndex].size.x - rootStyle.paddingX * 2)
  let maxRowsHeight = max(0.0'f32,
    b.frame.nodes[rootIndex].maxSize.y - rootPadding - viewportPadding)
  if fit:
    b.applyFitListSizes(viewportIndex, rootIndex, storage.scrollbarTrackIndex,
      maxRowsHeight, viewportPadding, rootPadding, contentWidth, scrollbarWidth,
      storage.estimatedTotalHeight(storage.itemCount, storage.heightHint) > maxRowsHeight)
  storage.viewportHeight = max(0.0'f32,
    b.frame.nodes[viewportIndex].size.y - viewportPadding)
  storage.renderedRows.setLen(0)
  if storage.itemCount == 0:
    storage.setViewportPosition(0, 0)
    storage.pendingDelta = 0
    storage.pendingReveal = false
    storage.pendingEnd = false
    storage.cancelAnimation()
    storage.setHorizontalScrolling(false)
    storage.maxItemWidth = 0
    if fit:
      b.applyFitListSizes(viewportIndex, rootIndex, storage.scrollbarTrackIndex,
        0, viewportPadding, rootPadding, contentWidth, scrollbarWidth, false)
      storage.viewportHeight = 0
    b.updateHorizontalScrollbar(viewportIndex, storage)
    b.updateAnchoredScrollbar(viewportIndex, storage)
    for peerIndex in 0..<storage.peers.len:
      let peer = storage.peers[peerIndex]
      storage.copyPosition(peer.storage)
      peer.storage.renderedRows.setLen(0)
      peer.storage.viewportHeight = storage.viewportHeight
    return

  var rows = newSeq[AnchoredRow]()
  template ensureRow(builder: var UiBuilder, item: int): float32 =
    ensureAnchoredRow(builder, storage, rows, viewportIndex, item)

  if storage.pendingEnd:
    let last = storage.itemCount - 1
    let height = b.ensureRow(last)
    let horizontalHeight = b.horizontalScrollbarHeight(storage,
      b.frame.nodes[viewportIndex].size.x)
    storage.viewportHeight = if fit:
        max(0.0'f32, maxRowsHeight - horizontalHeight)
      else:
        max(0.0'f32, b.frame.nodes[rootIndex].size.y - rootPadding -
          viewportPadding - horizontalHeight)
    storage.setViewportPosition(last, storage.viewportHeight - height)
    storage.pendingEnd = false

  if storage.position.itemIndex >= storage.itemCount:
    storage.setViewportPosition(storage.itemCount - 1, 0)
  if fit and maxRowsHeight >= 1.0e8'f32:
    storage.setViewportPosition(0, 0)
  if storage.pendingReveal:
    let item = storage.revealItem
    let top = storage.itemViewportTop(item)
    if storage.revealCenter or top < 0 or top >= storage.viewportHeight:
      storage.setViewportPosition(item, 0)

  discard b.ensureRow(storage.position.itemIndex)
  storage.position.pixelOffset -= storage.pendingDelta
  storage.pendingDelta = 0
  # Text is not y-snapped while the scroll spring runs; once it settles the
  # offset (and, via rounded row heights, every row) lands on whole pixels.
  let animating = storage.scrollRemaining != 0 or storage.scrollVelocity != 0
  if not animating:
    storage.position.pixelOffset = round(storage.position.pixelOffset)
  if b.backendType != UiBackendType.Terminal:
    let snap = UiTextSnap(
      y: if animating: UiTextSnapMode.Subpixel else: UiTextSnapMode.Pixel,
      ySteps: storage.scrollTextSnapStepsY)
    b.frame.nodes[viewportIndex].textSnap = snap
    for i in 0..<storage.peers.len:
      b.frame.nodes[storage.peers[i].viewportIndex].textSnap = snap

  if storage.pendingReveal:
    let item = storage.revealItem
    for i in min(storage.position.itemIndex, item)..max(storage.position.itemIndex, item):
      discard b.ensureRow(i)
    let measuredHeight = b.ensureRow(item)
    let horizontalHeight = b.horizontalScrollbarHeight(storage, b.nodes[viewportIndex].size.x)
    storage.viewportHeight = if fit:
        max(0.0'f32, maxRowsHeight - horizontalHeight)
      else:
        max(0.0'f32, b.nodes[rootIndex].size.y - rootPadding -
          viewportPadding - horizontalHeight)
    let height = if storage.revealHeight > 0: storage.revealHeight else: measuredHeight
    let top = storage.itemViewportTop(item)
    let margin = clamp(storage.revealMargin, 0.0'f32,
      max(0.0'f32, (storage.viewportHeight - height) * 0.5'f32))
    let visible = top >= margin and top + height <= storage.viewportHeight - margin
    if storage.revealCenter or (storage.revealCenterOffscreen and not visible):
      storage.setViewportPosition(item, (storage.viewportHeight - height) * 0.5'f32)
      storage.normalizePosition = true
    elif not visible:
      storage.setViewportPosition(item,
        if top < margin: margin else: max(margin, storage.viewportHeight - margin - height))
      storage.normalizePosition = true
    storage.pendingReveal = false

  if b.backendType == UiBackendType.Terminal:
    storage.position.pixelOffset = -floor(-storage.position.pixelOffset + 0.5'f32)

  var first = storage.position.itemIndex
  var firstTop = storage.position.pixelOffset
  while firstTop > 0 and first > 0:
    dec first
    firstTop -= b.ensureRow(first)
  if first == 0 and firstTop > 0:
    firstTop = 0
    storage.normalizePosition = true
    storage.cancelAnimation()
  while first < storage.itemCount - 1:
    let height = b.ensureRow(first)
    if firstTop + height > 0:
      break
    firstTop += height
    inc first

  var last = first - 1
  var bottom = firstTop
  while true:
    while bottom < storage.viewportHeight and last + 1 < storage.itemCount:
      inc last
      bottom += b.ensureRow(last)
    let horizontalHeight = b.horizontalScrollbarHeight(storage,
      b.frame.nodes[viewportIndex].size.x)
    let height = if fit:
        min(max(0.0'f32, maxRowsHeight - horizontalHeight),
          if first == 0 and last == storage.itemCount - 1: bottom - firstTop
          else: maxRowsHeight)
      else:
        max(0.0'f32, b.frame.nodes[rootIndex].size.y - rootPadding -
          viewportPadding - horizontalHeight)
    storage.viewportHeight = height
    if fit:
      b.applyFitListSizes(viewportIndex, rootIndex, storage.scrollbarTrackIndex,
        height, viewportPadding, rootPadding, contentWidth, scrollbarWidth,
        first > 0 or last < storage.itemCount - 1 or bottom - firstTop > height,
        horizontalHeight)
    else:
      b.ensureNodeAnchor(b.frame.nodes[viewportIndex].addr).bottomRightOffset.y = -horizontalHeight
      b.frame.nodes[viewportIndex].size.y = height + viewportPadding
    if bottom >= height or last == storage.itemCount - 1:
      break
  # Clamp at the actual end, never against estimated total height.
  if last == storage.itemCount - 1 and bottom < storage.viewportHeight:
    let correction = storage.viewportHeight - bottom
    firstTop += correction
    bottom += correction
    while firstTop > 0 and first > 0:
      dec first
      firstTop -= b.ensureRow(first)
    if first == 0 and firstTop > 0:
      bottom -= firstTop
      firstTop = 0
    storage.cancelAnimation()
    storage.normalizePosition = true
  while first < last and firstTop + storage.itemHeight(first) <= 0:
    firstTop += storage.itemHeight(first)
    inc first
  # Measurement-only changes may temporarily put the anchor outside the
  # viewport (e.g. an image overlay removed and restored asynchronously).
  # Rebase only for scrolling/navigation or an actual boundary correction.
  let correction = firstTop - storage.itemViewportTop(first)
  storage.position.pixelOffset += correction
  if storage.normalizePosition:
    storage.setViewportPosition(first, firstTop)
  storage.normalizePosition = false
  var top = firstTop
  for item in first..last:
    let height = storage.itemHeight(item)
    storage.renderedRows.add (item, top, height)
    top += height
  for row in rows:
    let y = storage.itemViewportTop(row.itemIndex)
    b.nodes[row.nodeIndex].pos.y = y
    for peerNode in row.peerNodes:
      b.nodes[peerNode].pos.y = y
  b.updateHorizontalScrollbar(viewportIndex, storage, resolveRange = true)

  b.updateAnchoredScrollbar(viewportIndex, storage)
  let range = max(0.0'f32,
    storage.estimatedTotalHeight(storage.itemCount, storage.heightHint) - storage.viewportHeight)
  for peerIndex in 0..<storage.peers.len:
    let peer = storage.peers[peerIndex]
    storage.copyPosition(peer.storage)
    peer.storage.heights = storage.heights
    peer.storage.measuredHeightTotal = storage.measuredHeightTotal
    peer.storage.maxItemWidth = storage.maxItemWidth
    peer.storage.viewportHeight = storage.viewportHeight
    peer.storage.renderedRows = storage.renderedRows
    let peerRootIndex = int(b.nodes[peer.viewportIndex].parent)
    if fit:
      let peerRootStyle = b.nodeStyle(b.nodes[peerRootIndex].addr)
      let peerStyle = b.nodeStyle(b.nodes[peer.viewportIndex].addr)
      b.applyFitListSizes(peer.viewportIndex, peerRootIndex, peer.storage.scrollbarTrackIndex,
        storage.viewportHeight, peerStyle.paddingY * 2, peerRootStyle.paddingY * 2,
        max(0.0'f32, b.nodes[peerRootIndex].size.x - peerRootStyle.paddingX * 2),
        scrollbarWidth, range > 0, b.horizontalScrollbarHeight(storage, storage.viewportWidth))
    else:
      b.nodes[peer.viewportIndex].size.y = b.nodes[viewportIndex].size.y
      let bottomOffset = b.ensureNodeAnchor(b.nodes[viewportIndex].addr).bottomRightOffset.y
      b.ensureNodeAnchor(b.nodes[peer.viewportIndex].addr).bottomRightOffset.y = bottomOffset
      b.nodes[peer.storage.scrollbarTrackIndex].size.y = b.nodes[viewportIndex].size.y
      let trackBottom = b.ensureNodeAnchor(b.nodes[viewportIndex].addr).bottomRightOffset.y
      b.ensureNodeAnchor(b.nodes[peer.storage.scrollbarTrackIndex].addr).bottomRightOffset.y = trackBottom
    b.updateHorizontalScrollbar(peer.viewportIndex, peer.storage)
    if peer.storage.scrollbarThumbIndex >= 0 and storage.scrollbarThumbIndex >= 0:
      b.nodes[peer.storage.scrollbarThumbIndex].size.y = b.nodes[storage.scrollbarThumbIndex].size.y
      b.nodes[peer.storage.scrollbarThumbIndex].pos.y = b.nodes[storage.scrollbarThumbIndex].pos.y
  if fit and propagateFitSizes:
    var parent = rootIndex
    while parent >= 0:
      discard b.postProcessChildren(parent)
      parent = int(b.nodes[parent].parent)
      if parent < 0 or FitY notin b.nodes[parent].flags:
        break

proc anchoredVirtualListDeferredBuild(b: var UiBuilder, nodeIdx, userData: int) =
  let storage = b.getOrCreateAnchoredVirtualListStorage(b.nodes[nodeIdx].addr)
  if storage.synchronized:
    storage.animateScroll(max(0.0'f32, b.frameCtx.animationTick))
    if storage.scrollRemaining != 0 or storage.scrollVelocity != 0:
      b.anythingAnimating = true
  b.anchoredVirtualListBuild(nodeIdx, true)

proc anchoredVirtualList*(b: var UiBuilder, itemCount: int,
    heightHint: float32, buildItem: UiDynamicVirtualListItemProc, userData: int = 0,
    horizontalScroll = false, synchronized = false,
    synchronizeWith: UiAnchoredVirtualListStorage = nil): UiAnchoredVirtualListStorage {.discardable.} =
  assert buildItem != nil or itemCount <= 0
  let scrollbarWidth = if b.backendType == UiBackendType.Terminal: 1.0'f32 else: 10.0'f32
  let inset = if b.backendType == UiBackendType.Terminal: 0.0'f32 else: 1.0'f32
  let fit = FitY in b.currentNode.flags
  var viewportIndex = -1
  var storage: UiAnchoredVirtualListStorage = nil
  b.node("anchored-virtual-list"):
    discard b.fillX().sizeToParentY()
    b.nodeStorageParent()
    b.nodeStorageClearOldChildren(b.currentNode)
    b.node("anchored-virtual-list-viewport"):
      viewportIndex = b.currentNodeIndex
      discard b.anchorsX(0, 1).offsetsX(0, -scrollbarWidth).finishAnchors().fillY().maskChildren()
      b.currentNode.flags.incl Scrollable
      storage = b.getOrCreateAnchoredVirtualListStorage(b.currentNode)
      storage.synchronized = synchronized
      storage.peers.setLen(0)
      storage.itemCount = max(0, itemCount)
      storage.heightHint = max(1.0'f32, heightHint)
      storage.trimHeights(storage.itemCount)
      storage.buildItem = buildItem
      storage.userData = userData
      storage.setHorizontalScrolling(horizontalScroll)
      storage.scrollbarTrackIndex = -1
      storage.scrollbarThumbIndex = -1
      storage.horizontalScrollbarTrackIndex = -1
      storage.horizontalScrollbarThumbIndex = -1
      if synchronizeWith != nil:
        assert synchronizeWith.synchronized
        assert synchronizeWith.itemCount == storage.itemCount
        assert synchronizeWith.heightHint == storage.heightHint
        assert synchronizeWith.horizontalScroll == horizontalScroll
        synchronizeWith.copyPosition(storage)
        storage.heights = synchronizeWith.heights
        storage.measuredHeightTotal = synchronizeWith.measuredHeightTotal
        storage.maxItemWidth = synchronizeWith.maxItemWidth
      let input = b.frameCtx.input
      let shiftWheel = horizontalScroll and ModShift in input.modsDown
      let wheel = if shiftWheel: 0.0'f32 else: input.wheel.y
      if b.previousOutput.scrolledId == b.currentNode.id:
        if abs(wheel) > 0.0001'f32:
          let delta = -wheel * storage.scrollSpeed
          storage.pendingReveal = false
          storage.pendingEnd = false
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
        b.anchoredVirtualListBuild(viewportIndex, false)
      elif synchronizeWith == nil:
        discard b.deferBuild(anchoredVirtualListDeferredBuild)

    b.node("anchored-virtual-list-scrollbar"):
      let track = b.currentNodeIndex
      storage.scrollbarTrackIndex = track
      discard b.anchorsX(1, 1).offsetsX(-scrollbarWidth, 0).finishAnchors().fillY()
        .styleIndex(UiStyleIndexScrollBar).fillBackground()
      b.node("anchored-virtual-list-scrollbar-background"):
        discard b.fill().noHover().deferBuild(dynamicVirtualListScrollbarMarkersBuild)
      b.node("anchored-virtual-list-scrollbar-thumb"):
        let thumb = b.currentNodeIndex
        storage.scrollbarThumbIndex = thumb
        discard b.position(inset, 0).size(scrollbarWidth - inset * 2, 0)
          .styleIndex(if b.wasHovered(thumb, includeChildren = true):
            UiStyleIndexScrollBarHandleHover else: UiStyleIndexScrollBarHandle).fillBackground()
      let thumb = storage.scrollbarThumbIndex
      let input = b.frameCtx.input
      let range = max(0.0'f32,
        storage.estimatedTotalHeight(storage.itemCount, storage.heightHint) - storage.viewportHeight)
      let travel = max(0.0'f32, storage.viewportHeight - b.nodes[thumb].size.y)
      if travel > 0:
        if MouseLeft in input.mouseDown and b.wasHeld(thumb, includeChildren = true):
          storage.scrollToEstimatedOffset(storage.scrollOffsetY + input.mouseDelta.y / travel * range)
        elif b.wasGrabbed(track):
          let pos = b.absoluteNodePosPrev(b.nodes[track].id, track)
          storage.scrollToEstimatedOffset(clamp(
            (b.holdPointer().y - pos.y - b.nodes[thumb].size.y * 0.5'f32) / travel,
            0.0'f32, 1.0'f32) * range)

    if horizontalScroll:
      b.node("anchored-virtual-list-horizontal-scrollbar"):
        let track = b.currentNodeIndex
        storage.horizontalScrollbarTrackIndex = track
        discard b.anchors(0, 1, 1, 1).offsets(0, 0, -scrollbarWidth, 0)
          .finishAnchors().styleIndex(UiStyleIndexScrollBar).fillBackground()
        b.node("anchored-virtual-list-horizontal-scrollbar-thumb"):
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
      # The immediate build ran before scrollbar nodes existed.
      let rootIndex = int(b.nodes[viewportIndex].parent)
      let rootStyle = b.nodeStyle(b.nodes[rootIndex].addr)
      let viewportStyle = b.nodeStyle(b.nodes[viewportIndex].addr)
      b.applyFitListSizes(viewportIndex, rootIndex, storage.scrollbarTrackIndex,
        storage.viewportHeight, viewportStyle.paddingY * 2, rootStyle.paddingY * 2,
        max(0.0'f32, b.nodes[rootIndex].size.x - rootStyle.paddingX * 2),
        scrollbarWidth,
        storage.estimatedTotalHeight(storage.itemCount, storage.heightHint) > storage.viewportHeight,
        b.horizontalScrollbarHeight(storage, storage.viewportWidth))
      b.updateHorizontalScrollbar(viewportIndex, storage)
      b.updateAnchoredScrollbar(viewportIndex, storage)
    result = storage
