## Virtualized hierarchical table driven by a navigable `TreeCursor`.
##
## Concrete cursors expose stable keys and cloneable navigation over arbitrary
## trees. `TreeTable` persists expansion state in an intrinsic indexed tree,
## reconciles it when source data changes, and exposes only visible rows to the
## dynamic virtual list. Cursor instances represent positions and must not be
## shared as mutable traversal state.

import nuigi
import nuigi/core/[vecmath, arena, array_view]
import nuigi/rendering/mesh
import std/[monotimes, tables, times, assertions]

import nuigi/widgets
import nuigi/widgets/dynamic_virtuallist, nuigi/debug/profiler

include nuigi/util/compat2

type
  TreeCursor* = ref object of RootRef
    fieldName*: string
    index*: int
    path*: seq[int]

  TreeTableExpansionEntry* = object
    parentKey*: string
    key*: string
    index*: int

  # A cached expanded node. Active nodes form an intrinsic tree through stable
  # slot indices; removed nodes leave reusable free-list slots.
  ExpandedNode* = object
    cursor*: TreeCursor
    childIndex*: int
    depth*: int
    childCount*: int
    totalChildren*: int
    parent*: int
    firstChild*: int
    nextSibling*: int
    previousSibling*: int
    nextFree: int

  ExpandAllWork = object
    nextChild: TreeCursor
    parentIndex: int

  TreeTableExpansionChanged* = proc(cursor: TreeCursor, expanded: bool) {.gcsafe, raises: [].}
    ## Called with a cloned cursor when a node changes between collapsed and expanded.

  # Per-instance state for one tree table, kept in the builder's node storage.
  TreeTable* = ref object of UiNodeStorageData
    onExpansionChanged*: TreeTableExpansionChanged
      ## Optional hook (nil by default) invoked on the UI thread, after the table
      ## state has been updated, once per node that actually changes between
      ## collapsed and expanded. Covers `toggleNode`, `expandNode`, pending
      ## requests, keyboard and semantic expansion, `collapseAll`, `expandAll`,
      ## incremental expand-all and `restoreExpansionState`. The root's implicit
      ## initial expansion is not reported. When a collapsed node is expanded,
      ## remembered descendants that come back expanded are reported too; when a
      ## node is collapsed, its expanded descendants are reported as collapsed
      ## (parents before children). Expand-all only reports newly expanded nodes.
    pendingExpansionEvents: seq[tuple[cursor: TreeCursor, expanded: bool]]
    expandAllPrevious: Table[string, TreeCursor]
    cursor*: TreeCursor
    nodes*: seq[ExpandedNode]
    rootNode*: int
    freeNode: int
    expandedCount*: int
    nodeByKey: Table[string, int]
    rememberedExpansions: seq[TreeTableExpansionEntry]
    rememberedParentCounts: Table[string, int]
    lastExternalExpansionState: seq[TreeTableExpansionEntry]
    initialized*: bool
    pendingToggleCursor*: TreeCursor
    pendingExpandCursor: TreeCursor
    pendingSemanticExpansions: seq[tuple[cursor: TreeCursor, expanded: bool]]
    expandAllWork: seq[ExpandAllWork]
    expandingAll: bool
    walkCursor*: TreeCursor
    walkIndex*: int
    walkNode*: int # Index into TreeTable.nodes which is the walkCursors ExpandedNode or the parents ExpandedNode
    nodesIndex: int # Index into nodes where we currently are while rendering items
    renderedCursors*: seq[TreeCursor]
    searchFilter*: string
    scrollOffset*: Vec2
    rowRenderer: TreeTableRowRenderer
    alternatingRowBackground*: bool
    alternatingColorEven*: UiColor
    alternatingColorOdd*: UiColor
    hasCustomAlternatingColors*: bool
    highlightHoveredRow*: bool
    hoverColor*: UiColor
    hasCustomHoverColor*: bool
    indentationStep: float32
    focusRootId: UiNodeId
    focusCursors: Table[uint64, TreeCursor]
    focusCursorsInitialized: bool
    listStorage: UiDynamicVirtualListStorage
    pendingScrollCursor: TreeCursor
    hideRoot*: bool

  TreeTableRowRenderer* = proc(b: var UiBuilder, cursor: TreeCursor, index: int) {.nimcall, gcsafe, raises: [].}

  TreeTableOptions* = object
    ## Options for `treeTable`. All fields have sensible defaults; use
    ## `defaultTreeTableOptions()` or a struct literal and override what you need.
    columns*: seq[TableColumn]
      ## Per-logical-column sizing (logical 0 = combined indent+name, logical N>=1 = physical N+1).
      ## Same semantics as `widgets.tableColumn*` – Fixed/Fit/Fill/Proportional.
    hideRoot*: bool
      ## When true, the root is kept expanded but omitted from rendered rows.
    columnGap*: float32
      ## Gap between logical columns (also the gap between indent and name inside logical 0).
    showColumnLines*: bool
      ## When true, vertical separator lines are drawn between logical columns.
    columnLineThickness*: float32
      ## Thickness of the vertical lines (px). Clamped to >= 1.
    columnLineColor*: UiColor
      ## Color of the vertical lines. When `hasCustomLineColor` is false the theme's
      ## border color (`UiStyleIndexPanel` / `grayBorder`) is used.
    hasCustomLineColor*: bool
    showIndentationLines*: bool
      ## When true, one vertical line per indentation level (depth) is drawn inside
      ## the indent area. Lines span the full row height and thus connect across
      ## neighboring rows that share the same depth level.
    indentationLineThickness*: float32
      ## Thickness of indentation lines (px).
    indentationLineColor*: UiColor
      ## Color of indentation lines. Falls back to theme border color when not custom.
    hasCustomIndentationLineColor*: bool
    indentationStep*: float32
      ## Horizontal distance per depth level (default 20). The indent spacer is
      ## `depth * indentationStep` wide; each guide is drawn centered in its step.
    alternatingRowBackground*: bool
      ## When true, rows get alternating background colors (zebra stripes) for readability.
    alternatingColorEven*: UiColor
      ## Background for even rows (index % 2 == 0). Falls back to `UiStyleIndexRow`.
    alternatingColorOdd*: UiColor
      ## Background for odd rows (index % 2 == 1). Falls back to `UiStyleIndexRowAlt`.
    hasCustomAlternatingColors*: bool
    highlightHoveredRow*: bool
      ## When true, hovering a row highlights its full background.
    hoverColor*: UiColor
      ## Hover highlight. When custom, used verbatim; otherwise a theme hover
      ## color distinct from both alternating colors (`ButtonHover`).
    hasCustomHoverColor*: bool
    expandCollapseButtons*: bool

  TreeTableLayout* = object
    ## Internal layout payload passed as `userData` to `treeTableColumnLayout`.
    ## Mirrors `TreeTableOptions` but stores columns as an arena pointer for the layout pass.
    columnGap*: float32
    columnCount*: int
    columns*: ptr UncheckedArray[TableColumn]
    showColumnLines*: bool
    columnLineThickness*: float32
    columnLineColor*: UiColor
    hasCustomLineColor*: bool
    showIndentationLines*: bool
    indentationLineThickness*: float32
    indentationLineColor*: UiColor
    hasCustomIndentationLineColor*: bool
    indentationStep*: float32
    alternatingRowBackground*: bool
    alternatingColorEven*: UiColor
    alternatingColorOdd*: UiColor
    hasCustomAlternatingColors*: bool
    hoverColor*: UiColor
    hasCustomHoverColor*: bool

const treeTableBaseFontSize = 18.0'f32
const TreeTableExpandAllBudgetNanoseconds* = 4_000_000'i64
  ## Default time spent expanding tree-table items per frame.

func depth*(c: TreeCursor): int =
  ## Returns the cursor's depth below the root.
  c.path.len

proc defaultTreeTableOptions*(): TreeTableOptions =
  ## Creates the standard tree-table appearance and layout options.
  result = TreeTableOptions(
    columns: @[],
    hideRoot: false,
    columnGap: 4.0'f32,
    showColumnLines: false,
    columnLineThickness: 1.0'f32,
    columnLineColor: UiColor(r: 0, g: 0, b: 0, a: 0),
    hasCustomLineColor: false,
    showIndentationLines: false,
    indentationLineThickness: 1.0'f32,
    indentationLineColor: UiColor(r: 0, g: 0, b: 0, a: 0),
    hasCustomIndentationLineColor: false,
    indentationStep: 20.0'f32,
    alternatingRowBackground: false,
    alternatingColorEven: UiColor(r: 0, g: 0, b: 0, a: 0),
    alternatingColorOdd: UiColor(r: 0, g: 0, b: 0, a: 0),
    hasCustomAlternatingColors: false,
    highlightHoveredRow: true,
    hoverColor: UiColor(r: 0, g: 0, b: 0, a: 0),
    hasCustomHoverColor: false,
    expandCollapseButtons: true,
  )

proc initTreeTableOptions*(
    columns: openArray[TableColumn],
    columnGap: float32 = 4.0'f32,
    showColumnLines: bool = false,
    columnLineThickness: float32 = 1.0'f32,
    columnLineColor: UiColor = UiColor(r: 0, g: 0, b: 0, a: 0),
    hasCustomLineColor: bool = false,
    showIndentationLines: bool = false,
    indentationLineThickness: float32 = 1.0'f32,
    indentationLineColor: UiColor = UiColor(r: 0, g: 0, b: 0, a: 0),
    hasCustomIndentationLineColor: bool = false,
    indentationStep: float32 = 20.0'f32,
    alternatingRowBackground: bool = false,
    alternatingColorEven: UiColor = UiColor(r: 0, g: 0, b: 0, a: 0),
    alternatingColorOdd: UiColor = UiColor(r: 0, g: 0, b: 0, a: 0),
    hasCustomAlternatingColors: bool = false,
    highlightHoveredRow: bool = true,
    hoverColor: UiColor = UiColor(r: 0, g: 0, b: 0, a: 0),
    hasCustomHoverColor: bool = false,
    hideRoot: bool = false): TreeTableOptions =
  ## Creates options from explicit column, separator, indentation, and row colors.
  result = default(TreeTableOptions)
  result.columns = @columns
  result.hideRoot = hideRoot
  result.columnGap = columnGap
  result.showColumnLines = showColumnLines
  result.columnLineThickness = columnLineThickness
  result.columnLineColor = columnLineColor
  result.hasCustomLineColor = hasCustomLineColor or columnLineColor.a > 0.001'f32
  result.showIndentationLines = showIndentationLines
  result.indentationLineThickness = indentationLineThickness
  result.indentationLineColor = indentationLineColor
  result.hasCustomIndentationLineColor = hasCustomIndentationLineColor or indentationLineColor.a > 0.001'f32
  result.indentationStep = if indentationStep > 0.001'f32: indentationStep else: 20.0'f32
  result.alternatingRowBackground = alternatingRowBackground
  result.alternatingColorEven = alternatingColorEven
  result.alternatingColorOdd = alternatingColorOdd
  result.hasCustomAlternatingColors = hasCustomAlternatingColors or
    (alternatingColorEven.a > 0.001'f32 or alternatingColorOdd.a > 0.001'f32)
  result.highlightHoveredRow = highlightHoveredRow
  result.hoverColor = hoverColor
  result.hasCustomHoverColor = hasCustomHoverColor or hoverColor.a > 0.001'f32

proc emptyTreeCursor(): TreeCursor =
  new(result)

proc emptyTreeTableRowRenderer(b: var UiBuilder, cursor: TreeCursor, index: int)
    {.nimcall, gcsafe, raises: [].} =
  discard

proc newTreeTable*(cursor: TreeCursor): TreeTable =
  ## Creates tree-table storage with its required cursors and row renderer initialized.
  result = TreeTable(
    cursor: cursor,
    rootNode: -1,
    freeNode: -1,
    walkCursor: emptyTreeCursor(),
    rowRenderer: emptyTreeTableRowRenderer,
    listStorage: nil,
  )

proc getOrCreateStorage(b: var UiBuilder, node: ptr UiNode): TreeTable =
  ## Returns the editor state attached to `node`, creating it on first use.
  let existing = nodeStorageGet(b, node)
  if existing != nil:
    return cast[TreeTable](existing)
  var storage = newTreeTable(emptyTreeCursor())
  nodeStorage(b, node, storage)
  return storage

method clone*(c: TreeCursor): TreeCursor {.base, gcsafe, raises: [].} =
  ## Copies a cursor so callers can navigate without mutating the original.
  new(result)
  result.fieldName = c.fieldName
  result.index = c.index
  result.path = c.path

method cursorKey*(c: TreeCursor): string {.base, gcsafe, raises: [].} =
  ## Returns stable node identity used to preserve expansion state.
  ## Subtypes should override this, for example with a filesystem path.
  result = ""
  for pathIndex in 0 ..< c.path.len:
    result.add($c.path[pathIndex])
    result.add("/")

method moveNext*(c: TreeCursor, count: int = 1): bool {.base, gcsafe, raises: [].} =
  ## Moves to a later sibling and returns false when it does not exist.
  false

method movePrev*(c: TreeCursor, count: int = 1): bool {.base, gcsafe, raises: [].} =
  ## Moves to an earlier sibling and returns false when it does not exist.
  false

method childCount*(c: TreeCursor): int {.base, gcsafe, raises: [].} =
  ## Returns the number of direct children under the current node.
  0

method isExpandable*(c: TreeCursor): bool {.base, gcsafe, raises: [].} =
  ## Returns whether the node can be expanded. Override for lazily loaded
  ## nodes whose `childCount()` is still 0 until they are expanded.
  c.childCount() > 0

method enterChild*(c: TreeCursor): bool {.base, gcsafe, raises: [].} =
  ## Moves to the first child and returns false when the current node is a leaf.
  false

method exitChild*(c: TreeCursor): bool {.base, gcsafe, raises: [].} =
  ## Moves to the parent and returns false when already at the cursor root.
  false

method updatePath*(c: TreeCursor, path: seq[int]) {.base, gcsafe, raises: [].} =
  ## Replaces the positional path and keeps the sibling index synchronized.
  c.path = path
  c.index = if path.len > 0: path[^1] else: 0

method replacePathPrefix*(c: TreeCursor, oldPrefixLen: int, newPrefix: seq[int]) {.base, gcsafe, raises: [].} =
  ## Rebases after an ancestor moves while preserving the descendant suffix.
  if oldPrefixLen == newPrefix.len:
    for index in 0 ..< newPrefix.len:
      c.path[index] = newPrefix[index]
    c.index = if c.path.len > 0: c.path[^1] else: 0
    return

  let suffixLen = max(0, c.path.len - oldPrefixLen)
  var path = newSeq[int](newPrefix.len + suffixLen)
  for index in 0 ..< newPrefix.len:
    path[index] = newPrefix[index]
  for index in 0 ..< suffixLen:
    path[newPrefix.len + index] = c.path[oldPrefixLen + index]
  c.updatePath(path)

method resolveChild*(c: TreeCursor, child: TreeCursor): TreeCursor {.base, gcsafe, raises: [].} =
  ## Resolves `child` against the current children using its index only as a hint.
  ## Identity comes from cursorKey; indexed data sources should override this.
  prof("resolveChild")
  let childKey = child.cursorKey()
  var current = c.clone()
  if not current.enterChild():
    return nil

  if child.index > 0:
    var hinted = current.clone()
    if hinted.moveNext(child.index) and hinted.cursorKey() == childKey:
      return hinted

  while true:
    if current.cursorKey() == childKey:
      return current
    if not current.moveNext():
      return nil

method resolveChildKey*(c: TreeCursor, key: string, indexHint: int): TreeCursor {.base, gcsafe, raises: [].} =
  ## Resolves a child by stable key, using its previous index as a fast hint.
  prof("resolveChildKey")
  var current = c.clone()
  if not current.enterChild():
    return nil

  if indexHint > 0:
    var hinted = current.clone()
    if hinted.moveNext(indexHint) and hinted.cursorKey() == key:
      return hinted

  while true:
    if current.cursorKey() == key:
      return current
    if not current.moveNext():
      return nil

proc nodeIsExpanded(e: TreeTable, c: TreeCursor, startIndex: int): bool =
  ## Returns whether the cursor has an active expanded-node slot.
  prof("nodeIsExpanded")
  discard startIndex
  e.nodeByKey.hasKey(cursorKey(c))

proc stepForward(c: var TreeCursor, e: TreeTable, startIndex: int): bool =
  ## Advances to the next visible preorder row, descending only when expanded.
  prof("stepForward")
  if nodeIsExpanded(e, c, startIndex) and c.enterChild():
    return true
  while true:
    if c.moveNext():
      return true
    if not c.exitChild():
      return false
    if c.moveNext():
      return true

iterator expandedChildren*(e: TreeTable, nodeIndex: int): (int, ptr ExpandedNode) =
  ## Yields active expanded direct children in current sibling order.
  if nodeIndex >= 0 and nodeIndex < e.nodes.len:
    let cursor = e.nodes[nodeIndex].cursor
    if cursor != nil:
      var childIndex = e.nodes[nodeIndex].firstChild
      while childIndex >= 0:
        let nextIndex = e.nodes[childIndex].nextSibling
        yield (childIndex, e.nodes[childIndex].addr)
        childIndex = nextIndex

proc allocateExpandedNode(e: TreeTable, node: ExpandedNode): int =
  ## Allocates a stable slot, preferring the free list, and indexes its key.
  if e.freeNode >= 0:
    result = e.freeNode
    e.freeNode = e.nodes[result].nextFree
    e.nodes[result] = node
  else:
    result = e.nodes.len
    e.nodes.add(node)
  inc e.expandedCount
  e.nodeByKey[node.cursor.cursorKey()] = result

proc linkChild(e: TreeTable, parentIndex, nodeIndex: int) =
  ## Inserts a slot into its parent's child list in source sibling order.
  e.nodes[nodeIndex].parent = parentIndex
  var previousIndex = -1
  var currentIndex = e.nodes[parentIndex].firstChild
  while currentIndex >= 0 and e.nodes[currentIndex].childIndex < e.nodes[nodeIndex].childIndex:
    previousIndex = currentIndex
    currentIndex = e.nodes[currentIndex].nextSibling
  e.nodes[nodeIndex].previousSibling = previousIndex
  e.nodes[nodeIndex].nextSibling = currentIndex
  if previousIndex >= 0:
    e.nodes[previousIndex].nextSibling = nodeIndex
  else:
    e.nodes[parentIndex].firstChild = nodeIndex
  if currentIndex >= 0:
    e.nodes[currentIndex].previousSibling = nodeIndex

proc unlinkNode(e: TreeTable, nodeIndex: int) =
  ## Detaches a slot from its parent and siblings without releasing it.
  let parentIndex = e.nodes[nodeIndex].parent
  let previousIndex = e.nodes[nodeIndex].previousSibling
  let nextIndex = e.nodes[nodeIndex].nextSibling
  if previousIndex >= 0:
    e.nodes[previousIndex].nextSibling = nextIndex
  elif parentIndex >= 0:
    e.nodes[parentIndex].firstChild = nextIndex
  if nextIndex >= 0:
    e.nodes[nextIndex].previousSibling = previousIndex
  e.nodes[nodeIndex].parent = -1
  e.nodes[nodeIndex].previousSibling = -1
  e.nodes[nodeIndex].nextSibling = -1

proc releaseNode(e: TreeTable, nodeIndex: int) =
  ## Removes a key mapping and pushes the cleared slot onto the free list.
  e.nodeByKey.del(e.nodes[nodeIndex].cursor.cursorKey())
  e.nodes[nodeIndex] = ExpandedNode(
    parent: -1,
    firstChild: -1,
    nextSibling: -1,
    previousSibling: -1,
    nextFree: e.freeNode)
  e.freeNode = nodeIndex
  dec e.expandedCount

proc initializeTopology(e: TreeTable) =
  ## Resets expanded topology and lookup state to an empty initialized tree.
  e.initialized = true
  e.nodes.setLen(0)
  e.nodeByKey = initTable[string, int]()
  e.rememberedExpansions.setLen(0)
  e.rememberedParentCounts = initTable[string, int]()
  e.rootNode = -1
  e.freeNode = -1
  e.expandedCount = 0
  e.expandAllWork.setLen(0)
  e.expandingAll = false

proc queueExpansion(e: TreeTable, cursor: TreeCursor, expanded: bool) =
  if e.onExpansionChanged != nil:
    e.pendingExpansionEvents.add((cursor.clone(), expanded))

proc flushExpansionEvents(e: TreeTable) =
  ## Delivers queued notifications after the table state is consistent so the
  ## callback may safely call back into the table.
  if e.pendingExpansionEvents.len == 0:
    return
  let events = e.pendingExpansionEvents
  e.pendingExpansionEvents = @[]
  let callback = e.onExpansionChanged
  if callback == nil:
    return
  for event in events:
    callback(event.cursor, event.expanded)

proc expandedSnapshot(e: TreeTable): Table[string, TreeCursor] =
  ## Captures the expanded set for diffing; empty unless a callback is installed.
  result = initTable[string, TreeCursor]()
  if e.onExpansionChanged == nil:
    return
  if not e.initialized:
    result[e.cursor.cursorKey()] = e.cursor.clone()
    return
  for i in 0 ..< e.nodes.len:
    let cursor = e.nodes[i].cursor
    if cursor != nil:
      result[cursor.cursorKey()] = cursor.clone()

proc queueExpansionDiff(e: TreeTable, before: Table[string, TreeCursor], reportCollapsed: bool) =
  if e.onExpansionChanged == nil:
    return
  for i in 0 ..< e.nodes.len:
    let cursor = e.nodes[i].cursor
    if cursor != nil and not before.hasKey(cursor.cursorKey()):
      e.queueExpansion(cursor, true)
  if reportCollapsed:
    for key, cursor in before:
      if not e.nodeByKey.hasKey(key):
        e.queueExpansion(cursor, false)

proc addExpandedNode(e: TreeTable, cursor: TreeCursor, parentIndex: int): int =
  ## Caches a newly expanded cursor and links it below its expanded parent.
  let childCount = cursor.childCount()
  result = e.allocateExpandedNode(ExpandedNode(
    cursor: cursor.clone(),
    childIndex: cursor.index,
    depth: cursor.path.len,
    childCount: childCount,
    totalChildren: childCount,
    parent: parentIndex,
    firstChild: -1,
    nextSibling: -1,
    previousSibling: -1,
    nextFree: -1))
  if parentIndex >= 0:
    e.linkChild(parentIndex, result)
  else:
    e.rootNode = result

proc recomputeTotals(e: TreeTable) =
  ## Recomputes visible descendant totals bottom-up for all expanded slots.
  prof("recomputeTotals")
  if e.rootNode < 0:
    return
  var stack: seq[(int, bool)] = @[]
  stack.add((e.rootNode, false))
  while stack.len > 0:
    let (nodeIndex, visited) = stack.pop()
    if visited:
      var total = e.nodes[nodeIndex].childCount
      var childIndex = e.nodes[nodeIndex].firstChild
      while childIndex >= 0:
        total += e.nodes[childIndex].totalChildren
        childIndex = e.nodes[childIndex].nextSibling
      e.nodes[nodeIndex].totalChildren = total
    else:
      stack.add((nodeIndex, true))
      var childIndex = e.nodes[nodeIndex].firstChild
      while childIndex >= 0:
        stack.add((childIndex, false))
        childIndex = e.nodes[childIndex].nextSibling

proc removeExpandedSubtree(e: TreeTable, nodeIndex: int) =
  ## Unlinks a subtree and releases all of its slots to the free list.
  prof("removeExpandedSubtree")
  let removesRoot = nodeIndex == e.rootNode
  e.unlinkNode(nodeIndex)
  var stack = @[nodeIndex]
  while stack.len > 0:
    let removeIndex = stack.pop()
    var childIndex = e.nodes[removeIndex].firstChild
    while childIndex >= 0:
      let nextIndex = e.nodes[childIndex].nextSibling
      stack.add(childIndex)
      childIndex = nextIndex
    e.releaseNode(removeIndex)
  if removesRoot:
    e.rootNode = -1

iterator expandedSubtree(e: TreeTable, nodeIndex: int): int =
  ## Yields expanded descendants in preorder, excluding the supplied root slot.
  var currentIndex = e.nodes[nodeIndex].firstChild
  while currentIndex >= 0:
    yield currentIndex
    if e.nodes[currentIndex].firstChild >= 0:
      currentIndex = e.nodes[currentIndex].firstChild
      continue
    while currentIndex != nodeIndex and e.nodes[currentIndex].nextSibling < 0:
      currentIndex = e.nodes[currentIndex].parent
    if currentIndex == nodeIndex:
      break
    currentIndex = e.nodes[currentIndex].nextSibling

proc updateExpandedCursor(e: TreeTable, nodeIndex: int, cursor: TreeCursor) =
  ## Replaces a cached cursor and rebases descendants when its path changed.
  prof("updateExpandedCursor")
  let oldPath = e.nodes[nodeIndex].cursor.path
  let newPath = cursor.path
  if oldPath == newPath:
    e.nodes[nodeIndex].cursor = cursor
    e.nodes[nodeIndex].childIndex = cursor.index
    return

  for subtreeIndex in e.expandedSubtree(nodeIndex):
    e.nodes[subtreeIndex].cursor.replacePathPrefix(oldPath.len, newPath)
  e.nodes[nodeIndex].cursor = cursor
  e.nodes[nodeIndex].childIndex = cursor.index

proc findExpandedNode(e: TreeTable, key: string): int =
  ## Returns the active slot for a key, or -1 when it is not expanded.
  prof("findExpandedNode")
  if e.nodeByKey.hasKey(key): e.nodeByKey.getOrQuit(key) else: -1

proc findRememberedExpansion(e: TreeTable, parentKey, key: string): int =
  for index in 0 ..< e.rememberedExpansions.len:
    let entry = e.rememberedExpansions[index]
    if entry.parentKey == parentKey and entry.key == key:
      return index
  return -1

proc rememberExpansion(e: TreeTable, entry: TreeTableExpansionEntry) =
  let index = e.findRememberedExpansion(entry.parentKey, entry.key)
  if index >= 0:
    e.rememberedExpansions[index] = entry
  else:
    e.rememberedExpansions.add(entry)
    e.rememberedParentCounts[entry.parentKey] =
      e.rememberedParentCounts.getOrDefault(entry.parentKey, 0) + 1

proc forgetExpansion(e: TreeTable, parentKey, key: string) =
  let index = e.findRememberedExpansion(parentKey, key)
  if index >= 0:
    e.rememberedExpansions.delete(index)
    let remaining = e.rememberedParentCounts.getOrDefault(parentKey, 0) - 1
    if remaining <= 0:
      e.rememberedParentCounts.del(parentKey)
    else:
      e.rememberedParentCounts[parentKey] = remaining

proc rememberExpandedSubtree(e: TreeTable, nodeIndex: int, includeRoot: bool) =
  ## Preserves expansion edges before their source subtree becomes unavailable.
  var stack = @[nodeIndex]
  while stack.len > 0:
    let currentIndex = stack.pop()
    let node = e.nodes[currentIndex]
    if currentIndex != e.rootNode and (includeRoot or currentIndex != nodeIndex):
      let parentKey = e.nodes[node.parent].cursor.cursorKey()
      e.rememberExpansion(TreeTableExpansionEntry(
        parentKey: parentKey,
        key: node.cursor.cursorKey(),
        index: node.childIndex))
    var childIndex = node.firstChild
    while childIndex >= 0:
      stack.add(childIndex)
      childIndex = e.nodes[childIndex].nextSibling

proc restoreRememberedChildren(e: TreeTable, parentIndex: int): seq[int] =
  ## Reattaches only remembered direct children that have returned to the source.
  result = @[]
  let parentCursor = e.nodes[parentIndex].cursor.clone()
  let parentKey = parentCursor.cursorKey()
  if not e.rememberedParentCounts.hasKey(parentKey):
    return
  var index = 0
  while index < e.rememberedExpansions.len:
    let entry = e.rememberedExpansions[index]
    if entry.parentKey != parentKey:
      inc index
      continue
    let resolved = parentCursor.resolveChildKey(entry.key, entry.index)
    if resolved == nil:
      inc index
      continue
    if e.findExpandedNode(entry.key) < 0:
      result.add(e.addExpandedNode(resolved, parentIndex))
      e.queueExpansion(resolved, true)
    else:
      let expandedIndex = e.findExpandedNode(entry.key)
      if expandedIndex >= 0:
        e.nodes[expandedIndex].childIndex = resolved.index
        e.nodes[expandedIndex].cursor = resolved
    e.forgetExpansion(parentKey, entry.key)

proc refreshNode(e: TreeTable, cursor: TreeCursor): int =
  ## Refreshes one expanded node and restores any newly available saved descendants.
  prof("refreshNode")
  let nodeIndex = e.findExpandedNode(cursor.cursorKey())
  if nodeIndex < 0:
    return -1

  var pending = @[nodeIndex]
  while pending.len > 0:
    let currentIndex = pending.pop()
    if currentIndex < 0 or currentIndex >= e.nodes.len or
        e.nodes[currentIndex].cursor == nil:
      continue
    let currentCursor = if currentIndex == nodeIndex: cursor.clone()
      else: e.nodes[currentIndex].cursor.clone()
    e.updateExpandedCursor(currentIndex, currentCursor)
    e.nodes[currentIndex].childCount = currentCursor.childCount()
    var expandedChildIndex = e.nodes[currentIndex].firstChild
    while expandedChildIndex >= 0:
      let nextExpandedChild = e.nodes[expandedChildIndex].nextSibling
      let resolved = currentCursor.resolveChild(e.nodes[expandedChildIndex].cursor)
      if resolved == nil:
        e.rememberExpandedSubtree(expandedChildIndex, includeRoot = true)
        e.removeExpandedSubtree(expandedChildIndex)
      else:
        let oldChildIndex = e.nodes[expandedChildIndex].childIndex
        e.updateExpandedCursor(expandedChildIndex, resolved)
        if e.nodes[expandedChildIndex].childIndex != oldChildIndex:
          e.unlinkNode(expandedChildIndex)
          e.linkChild(currentIndex, expandedChildIndex)
      expandedChildIndex = nextExpandedChild
    for restoredIndex in e.restoreRememberedChildren(currentIndex):
      pending.add(restoredIndex)
  return nodeIndex

proc expansionState*(e: TreeTable): seq[TreeTableExpansionEntry] =
  ## Returns active and temporarily missing expansion edges in tree order.
  result = @[]
  if not e.initialized:
    return
  var seenKeys = initTable[string, bool]()
  if e.rootNode < 0 and not e.hideRoot:
    result.add(TreeTableExpansionEntry(
      parentKey: "",
      key: e.cursor.cursorKey(),
      index: -1))
    seenKeys[e.cursor.cursorKey()] = true
  if e.rootNode >= 0:
    for nodeIndex in e.expandedSubtree(e.rootNode):
      let node = e.nodes[nodeIndex]
      let parentKey = e.nodes[node.parent].cursor.cursorKey()
      result.add(TreeTableExpansionEntry(
        parentKey: parentKey,
        key: node.cursor.cursorKey(),
        index: node.childIndex))
      seenKeys[node.cursor.cursorKey()] = true
  for entryIndex in 0..<e.rememberedExpansions.len:
    let entry {.cursor.} = e.rememberedExpansions[entryIndex]
    if not seenKeys.hasKey(entry.key):
      result.add(entry)
      seenKeys[entry.key] = true

proc sameExpansionState(a, b: openArray[TreeTableExpansionEntry]): bool =
  if a.len != b.len:
    return false
  for index in 0 ..< a.len:
    if a[index].parentKey != b[index].parentKey or
        a[index].key != b[index].key or a[index].index != b[index].index:
      return false
  return true

proc restoreExpansionState*(e: TreeTable, state: openArray[TreeTableExpansionEntry]) =
  ## Replaces expansion state and restores every currently resolvable edge.
  let before = e.expandedSnapshot()
  let queuedBefore = e.pendingExpansionEvents.len
  e.initializeTopology()
  e.rememberedExpansions.setLen(0)
  var rootCollapsed = false
  for entry in state:
    if entry.parentKey.len == 0 and entry.index < 0 and
        entry.key == e.cursor.cursorKey():
      rootCollapsed = true
    else:
      e.rememberExpansion(entry)
  if not rootCollapsed or e.hideRoot:
    discard e.addExpandedNode(e.cursor, -1)
    discard e.refreshNode(e.cursor.clone())
  e.recomputeTotals()
  if e.onExpansionChanged != nil:
    e.pendingExpansionEvents.setLen(queuedBefore)
    e.queueExpansionDiff(before, reportCollapsed = true)
    e.flushExpansionEvents()

proc refreshRenderedNode*(e: TreeTable, cursor: TreeCursor) =
  ## Refreshes cached expansion bookkeeping for one row rendered this frame.
  prof("refreshRenderedNode")
  discard e.refreshNode(cursor)
  e.recomputeTotals()
  e.flushExpansionEvents()

proc refreshRenderedNodes*(e: TreeTable, rootAlreadyRefreshed = false) =
  ## Validates retained visible cursors and their ancestors without scanning
  ## unrelated branches.
  prof("refreshRenderedNodes")
  var refreshedIndexes = initTable[string, int]()
  if rootAlreadyRefreshed and e.rootNode >= 0:
    let rootKey = e.nodes[e.rootNode].cursor.cursorKey()
    refreshedIndexes[rootKey] = e.rootNode
  for renderedIndex in 0 ..< e.renderedCursors.len:
    let renderedCursor = e.renderedCursors[renderedIndex]
    var chain: seq[TreeCursor] = @[]
    var chainCursor = renderedCursor.clone()
    var refreshedAncestorIndex = -1
    block:
      prof("cursorChain")
      chain.add(chainCursor.clone())
      while chainCursor.exitChild():
        chain.add(chainCursor.clone())
        if refreshedIndexes.len > 0:
          let ancestorKey = chainCursor.cursorKey()
          let ancestorIndex = refreshedIndexes.getOrDefault(ancestorKey, -1)
          if ancestorIndex >= 0 and ancestorIndex < e.nodes.len and
              e.nodes[ancestorIndex].cursor != nil and
              e.nodes[ancestorIndex].cursor.cursorKey() == ancestorKey:
            refreshedAncestorIndex = ancestorIndex
            break

    if chain.len == 0 or
        (refreshedAncestorIndex < 0 and
          chain[^1].cursorKey() != e.cursor.cursorKey()):
      continue

    prof("loop")
    var current = if refreshedAncestorIndex >= 0:
      e.nodes[refreshedAncestorIndex].cursor.clone()
    else:
      e.cursor.clone()
    var expandedNodeIndex = if refreshedAncestorIndex >= 0:
      refreshedAncestorIndex
    else:
      e.rootNode
    for chainIndex in countdown(chain.high, 0):
      prof("body")
      let currentKey = current.cursorKey()
      let refreshedIndex = refreshedIndexes.getOrDefault(currentKey, -1)
      if refreshedIndex < 0:
        expandedNodeIndex = e.refreshNode(current)
        if expandedNodeIndex < 0:
          break
        refreshedIndexes[currentKey] = expandedNodeIndex
      else:
        if refreshedIndex < e.nodes.len and
            e.nodes[refreshedIndex].cursor != nil and
            e.nodes[refreshedIndex].cursor.cursorKey() == currentKey:
          expandedNodeIndex = refreshedIndex
        else:
          expandedNodeIndex = e.findExpandedNode(currentKey)
          if expandedNodeIndex >= 0:
            refreshedIndexes[currentKey] = expandedNodeIndex
        if expandedNodeIndex < 0:
          break
      if chainIndex == 0:
        break
      let expectedChild = chain[chainIndex - 1]
      let expectedKey = expectedChild.cursorKey()
      var linkedChildIndex = refreshedIndexes.getOrDefault(expectedKey, -1)
      if linkedChildIndex < 0:
        linkedChildIndex = e.findExpandedNode(expectedKey)
      if linkedChildIndex >= 0 and
          linkedChildIndex < e.nodes.len and
          e.nodes[linkedChildIndex].cursor != nil and
          e.nodes[linkedChildIndex].cursor.cursorKey() == expectedKey and
          e.nodes[linkedChildIndex].parent == expandedNodeIndex:
        current = e.nodes[linkedChildIndex].cursor.clone()
        expandedNodeIndex = linkedChildIndex
        continue

      let resolved = current.resolveChild(expectedChild)
      if resolved == nil:
        break
      current = resolved
      expandedNodeIndex = -1
      if chainIndex > 1:
        break
  e.recomputeTotals()
  e.flushExpansionEvents()

proc seek*(e: TreeTable, targetRow: int): bool =
  ## Positions the frame walk cursor at a visible row using cached subtree totals.
  prof("seek")
  assert e.walkIndex == 0

  e.walkCursor = e.cursor.clone()
  e.walkIndex = 0
  e.walkNode = e.rootNode
  var targetChild = 0
  if targetRow > 0:
    var done = false
    while not done:
      done = true
      var totalChildrenBefore = 0
      var hasChildren = false
      for (i, n) in e.expandedChildren(e.walkNode):
        hasChildren = true
        let childOffset = n.childIndex + 1 + totalChildrenBefore
        if targetRow < e.walkIndex + childOffset:
          done = true
          targetChild = targetRow - (e.walkIndex + totalChildrenBefore + 1)
          break
        elif targetRow <= e.walkIndex + childOffset + n.totalChildren:
          e.walkCursor = n.cursor.clone()
          e.walkNode = i
          e.walkIndex += childOffset
          done = e.walkIndex == targetRow
          targetChild = targetRow - e.walkIndex - 1
          break
        else:
          totalChildrenBefore += n.totalChildren
          targetChild = targetRow - (e.walkIndex + childOffset + n.totalChildren) + n.childIndex

      if not hasChildren:
        targetChild = targetRow - e.walkIndex - 1

    # Step the remaining (usually short) distance from the anchor to the target.
    if e.walkIndex < targetRow:
      prof("slow step")
      if not e.walkCursor.enterChild():
        echo "failed to enter child ", e.walkIndex, " < ", targetRow, ", ", targetChild
        e.walkIndex = targetRow
        return false
      inc e.walkIndex
      if targetChild > 0:
        if not e.walkCursor.moveNext(targetChild):
          return false
  e.walkIndex = targetRow
  return true

func isAncestorPath*(a, b: seq[int]): bool =
  ## Returns whether `a` is a strict ancestor path of `b`.
  if a.len >= b.len:
    return false
  for i in 0 ..< a.len:
    if a[i] != b[i]:
      return false
  return true

func preorderLess*(a, b: TreeCursor): bool =
  ## Returns whether `a` precedes `b` in a preorder traversal.
  let n = min(a.path.len, b.path.len)
  for i in 0 ..< n:
    if a.path[i] != b.path[i]:
      return a.path[i] < b.path[i]
  return a.path.len < b.path.len

proc toggleNode*(e: var TreeTable, cursor: TreeCursor) =
  ## Toggles expansion while preserving stable slots and linked logical order.
  prof("toggleNode")
  if e.hideRoot and cursor.cursorKey() == e.cursor.cursorKey():
    if not e.initialized:
      e.initializeTopology()
    if e.rootNode < 0:
      discard e.addExpandedNode(e.cursor, -1)
    return
  e.expandAllWork.setLen(0)
  e.expandingAll = false
  if not e.initialized:
    e.initialized = true
    e.initializeTopology()
  let key = cursorKey(cursor)
  let idx = e.findExpandedNode(key)
  if idx >= 0:
    let parentKey = if e.nodes[idx].parent >= 0:
      e.nodes[e.nodes[idx].parent].cursor.cursorKey()
    else:
      ""
    e.forgetExpansion(parentKey, key)
    e.rememberExpandedSubtree(idx, includeRoot = false)
    e.queueExpansion(e.nodes[idx].cursor, false)
    if e.onExpansionChanged != nil:
      for descendantIndex in e.expandedSubtree(idx):
        e.queueExpansion(e.nodes[descendantIndex].cursor, false)
    e.removeExpandedSubtree(idx)
  else:
    var parentIndex = -1
    var resolvedCursor = cursor.clone()
    var parentKey = ""
    if cursor.path.len > 0:
      var parentCursor = cursor.clone()
      if not parentCursor.exitChild():
        return
      parentKey = parentCursor.cursorKey()
      parentIndex = e.findExpandedNode(parentCursor.cursorKey())
      if parentIndex < 0:
        return
      resolvedCursor = parentCursor.resolveChild(cursor)
      if resolvedCursor == nil:
        return
    e.forgetExpansion(parentKey, key)
    let expandedIndex = e.addExpandedNode(resolvedCursor, parentIndex)
    e.queueExpansion(resolvedCursor, true)
    discard e.refreshNode(e.nodes[expandedIndex].cursor.clone())
  e.recomputeTotals()
  e.flushExpansionEvents()

proc expandNode*(e: TreeTable, cursor: TreeCursor) =
  ## Expands one node if needed while preserving already-expanded descendants.
  e.expandAllWork.setLen(0)
  e.expandingAll = false
  if not e.initialized:
    e.initializeTopology()
    discard e.addExpandedNode(e.cursor, -1)
  if e.findExpandedNode(cursor.cursorKey()) >= 0:
    return
  var parentIndex = -1
  var resolvedCursor = cursor.clone()
  if cursor.path.len > 0:
    var parentCursor = cursor.clone()
    if not parentCursor.exitChild():
      return
    parentIndex = e.findExpandedNode(parentCursor.cursorKey())
    if parentIndex < 0:
      return
    resolvedCursor = parentCursor.resolveChild(cursor)
    if resolvedCursor == nil:
      return
    e.forgetExpansion(parentCursor.cursorKey(), cursor.cursorKey())
  let expandedIndex = e.addExpandedNode(resolvedCursor, parentIndex)
  e.queueExpansion(resolvedCursor, true)
  discard e.refreshNode(e.nodes[expandedIndex].cursor.clone())
  e.recomputeTotals()
  e.flushExpansionEvents()

proc scrollToCursor*(e: TreeTable, cursor: TreeCursor) =
  ## Centers the row of `cursor` once it is visible (all its ancestors are expanded) and the list has been
  ## laid out. Applied when the table is built next.
  e.pendingScrollCursor = cursor.clone()

proc requestTreeTableExpand*(b: var UiBuilder, cursor: TreeCursor): bool {.raises: [].} =
  ## Queues expansion on the nearest tree table owning the current deferred row.
  for storage in b.nodeStorageParents():
    if storage of TreeTable:
      TreeTable(storage).pendingExpandCursor = cursor.clone()
      return true
  return false

proc requestTreeTableToggle*(b: var UiBuilder, cursor: TreeCursor): bool {.raises: [].} =
  ## Queues an expand/collapse toggle on the nearest tree table owning the current deferred row.
  for storage in b.nodeStorageParents():
    if storage of TreeTable:
      TreeTable(storage).pendingToggleCursor = cursor.clone()
      return true
  return false

proc isTreeTableExpanded*(b: var UiBuilder, cursor: TreeCursor): bool {.raises: [].} =
  ## Returns whether the cursor is expanded in the nearest tree table owning the current deferred row.
  for storage in b.nodeStorageParents():
    if storage of TreeTable:
      return TreeTable(storage).nodeByKey.hasKey(cursor.cursorKey())
  return false

proc ensureNodes(e: var TreeTable) =
  ## Seeds expanded-node storage with only the root on first use.
  if e.initialized:
    return
  e.initialized = true
  e.initializeTopology()
  discard e.addExpandedNode(e.cursor, -1)

proc collapseAll*(e: var TreeTable) =
  ## Collapses the tree back to the root while keeping storage initialized.
  e.expandAllWork.setLen(0)
  e.expandingAll = false
  e.rememberedExpansions.setLen(0)
  e.rememberedParentCounts = initTable[string, int]()
  if e.rootNode < 0:
    let wasInitialized = e.initialized
    e.initializeTopology()
    discard e.addExpandedNode(e.cursor, -1)
    if wasInitialized:
      e.queueExpansion(e.cursor, true)
      e.flushExpansionEvents()
    return
  if e.onExpansionChanged != nil:
    for nodeIndex in e.expandedSubtree(e.rootNode):
      e.queueExpansion(e.nodes[nodeIndex].cursor, false)
  var childIndex = e.nodes[e.rootNode].firstChild
  while childIndex >= 0:
    let nextIndex = e.nodes[childIndex].nextSibling
    e.removeExpandedSubtree(childIndex)
    childIndex = nextIndex
  e.nodes[e.rootNode].cursor = e.cursor.clone()
  e.nodes[e.rootNode].childIndex = e.cursor.index
  e.nodes[e.rootNode].childCount = e.cursor.childCount()
  e.nodes[e.rootNode].totalChildren = e.nodes[e.rootNode].childCount
  e.flushExpansionEvents()

proc countVisible(e: TreeTable): int =
  ## Returns the root plus all visible descendants of expanded nodes.
  let total = if e.rootNode < 0: 1 else: 1 + e.nodes[e.rootNode].totalChildren
  if e.hideRoot: max(0, total - 1) else: total

proc treeFocusId(e: TreeTable, cursor: TreeCursor): UiNodeId =
  e.focusRootId.deriveNodeId("tree-table-row:" & cursor.cursorKey())

proc visibleRowIndex(e: TreeTable, cursor: TreeCursor): int =
  ## Resolves a visible cursor to its preorder row using expanded subtree totals.
  if cursor.path.len == 0:
    return if e.hideRoot: -1 else: 0
  if e.rootNode < 0:
    return -1
  result = 0
  var parentIndex = e.rootNode
  for depthIndex in 0 ..< cursor.path.len:
    if parentIndex < 0:
      return -1
    let childPosition = cursor.path[depthIndex]
    result += childPosition + 1
    var nextParentIndex = -1
    for (childIndex, childNode) in e.expandedChildren(parentIndex):
      if childNode.childIndex < childPosition:
        result += childNode.totalChildren
      elif childNode.childIndex == childPosition:
        nextParentIndex = childIndex
        break
      else:
        break
    if depthIndex < cursor.path.high:
      parentIndex = nextParentIndex
  if e.hideRoot:
    dec result

proc focusScopeId(e: TreeTable, cursor: TreeCursor): UiNodeId =
  if cursor.path.len == 0:
    return e.focusRootId
  var parent = cursor.clone()
  if parent.exitChild():
    return e.treeFocusId(parent)
  e.focusRootId

proc registerFocusScopes(b: var UiBuilder, e: TreeTable, cursor: TreeCursor) =
  ## Materializes the expanded ancestor scope chain for a visible row.
  var chain = @[cursor.clone()]
  var ancestor = cursor.clone()
  while ancestor.exitChild():
    chain.add(ancestor.clone())
  var parentScopeId = e.focusRootId
  for chainIndex in countdown(chain.high, 0):
    let scopeCursor = chain[chainIndex]
    if e.findExpandedNode(scopeCursor.cursorKey()) >= 0:
      let scopeId = e.treeFocusId(scopeCursor)
      b.registerFocusScope(scopeId, parentScopeId)
      parentScopeId = scopeId

proc registerFocusTarget(b: var UiBuilder, e: TreeTable, cursor: TreeCursor): UiNodeId =
  result = e.treeFocusId(cursor)
  e.focusCursors[result.nodeIdValue()] = cursor.clone()
  discard b.registerFocusItem(
    result,
    -1,
    e.focusScopeId(cursor),
    {FocusTabStop},
    e.visibleRowIndex(cursor))

proc nextVisibleCursor(e: TreeTable, cursor: TreeCursor): TreeCursor =
  ## Returns the next row in the same visible preorder used by Tab traversal.
  var current = cursor.clone()
  if e.nodeIsExpanded(current, 0) and current.enterChild():
    return current
  while true:
    if current.moveNext():
      return current
    if not current.exitChild():
      return nil

proc previousVisibleCursor(e: TreeTable, cursor: TreeCursor): TreeCursor =
  ## Returns the previous row in the same visible preorder used by Tab traversal.
  var current = cursor.clone()
  if not current.movePrev():
    if current.exitChild():
      if e.hideRoot and current.path.len == 0:
        return nil
      return current
    return nil
  while e.nodeIsExpanded(current, 0):
    var child = current.clone()
    if not child.enterChild():
      break
    while child.moveNext():
      discard
    current = child
  return current

proc expandAll*(e: TreeTable) =
  ## Expands every expandable node and builds the linked topology in preorder.
  let before = e.expandedSnapshot()
  e.initializeTopology()
  let rootIndex = e.addExpandedNode(e.cursor, -1)
  var stack: seq[(TreeCursor, int)] = @[]
  stack.add((e.cursor.clone(), rootIndex))
  while stack.len > 0:
    let (cursor, parentIndex) = stack.pop()
    let childCount = cursor.childCount()
    if childCount > 0:
      var child = cursor.clone()
      if child.enterChild():
        while true:
          if child.isExpandable():
            let childNodeIndex = e.addExpandedNode(child, parentIndex)
            stack.add((child.clone(), childNodeIndex))
          if not child.moveNext():
            break
  e.recomputeTotals()
  e.queueExpansionDiff(before, reportCollapsed = false)
  e.flushExpansionEvents()

proc startExpandAll*(e: TreeTable) =
  ## Starts a resumable expansion from the root, replacing current expansion state.
  e.expandAllPrevious = e.expandedSnapshot()
  e.initializeTopology()
  let rootIndex = e.addExpandedNode(e.cursor, -1)
  if e.onExpansionChanged != nil and
      not e.expandAllPrevious.hasKey(e.cursor.cursorKey()):
    e.queueExpansion(e.cursor, true)
  var firstChild = e.cursor.clone()
  if firstChild.enterChild():
    e.expandAllWork.add(ExpandAllWork(
      nextChild: firstChild,
      parentIndex: rootIndex))
  e.expandingAll = e.expandAllWork.len > 0
  if not e.expandingAll:
    e.expandAllPrevious = initTable[string, TreeCursor]()
  e.flushExpansionEvents()

proc isExpandingAll*(e: TreeTable): bool =
  ## Returns whether an incremental expand-all traversal has unfinished work.
  e.expandingAll

proc continueExpandAll*(e: TreeTable,
  budgetNanoseconds = TreeTableExpandAllBudgetNanoseconds): bool =
  ## Expands nodes until the monotonic time budget expires and returns whether work remains.
  if not e.expandingAll:
    return false
  let started = getMonoTime()
  while e.expandAllWork.len > 0:
    let workIndex = e.expandAllWork.high
    var nextChild = e.expandAllWork[workIndex].nextChild
    if nextChild == nil:
      quit "expand-all work item has no next child"
    let child = nextChild.clone()
    let parentIndex = e.expandAllWork[workIndex].parentIndex
    if not nextChild.moveNext():
      e.expandAllWork.setLen(workIndex)
    else:
      e.expandAllWork[workIndex].nextChild = nextChild

    if child.isExpandable():
      let childIndex = e.addExpandedNode(child, parentIndex)
      if e.onExpansionChanged != nil and
          not e.expandAllPrevious.hasKey(child.cursorKey()):
        e.queueExpansion(child, true)
      var ancestorIndex = parentIndex
      while ancestorIndex >= 0:
        e.nodes[ancestorIndex].totalChildren += e.nodes[childIndex].childCount
        ancestorIndex = e.nodes[ancestorIndex].parent
      var grandchild = child.clone()
      if grandchild.enterChild():
        e.expandAllWork.add(ExpandAllWork(
          nextChild: grandchild,
          parentIndex: childIndex))

    if budgetNanoseconds >= 0 and
        (getMonoTime() - started).inNanoseconds >= budgetNanoseconds:
      break

  e.expandingAll = e.expandAllWork.len > 0
  if not e.expandingAll:
    e.expandAllPrevious = initTable[string, TreeCursor]()
  e.flushExpansionEvents()
  e.expandingAll

proc buildChevronDeferred(b: var UiBuilder, nodeIdx: int, userData: int) =
  ## Builds the deferred chevron; userData selects expanded/down or collapsed/right.
  let arena = b.frame.arena
  if arena == nil:
    return
  if nodeIdx < 0 or nodeIdx >= b.frame.nodes.len:
    return
  let n = b.frame.nodes[nodeIdx].addr
  let size = n.size
  if size.x <= 0.0'f32 or size.y <= 0.0'f32:
    return
  let inset = 2.0'f32
  let style = b.nodeStyle(n)
  let innerPos = vec2(inset, inset) - vec2(style[].paddingX, style[].paddingY)
  let innerSize = vec2(max(0.0'f32, size.x - inset * 2.0'f32), max(0.0'f32, size.y - inset * 2.0'f32))
  if innerSize.x <= 0.0'f32 or innerSize.y <= 0.0'f32:
    return
  let dir = if userData == 1: vec2(0.0'f32, 1.0'f32) else: vec2(1.0'f32, 0.0'f32)
  let color = b.themeTextStyle(UiStyleIndexDefaultText)[].textColor
  let (data, count) = buildChevronVertices(arena, innerPos, innerSize, dir, color,
    antialiasMeshWidth = b.antialiasMeshWidth)
  if data == nil or count == 0:
    return
  var cmds = arena[].allocEmptyArray(1, UiRenderCommand)
  if cmds.data == nil:
    return
  cmds.add UiRenderCommand(
    kind: CmdRawVertices,
    vertexData: data,
    vertexCount: count.int32,
    vertexCoordinatesLocal: true,
    color: color,
  )
  b.withParent(nodeIdx):
    discard b.customRenderCommands(cmds)

proc treeTableField*(b: var UiBuilder; e: var TreeTable, index: int) {.gcsafe.} =
  ## Renders one row with indentation, expansion control, background, and cells.
  prof("treeTableField")
  let hasChildren = e.walkCursor.isExpandable()
  var isExpanded = hasChildren and nodeIsExpanded(e, e.walkCursor, 0)

  # Alternating row background (zebra) – drawn first so hover can override.
  if e.alternatingRowBackground:
    let isOdd = (index mod 2) == 1
    let bg = if isOdd:
      if e.hasCustomAlternatingColors: e.alternatingColorOdd
      else: b.themeStyle(UiStyleIndexRowAlt)[].fillColor
    else:
      if e.hasCustomAlternatingColors: e.alternatingColorEven
      else: b.themeStyle(UiStyleIndexRow)[].fillColor
    discard b.fillBackground().backgroundColor(bg)

  let hovered = b.wasHovered(includeChildren = true)
  if e.highlightHoveredRow and hovered:
    let hoverBg = if e.hasCustomHoverColor: e.hoverColor
      else: b.themeStyle(UiStyleIndexMenuItemHover)[].fillColor
    discard b.fillBackground().backgroundColor(hoverBg)

  # current node is table row, each node created here is one column

  b.debugName("tree-table-row")
  let rowNodeId = b.currentNode.id
  discard b.semanticRole(SemanticTreeItem)
  if hasChildren:
    discard b.semanticState(
      if isExpanded: {SemanticExpanded} else: {SemanticCollapsed})
    discard b.semanticActions({SemanticActivate, SemanticExpand, SemanticCollapse})
    let wasExpanded = isExpanded
    discard b.applySemanticExpanded(rowNodeId, isExpanded, activate = true)
    if wasExpanded != isExpanded:
      var foundPending = false
      let cursorKey = e.walkCursor.cursorKey()
      for pendingIndex in 0 ..< e.pendingSemanticExpansions.len:
        let pending {.cursor.} = e.pendingSemanticExpansions[pendingIndex]
        if pending.cursor.cursorKey() == cursorKey:
          e.pendingSemanticExpansions[pendingIndex].expanded = isExpanded
          foundPending = true
          break
      if not foundPending:
        e.pendingSemanticExpansions.add((e.walkCursor.clone(), isExpanded))
  discard b.fitY()
  if b.backendType == UiBackendType.Terminal:
    discard b.gap(1).padding(0)
  else:
    discard b.gapRelative(4.0'f32 / treeTableBaseFontSize)
      .paddingYRelative(2.0'f32 / treeTableBaseFontSize)

  let rowFocusId = e.treeFocusId(e.walkCursor)
  e.focusCursors[rowFocusId.nodeIdValue()] = e.walkCursor.clone()
  b.registerFocusScopes(e, e.walkCursor)
  discard b.registerFocusItem(
    rowFocusId,
    b.currentNodeIndex,
    e.focusScopeId(e.walkCursor),
    {FocusTabStop},
    index)

  var targetCursor = e.previousVisibleCursor(e.walkCursor)
  if targetCursor != nil:
    b.focusNavigationTarget(rowFocusId, NavUp, b.registerFocusTarget(e, targetCursor))
  targetCursor = e.nextVisibleCursor(e.walkCursor)
  if targetCursor != nil:
    b.focusNavigationTarget(rowFocusId, NavDown, b.registerFocusTarget(e, targetCursor))
  targetCursor = e.walkCursor.clone()
  if targetCursor.movePrev():
    b.shiftFocusNavigationTarget(rowFocusId, NavUp, b.registerFocusTarget(e, targetCursor))
  targetCursor = e.walkCursor.clone()
  if targetCursor.moveNext():
    b.shiftFocusNavigationTarget(rowFocusId, NavDown, b.registerFocusTarget(e, targetCursor))
  if not isExpanded:
    targetCursor = e.walkCursor.clone()
    if targetCursor.exitChild():
      if not e.hideRoot or targetCursor.path.len > 0:
        b.focusNavigationTarget(rowFocusId, NavLeft, b.registerFocusTarget(e, targetCursor))
  targetCursor = e.walkCursor.clone()
  if isExpanded and targetCursor.enterChild():
    b.focusNavigationTarget(rowFocusId, NavRight, b.registerFocusTarget(e, targetCursor))

  var focusInsideRow = false
  if b.focusedNode != noneNodeId() and b.focusedNode != rowFocusId:
    var idx = b.previousNodeIndex(b.focusedNode)
    while idx >= 0 and idx < b.previousFrame.nodes.len:
      if b.previousFrame.nodes[idx].id == rowNodeId:
        focusInsideRow = true
        break
      idx = int(b.previousFrame.nodes[idx].parent)
  if b.wasClicked(includeChildren = true) and not focusInsideRow:
    discard b.requestFocus(rowFocusId)
  if b.focusedNode == rowFocusId:
    discard b.focusHighlightDelayed(rowFocusId)

  b.layoutHorizontal:
    discard b.fit()
    if b.backendType == UiBackendType.Terminal:
      discard b.gap(1)
    else:
      discard b.gapRelative(2.0'f32 / treeTableBaseFontSize)
    b.node:
      let rootDepth = if e.hideRoot: 1 else: 0
      discard b.sizeRelative(
        max(0, e.walkCursor.depth - rootDepth).float32 *
          e.indentationStep / treeTableBaseFontSize,
        1.0'f32 / treeTableBaseFontSize)
    b.node:
      b.debugName("symbol")
      # Decorative chevron; the expansion state is reported by the row.
      discard b.semanticHidden()
      if b.backendType == UiBackendType.Terminal:
        discard b.size(1.0'f32, 1.0'f32).alignCenter()
      else:
        discard b.size(14.0'f32, 14.0'f32).alignCenter()
      if hasChildren:
        if b.wasClicked(includeChildren = true):
          e.pendingToggleCursor = e.walkCursor.clone()
        if b.backendType == UiBackendType.Terminal:
          discard b.copyTextStyleIndex(UiStyleIndexDefaultText)
          discard b.text(if isExpanded: "▾" else: "▸")
        else:
          # Chevron mesh points right when collapsed and down when expanded.
          discard b.deferBuild(buildChevronDeferred, if isExpanded: 1 else: 0)

  prof("rowRenderer")
  onRaiseQuit(e.rowRenderer(b, e.walkCursor, index))

iterator tableCells(b: UiBuilder, rowIdx: int): int =
  ## Yields direct row children that participate in tree-table column layout.
  for childIdx in b.children(rowIdx):
    let flags = b.frame.nodes[childIdx].flags
    if AnchorX notin flags and AnchorY notin flags:
      yield childIdx

proc tableCellCount(b: UiBuilder, rowIdx: int): int =
  ## Counts direct row children that participate in tree-table column layout.
  result = 0
  for childIdx in b.tableCells(rowIdx):
    discard childIdx
    inc result

proc treeTableColumnLayout(b: var UiBuilder, nodeIdx: int, userData: int) {.raises: [].} =
  ## Aligns visible row children into table columns and draws optional guides.
  ## Physical indentation and name cells form logical column zero; later cells
  ## map one-to-one to logical columns. Explicit specs support fixed, fit, fill,
  ## and proportional widths; zero userData selects the legacy fit-only layout.
  prof "treeTableColumnLayout"
  if nodeIdx < 0 or nodeIdx >= b.frame.nodes.len:
    return
  let n = b.frame.nodes[nodeIdx].addr
  let baseGap = b.nodeGap(n)
  let nodeStyle = b.nodeStyle(n)
  let contentW = max(0.0'f32, n.size.x - nodeStyle.paddingX * 2.0'f32)

  # -------------------------------------------------------------------------
  # No spec – legacy Fit-only path (backwards compatible)
  # -------------------------------------------------------------------------
  if userData == 0:
    var colWidths: seq[float32] = @[0.0'f32]
    for rowIdx in b.children(nodeIdx):
      var k = 0
      var firstTwoColumns: float32 = 0.0
      for childIdx in b.tableCells(rowIdx):
        let w = b.frame.nodes[childIdx].addr.size.x
        if k == 0:
          firstTwoColumns += w
        elif k == 1:
          firstTwoColumns += w
          colWidths[0] = max(firstTwoColumns, colWidths[0])
        elif k - 1 >= colWidths.len:
          colWidths.add(w)
        elif w > colWidths[k - 1]:
          colWidths[k - 1] = w
        k += 1

    for rowIdx in b.children(nodeIdx):
      let row = b.frame.nodes[rowIdx].addr
      let rowGap = b.nodeGap(row)
      var cursor = 0.0'f32
      var k = 0
      var rowHeight = 0.0'f32
      for childIdx in b.tableCells(rowIdx):
        let child = b.frame.nodes[childIdx].addr
        let cw = if k == 0:
          child.size.x
        elif k == 1:
          rowGap + colWidths[0] - cursor
        elif k - 1 < colWidths.len:
          colWidths[k - 1]
        else: child.size.x

        child.pos.x = cursor
        child.pos.y = 0.0'f32
        if k > 1 and k - 1 < colWidths.len:
          let oldSize = child.size.x
          child.size.x = colWidths[k - 1]
          child.flags.incl SizeXKnown
          if child.size.x != oldSize:
              discard b.postProcessChildren(childIdx)
        rowHeight = max(rowHeight, child.size.y)
        cursor += cw + rowGap
        row.contentExtent.x = max(row.contentExtent.x, child.pos.x + child.size.x)
        row.contentExtent.y = max(row.contentExtent.y, child.pos.y + child.size.y)
        k += 1
      for childIdx in b.tableCells(rowIdx):
        let child = b.frame.nodes[childIdx].addr
        child.pos.y = ((rowHeight - child.size.y) * 0.5).floor
      b.updateNodeFit(row)
    return

  # -------------------------------------------------------------------------
  # Spec path – Fixed / Fit / Fill / Proportional per logical column + lines
  # -------------------------------------------------------------------------
  let data = cast[ptr TreeTableLayout](userData)
  let logicalCount = max(0, data.columnCount)
  let colGap = if data.columnGap > 0.0'f32: data.columnGap else: baseGap
  # If no column spec but lines requested (columns empty), we still compute
  # fitted widths dynamically so lines know where to go.
  let useDynamicFit = logicalCount == 0

  var colWidths: seq[float32]
  var colWeights: seq[float32]
  var anyFit = false
  if not useDynamicFit:
    colWidths = newSeq[float32](logicalCount)
    colWeights = newSeq[float32](logicalCount)
    for c in 0 ..< logicalCount:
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
    if anyFit:
      for rowIdx in b.children(nodeIdx):
        var k = 0
        var indentW: float32 = 0.0'f32
        for childIdx in b.tableCells(rowIdx):
          let w = b.frame.nodes[childIdx].addr.size.x
          if k == 0:
            indentW = w
          elif k == 1:
            if colWeights[0] == 0.0'f32 and data.columns[0].kind == TableColumnFit:
              let combined = indentW + colGap + w
              colWidths[0] = max(colWidths[0], combined)
          elif k - 1 < logicalCount:
            let logical = k - 1
            if colWeights[logical] == 0.0'f32 and data.columns[logical].kind == TableColumnFit:
              colWidths[logical] = max(colWidths[logical], w)
          k += 1
    var usedByBase = 0.0'f32
    var totalWeight = 0.0'f32
    for c in 0 ..< logicalCount:
      if colWeights[c] == 0.0'f32:
        usedByBase += colWidths[c]
      else:
        totalWeight += colWeights[c]
    let totalColGap = colGap * max(0, logicalCount - 1).float32
    let freeSpace = contentW - totalColGap - usedByBase
    if totalWeight > 0.0'f32 and freeSpace > 0.0'f32:
      for c in 0 ..< logicalCount:
        if colWeights[c] > 0.0'f32:
          colWidths[c] = max(0.0'f32, freeSpace * (colWeights[c] / totalWeight)).round()
  else:
    # Dynamic fit fallback – mirrors the legacy path but we keep widths for line drawing.
    colWidths = @[0.0'f32]
    for rowIdx in b.children(nodeIdx):
      var k = 0
      var firstTwo: float32 = 0.0'f32
      for childIdx in b.tableCells(rowIdx):
        let w = b.frame.nodes[childIdx].addr.size.x
        if k == 0:
          firstTwo += w
        elif k == 1:
          firstTwo += w
          colWidths[0] = max(firstTwo, colWidths[0])
        elif k - 1 >= colWidths.len:
          colWidths.add(w)
        elif w > colWidths[k - 1]:
          colWidths[k - 1] = w
        k += 1

  # Resolve helper for line drawing
  let showLines = data.showColumnLines
  let lineThickness = max(1.0'f32, data.columnLineThickness)
  let lineColor: UiColor = if data.hasCustomLineColor:
    data.columnLineColor
  else:
    b.themeStyle(UiStyleIndexPanel)[].borderColor

  # Position each row.
  for rowIdx in b.children(nodeIdx):
    let row = b.frame.nodes[rowIdx].addr
    # Use the spec gap for inter-logical-column spacing; intra-logical-0 gap is colGap as well.
    let gap = colGap
    var cursor = 0.0'f32
    var k = 0
    var indentW: float32 = 0.0'f32
    var rowHeight = 0.0'f32
    if not useDynamicFit:
      for childIdx in b.tableCells(rowIdx):
        let child = b.frame.nodes[childIdx].addr
        if k == 0:
          child.pos.x = cursor
          child.pos.y = 0.0'f32
          indentW = child.size.x
          rowHeight = max(rowHeight, child.size.y)
          cursor += child.size.x + gap
          row.contentExtent.x = max(row.contentExtent.x, child.pos.x + child.size.x)
          row.contentExtent.y = max(row.contentExtent.y, child.pos.y + child.size.y)
        elif k == 1:
          let logical0W = colWidths[0]
          var nameW = max(0.0'f32, logical0W - indentW - gap)
          let oldW = child.size.x
          child.size.x = nameW
          child.flags.incl SizeXKnown
          if nameW != oldW:
            discard b.postProcessChildren(childIdx)
          child.pos.x = cursor
          child.pos.y = 0.0'f32
          rowHeight = max(rowHeight, child.size.y)
          cursor += nameW + gap
          row.contentExtent.x = max(row.contentExtent.x, child.pos.x + child.size.x)
          row.contentExtent.y = max(row.contentExtent.y, child.pos.y + child.size.y)
        elif k - 1 < logicalCount:
          let logical = k - 1
          let cw = colWidths[logical]
          let oldW = child.size.x
          child.size.x = cw
          child.flags.incl SizeXKnown
          if cw != oldW:
            discard b.postProcessChildren(childIdx)
          child.pos.x = cursor
          child.pos.y = 0.0'f32
          rowHeight = max(rowHeight, child.size.y)
          cursor += cw + gap
          row.contentExtent.x = max(row.contentExtent.x, child.pos.x + child.size.x)
          row.contentExtent.y = max(row.contentExtent.y, child.pos.y + child.size.y)
        else:
          child.pos.x = cursor
          child.pos.y = 0.0'f32
          rowHeight = max(rowHeight, child.size.y)
          cursor += child.size.x + gap
          row.contentExtent.x = max(row.contentExtent.x, child.pos.x + child.size.x)
          row.contentExtent.y = max(row.contentExtent.y, child.pos.y + child.size.y)
        k += 1
    else:
      # Dynamic fit positioning (same as legacy but we already computed colWidths)
      for childIdx in b.tableCells(rowIdx):
        let child = b.frame.nodes[childIdx].addr
        let cw = if k == 0: child.size.x
          elif k == 1: gap + colWidths[0] - cursor
          elif k - 1 < colWidths.len: colWidths[k - 1]
          else: child.size.x
        child.pos.x = cursor
        child.pos.y = 0.0'f32
        if k > 1 and k - 1 < colWidths.len:
          let oldSize = child.size.x
          child.size.x = colWidths[k - 1]
          child.flags.incl SizeXKnown
          if child.size.x != oldSize:
            discard b.postProcessChildren(childIdx)
        rowHeight = max(rowHeight, child.size.y)
        cursor += cw + gap
        row.contentExtent.x = max(row.contentExtent.x, child.pos.x + child.size.x)
        row.contentExtent.y = max(row.contentExtent.y, child.pos.y + child.size.y)
        k += 1
      for childIdx in b.tableCells(rowIdx):
        let child = b.frame.nodes[childIdx].addr
        child.pos.y = ((rowHeight - child.size.y) * 0.5).floor
    b.updateNodeFit(row)

    # -------------------------------------------------------------------
    # Vertical lines between logical columns (inside inter-column gap).
    # -------------------------------------------------------------------
    if showLines:
      let logicalForLines = if useDynamicFit: colWidths.len else: logicalCount
      if logicalForLines > 1:
        let rowStyle = b.nodeStyle(row)
        let padY = rowStyle.paddingY
        # Count how many separators actually have both sides present in this row.
        var sepCount = 0
        let childCount = b.tableCellCount(rowIdx)
        for i in 0 ..< logicalForLines - 1:
          let leftK = if i == 0: 1 else: i + 1
          let rightK = leftK + 1
          if rightK < childCount:
            inc sepCount
        if sepCount > 0:
          var avail = b.frame.arena[].allocEmptyArray(sepCount, UiRenderCommand)
          for i in 0 ..< logicalForLines - 1:
            let leftK = if i == 0: 1 else: i + 1
            let rightK = leftK + 1
            let childCount = b.tableCellCount(rowIdx)
            if rightK >= childCount: continue
            var leftIdx = -1
            var rightIdx = -1
            var kk = 0
            for childIdx in b.tableCells(rowIdx):
              if kk == leftK: leftIdx = childIdx
              if kk == rightK: rightIdx = childIdx
              inc kk
            if leftIdx < 0 or rightIdx < 0: continue
            let left = b.frame.nodes[leftIdx].addr
            let right = b.frame.nodes[rightIdx].addr
            let leftEnd = left.pos.x + left.size.x
            let rightStart = right.pos.x
            let gapW = rightStart - leftEnd
            let centerX = if gapW > 0.001'f32: (leftEnd + rightStart) * 0.5'f32 else: leftEnd + gapW * 0.5'f32
            let x = centerX - lineThickness * 0.5'f32
            avail.add UiRenderCommand(
              kind: CmdRectFill,
              color: lineColor,
              pos: vec2(x, -padY),
              size: vec2(lineThickness, row.size.y),
              radius: 0.0'f32,
            )
          if avail.len > 0:
            var existing = b.ensureNodeCustomCommands(row)
            if existing.len > 0:
              # Merge with any pre-existing custom commands on the row.
              let total = existing.len + avail.len
              var combined = b.frame.arena[].allocEmptyArray(total, UiRenderCommand)
              for j in 0 ..< existing.len: combined.add existing[j]
              for j in 0 ..< avail.len: combined.add avail[j]
              b.ensureNodeCustomCommands(row) = combined
            else:
              b.ensureNodeCustomCommands(row) = avail

    # -------------------------------------------------------------------
    # Indentation guides – one vertical line per depth level, centered in
    # each  `indentationStep` slot. Lines span the full row height so
    # neighboring rows that share the same depth level appear connected.
    # -------------------------------------------------------------------
    if data.showIndentationLines:
      let indentThickness = max(1.0'f32, data.indentationLineThickness)
      let indentColor: UiColor = if data.hasCustomIndentationLineColor:
        data.indentationLineColor
      else:
        b.themeStyle(UiStyleIndexPanel)[].borderColor
      let step = if data.indentationStep > 0.001'f32: data.indentationStep else: 20.0'f32
      var firstW: float32 = 0.0'f32
      var containerIdx = -1
      for childIdx in b.tableCells(rowIdx):
        containerIdx = childIdx
        break
      if containerIdx >= 0:
        for indentChildIdx in b.children(containerIdx):
          firstW = b.frame.nodes[indentChildIdx].addr.size.x
          break
      let depth = int((firstW / step) + 0.5'f32)
      if depth > 0:
        let rowStyle2 = b.nodeStyle(row)
        let padY2 = rowStyle2.paddingY
        var indentAvail = b.frame.arena[].allocEmptyArray(depth, UiRenderCommand)
        for lvl in 0 ..< depth:
          let x = lvl.float32 * step + step * 0.5'f32 - indentThickness * 0.5'f32
          if x + indentThickness > firstW + 0.001'f32:
            continue
          indentAvail.add UiRenderCommand(
            kind: CmdRectFill,
            color: indentColor,
            pos: vec2(x, -padY2),
            size: vec2(indentThickness, row.size.y),
            radius: 0.0'f32,
          )
        if indentAvail.len > 0:
          var existing2 = b.ensureNodeCustomCommands(row)
          if existing2.len > 0:
            let total = existing2.len + indentAvail.len
            var combined2 = b.frame.arena[].allocEmptyArray(total, UiRenderCommand)
            for j in 0 ..< existing2.len: combined2.add existing2[j]
            for j in 0 ..< indentAvail.len: combined2.add indentAvail[j]
            b.ensureNodeCustomCommands(row) = combined2
          else:
            b.ensureNodeCustomCommands(row) = indentAvail

proc buildTreeTableRow(b: var UiBuilder, itemIndex: int, userData: int) {.gcsafe, raises: [].} =
  ## Builds one deferred row by incrementally walking the visible preorder.
  ## The frame walk cursor is shared across increasing virtual-list indices.
  prof("buildTreeTableRow")
  try:
    var ctx = b.getOrCreateStorage(b.frame.nodes[userData].addr)
    let targetIndex = itemIndex + (if ctx.hideRoot: 1 else: 0)
    if ctx.walkIndex == 0:
      if not ctx.seek(targetIndex):
        return
    block:
      prof("step")
      while ctx.walkIndex < targetIndex:
        var walkCursor = ctx.walkCursor
        if not stepForward(walkCursor, ctx, ctx.walkNode):
          break
        ctx.walkCursor = walkCursor
        ctx.walkIndex += 1
    ctx.renderedCursors.add(ctx.walkCursor.clone())
    treeTableField(b, ctx, itemIndex)
  except:
    discard

proc treeTable*(b: var UiBuilder; cursor: TreeCursor, options: TreeTableOptions, rowRenderer: TreeTableRowRenderer) =
  ## Builds a virtualized tree table using the complete options object.
  ## Logical column zero combines indentation and the first renderer cell.
  prof("treeTable")
  var ctx = b.getOrCreateStorage(b.currentNode)
  ctx.focusRootId = b.currentNode.id.deriveNodeId("tree-table-focus-scope")
  b.pushFocusScope(ctx.focusRootId)
  if not ctx.focusCursorsInitialized:
    ctx.focusCursors = initTable[uint64, TreeCursor]()
    ctx.focusCursorsInitialized = true
  if NodeStorageParent notin b.currentNode.flags:
    b.nodeStorageParent()
  let rootChanged = ctx.initialized and ctx.cursor.cursorKey() != cursor.cursorKey()
  let savedExpansion = if rootChanged: ctx.expansionState() else: @[]
  ctx.cursor = cursor
  ctx.hideRoot = options.hideRoot
  if rootChanged:
    ctx.restoreExpansionState(savedExpansion)
  ctx.walkCursor = cursor.clone()
  ctx.walkIndex = 0
  ctx.rowRenderer = rowRenderer
  ctx.alternatingRowBackground = options.alternatingRowBackground
  ctx.alternatingColorEven = options.alternatingColorEven
  ctx.alternatingColorOdd = options.alternatingColorOdd
  ctx.hasCustomAlternatingColors = options.hasCustomAlternatingColors
  ctx.highlightHoveredRow = options.highlightHoveredRow
  ctx.hoverColor = options.hoverColor
  ctx.hasCustomHoverColor = options.hasCustomHoverColor
  ctx.indentationStep = if options.indentationStep > 0.001'f32:
    options.indentationStep
  else:
    20.0'f32
  ensureNodes(ctx)
  if ctx.hideRoot and ctx.rootNode < 0:
    ctx.expandNode(cursor)

  let input = b.frameCtx.input
  let rightPressed = KeyRight in input.keysPressed or
    KeyRight in input.keysRepeated or NavRight in input.navigationPressed
  let leftPressed = KeyLeft in input.keysPressed or
    KeyLeft in input.keysRepeated or NavLeft in input.navigationPressed
  if rightPressed and not b.wasFocusNavigationHandled() and
      ctx.focusCursors.hasKey(b.focusedNode.nodeIdValue()):
    let focusedCursor = ctx.focusCursors.getOrQuit(b.focusedNode.nodeIdValue())
    if focusedCursor.isExpandable() and
        ctx.findExpandedNode(focusedCursor.cursorKey()) < 0:
      ctx.expandNode(focusedCursor)
      b.anythingAnimating = true
  elif leftPressed and not b.wasFocusNavigationHandled() and
      ctx.focusCursors.hasKey(b.focusedNode.nodeIdValue()):
    let focusedCursor = ctx.focusCursors.getOrQuit(b.focusedNode.nodeIdValue())
    if ctx.findExpandedNode(focusedCursor.cursorKey()) >= 0:
      ctx.toggleNode(focusedCursor)
      b.anythingAnimating = true

  discard ctx.refreshNode(ctx.cursor.clone())
  ctx.refreshRenderedNodes(rootAlreadyRefreshed = true)
  ctx.renderedCursors.setLen(0)

  try:
    let pendingExpandCursor = ctx.pendingExpandCursor
    if pendingExpandCursor != nil:
      ctx.expandNode(pendingExpandCursor)
      ctx.pendingExpandCursor = nil
      b.anythingAnimating = true
    let pendingToggleCursor = ctx.pendingToggleCursor
    if pendingToggleCursor != nil:
      toggleNode(ctx, pendingToggleCursor)
      ctx.pendingToggleCursor = nil
      b.anythingAnimating = true
    for pendingIndex in 0 ..< ctx.pendingSemanticExpansions.len:
      let pending {.cursor.} = ctx.pendingSemanticExpansions[pendingIndex]
      if pending.cursor == nil:
        continue
      if pending.expanded:
        ctx.expandNode(pending.cursor)
      elif ctx.findExpandedNode(pending.cursor.cursorKey()) >= 0:
        ctx.toggleNode(pending.cursor)
      b.anythingAnimating = true
    ctx.pendingSemanticExpansions.setLen(0)
  except:
    return

  if options.expandCollapseButtons:
    b.layoutHorizontal:
      discard b.fit()
      if b.backendType == UiBackendType.Terminal:
        discard b.gap(1)
      else:
        discard b.gapRelative(2.0'f32 / treeTableBaseFontSize)
      if b.button("Expand all"):
        startExpandAll(ctx)
      if b.button("Collapse all"):
        collapseAll(ctx)
      if ctx.isExpandingAll():
        b.label("Expanding..."):
          discard b.alignCenter()

  if ctx.isExpandingAll():
    if ctx.continueExpandAll():
      b.anythingAnimating = true

  let count = ctx.countVisible()
  let listStorage = ctx.listStorage
  if b.wasFocusChangedByKeyboard() and listStorage != nil and
      ctx.focusCursors.hasKey(b.focusedNode.nodeIdValue()):
    let focusedCursor = ctx.focusCursors.getOrQuit(b.focusedNode.nodeIdValue())
    let focusedRow = ctx.visibleRowIndex(focusedCursor)
    if focusedRow >= 0:
      listStorage.centerItem(focusedRow)
  if ctx.pendingScrollCursor != nil and listStorage != nil:
    let row = ctx.visibleRowIndex(ctx.pendingScrollCursor)
    # The list only knows the new row count after it was built, so wait for the next frame.
    if row < 0:
      ctx.pendingScrollCursor = nil
    elif row < listStorage.itemCount and listStorage.viewportHeight > 0:
      listStorage.centerItem(row)
      ctx.pendingScrollCursor = nil
    else:
      b.anythingAnimating = true
  if options.expandCollapseButtons:
    b.label("Items: " & $count):
      discard b.fitX()
  let hasColumns = options.columns.len > 0
  let hasColumnLines = options.showColumnLines
  let hasIndentLines = options.showIndentationLines
  var layoutUserData = 0
  if hasColumns or hasColumnLines or hasIndentLines:
    var colArr: ArrayView[TableColumn]
    var colPtr: ptr UncheckedArray[TableColumn] = nil
    var colCount = 0
    if hasColumns:
      colArr = b.frame.arena[].allocArray(options.columns.len, TableColumn)
      for i in 0 ..< options.columns.len:
        colArr[i] = options.columns[i]
      colPtr = colArr.data
      colCount = options.columns.len
    var layoutArr = b.frame.arena[].allocArray(1, TreeTableLayout)
    layoutArr[0] = TreeTableLayout(
      columnGap:
        if b.backendType == UiBackendType.Terminal:
          1.0'f32
        elif options.columnGap > 0.001'f32:
          options.columnGap
        else:
          4.0'f32,
      columnCount: colCount,
      columns: colPtr,
      showColumnLines: hasColumnLines,
      columnLineThickness: if options.columnLineThickness > 0.001'f32: options.columnLineThickness else: 1.0'f32,
      columnLineColor: options.columnLineColor,
      hasCustomLineColor: options.hasCustomLineColor,
      showIndentationLines: hasIndentLines,
      indentationLineThickness: if options.indentationLineThickness > 0.001'f32: options.indentationLineThickness else: 1.0'f32,
      indentationLineColor: options.indentationLineColor,
      hasCustomIndentationLineColor: options.hasCustomIndentationLineColor,
      indentationStep: if options.indentationStep > 0.001'f32: options.indentationStep else: 20.0'f32,
      alternatingRowBackground: options.alternatingRowBackground,
      alternatingColorEven: options.alternatingColorEven,
      alternatingColorOdd: options.alternatingColorOdd,
      hasCustomAlternatingColors: options.hasCustomAlternatingColors,
      hoverColor: options.hoverColor,
      hasCustomHoverColor: options.hasCustomHoverColor,
    )
    layoutUserData = cast[int](layoutArr.data)
  ctx.listStorage = b.dynamicVirtualList(
    count,
    24.0'f32,
    buildTreeTableRow,
    b.currentNodeIndex,
    treeTableColumnLayout,
    layoutUserData)
  b.popFocusScope()

proc treeTable*(b: var UiBuilder; state: var seq[TreeTableExpansionEntry],
    cursor: TreeCursor, options: TreeTableOptions, rowRenderer: TreeTableRowRenderer) =
  ## Builds a tree table whose expansion state is owned by the caller.
  var ctx = b.getOrCreateStorage(b.currentNode)
  ctx.cursor = cursor
  ctx.hideRoot = options.hideRoot
  if not sameExpansionState(state, ctx.lastExternalExpansionState):
    ctx.restoreExpansionState(state)
  b.treeTable(cursor, options, rowRenderer)
  state = ctx.expansionState()
  ctx.lastExternalExpansionState.setLen(0)
  for entry in state:
    ctx.lastExternalExpansionState.add(entry)

proc treeTable*(b: var UiBuilder; state: TreeTable, cursor: TreeCursor,
    options: TreeTableOptions, rowRenderer: TreeTableRowRenderer) =
  ## Builds using caller-owned TreeTable storage without serializing its state.
  ## Retaining this ref also preserves pending requests and rendered cursors.
  if state == nil:
    return
  b.nodeStorage(b.currentNode, state)
  b.treeTable(cursor, options, rowRenderer)

proc treeTable*(b: var UiBuilder; cursor: TreeCursor, columns: openArray[TableColumn], columnGap: float32, rowRenderer: TreeTableRowRenderer) =
  ## Builds a tree table with explicit column policies and column gap.
  var opts = defaultTreeTableOptions()
  opts.columns = @columns
  opts.columnGap = columnGap
  b.treeTable(cursor, opts, rowRenderer)

proc treeTable*(b: var UiBuilder; cursor: TreeCursor, columns: openArray[TableColumn], rowRenderer: TreeTableRowRenderer) =
  ## Builds a tree table with explicit columns and the default gap.
  b.treeTable(cursor, columns, 4.0'f32, rowRenderer)

proc treeTable*(b: var UiBuilder; cursor: TreeCursor, rowRenderer: TreeTableRowRenderer) =
  ## Builds a tree table with the backwards-compatible fit-only layout.
  b.treeTable(cursor, defaultTreeTableOptions(), rowRenderer)
