## Core of nuigi's immediate-mode UI system.
##
## A `UiBuilder` rebuilds an arena-backed node tree each frame, preserves
## state through stable node IDs, resolves layout in multiple passes, and
## emits renderer-independent `UiRenderCommand`s. Higher-level controls are
## implemented in `nuigi/widgets`; this module owns their low-level building,
## layout, interaction, focus, animation, storage, and rendering primitives.

import std/[assertions]

when defined(nimony):
  import std/tables

include nuigi/util/compat2

import nuigi/core/[vecmath, arena, array_view]
import nuigi/debug/profiler
import nuigi/rendering/mesh
import nuigi/text/text as nui_text
export mesh, nui_text

from nuigi/core/hash as nui_hash import Hash, `!&`, `!$`

{.push gcsafe, raises: [].}

type
  UiBackendType* {.pure.} = enum
    ## Rendering environment used for backend-specific UI behavior.
    Graphical
    Terminal

  MaterialId* = uint64
    ## Opaque handle identifying a renderer-side material/pipeline used by
    ## `CmdRawVertices` render commands. The UI does not interpret it; it is
    ## passed through to the renderer.

type
  UiFlag* = enum
    ## Per-node behavior flags stored in `UiFlags`. They drive layout
    ## (sizing, anchoring, stacking), rendering, hit-testing, and animation.
    SizeXKnown
      ## Internal: the node's X size has been resolved this frame (layout bookkeeping).
    SizeYKnown
      ## Internal: the node's Y size has been resolved this frame (layout bookkeeping).
    IsPostProcessing
      ## Internal: the node is currently inside a post-processing pass, so a size change can
      ## trigger a re-pass of its parent.
    SizeDirty
      ## Internal: the node's size changed during post-processing, requiring a re-pass of descendants.
    VirtualTree
      ## Internal: the node was extracted into a virtual-node subtree (`extractVirtualTree`).
    CopiedFromPreviousFrame
      ## Internal: this node was copied by `reuseCachedNode`.
    CacheSubtree
      ## Internal: request a texture for this subtree.
    UseCachedTexture
      ## Internal: render the subtree as one cached image.
    CacheOpaqueLcd
      ## Internal: the cached subtree asserts an opaque background behind all
      ## text, allowing LCD subpixel text inside the cache texture.
    AlignCenter
      ## Center children along the cross axis of a vertical/horizontal layout.
    FillX
      ## Child stretches to fill the remaining width of its parent's content area.
    FillY
      ## Child stretches to fill the remaining height of its parent's content area.
    FitX
      ## Node sizes to its content width (measured text or accumulated child extent).
    FitY
      ## Node sizes to its content height (measured text or accumulated child extent).
    AnchorX
      ## Position the node on the X axis via anchors (fractions of parent size + offsets).
    AnchorY
      ## Position the node on the Y axis via anchors (fractions of parent size + offsets).
    IgnoreInContentExtent
      ## Exclude this node from its parent's accumulated content extent.
    DrawText
      ## Node renders its `UiNodeText` string.
    WrapText
      ## Node text wraps within its measured width instead of staying on one line.
    FillBackground
      ## Node renders its style background fill (rect or rounded rect).
    MaskChildren
      ## Clip children to the node's bounds during rendering (pushes a clip rect).
    PostProcessChildren
      ## Node requires a layout post-processing pass over its children (anchored/fill/fit/stacking).
    LayoutVertical
      ## Stack children vertically, honoring `gap` and style padding.
    LayoutHorizontal
      ## Stack children horizontally, honoring `gap` and style padding.
    FlexLayout
      ## Lay out children with the CSS-flexbox-style engine (`nui_flex`).
    GridLayout
      ## Lay out children with the CSS-grid-style engine (`nui_grid`).
    DirectionReverse
      ## Reverse the order of children along the layout axis.
    NoHover
      ## The node itself is not hoverable; mouse hit-testing passes straight through it.
    NoChildHover
      ## Children of this node are not hoverable; hit-testing stops at this node.
    WantsHoverChanged
      ## The node (or a descendant) queried hover state via `wasHovered` while being built. Set
      ## automatically. In render-on-demand mode, a change of the hovered node involving this node
      ## or a descendant triggers a re-render.
    WantsHover
      ## Opt-in (`wantsHover`): additionally re-render on every mouse move over this node or a
      ## descendant, even if the hovered node doesn't change.
    Scrollable
      ## Node can be scrolled (wheel / middle-drag) when its content exceeds its bounds.
    NodeStorageParent
      ## Node acts as a storage parent; its ID scopes child node-storage lookups.
    NodeFocusScope
      ## Node owns a logical focus scope and remembered descendant path.
    VirtualizeNode
      ## Node should be promoted to a persistent virtual node if it is absent in a future frame.
    AnimateDelayed
      ## Node's animation should be delayed until after the current frame's layout and rendering.
    SnapCustomVertices
      ## Snap the origin of local custom meshes to pixels under translation-only transforms.
    SnapRect
      ## Snap the background and border rect of square-cornered nodes to whole screen pixels
      ## under translation-only transforms.

  UiTraceMode* = enum
    ## Controls which nodes have their events recorded in `UiBuilder.eventTraces`.
    TraceNone
      ## Record no events.
    TraceAll
      ## Record events for every node during the frame.
    TraceNodeId
      ## Record events only for the node selected by `UiBuilder.traceNodeId`.

  UiString* = object ## Wrapper around string which caches the hash of the string.
    ## `UiString` can either own its content (`value`) or borrow it via
    ## `viewData`/`viewLen`. When `viewData` is non-nil the view is used
    ## instead of `value`, so callers can pass slices without copying or
    ## allocating. Borrowed views must outlive the frame they are used in;
    ## the text arrangement cache always copies views into `value` on insert.
    valueHash: Hash
      ## Cached FNV-1a hash of `value`, used for O(1) `==` and as the basis of node-ID hashing.
    value: string
      ## The underlying string content.
    viewData*: ptr UncheckedArray[char]
      ## Borrowed char data; nil means `value` owns the content.
    viewLen*: int
      ## Length of the borrowed view in bytes.

  UiFlags* = set[UiFlag]
    ## Set of `UiFlag` behaviors attached to a node.

  UiNodeId* = distinct uint64
    ## Stable per-frame identifier for a node. Zero (`noneNodeId`) is the sentinel
    ## "no node"; auto-generated IDs are deterministic from the parent path, the
    ## per-parent auto counter, and any active `pushId`/`popId` ID scope.

  UiMouseButton* = enum
    ## Mouse buttons recognized by the UI input system.
    MouseLeft, MouseRight, MouseMiddle

  UiFieldAnimation* = object
    ## A single animated float field of a node. One `UiFieldAnimation` exists per
    ## animated field within a node's `UiAnimation` record.
    currentValue*: float32
      ## The currently displayed value; stepped toward `targetValue` each frame.
    targetValue*: float32
      ## The value the field eases toward.
    speed*: float32
      ## Step rate; multiplied by `animationSpeed` and `animationTick` to get the per-frame blend.
    fieldOffset*: UiNodeFloatField # Identifies field in UiNode to animate to targetValue
      ## Which node field this track animates (a `UiNodeFloatField` byte offset).
    touchedFrame*: uint64
      ## Frame index on which this track was last (re)touched via an `...Anim` mutator or `animatePos/Size`.

  UiAnimation* = object
    ## Per-node animation record keyed by node ID; holds one `UiFieldAnimation` track per animated field.
    nodeId*: UiNodeId
      ## Node this animation record belongs to.
    fields*: seq[UiFieldAnimation]
      ## The animated field tracks for this node.
    unchangedFrames*: int
      ## Number of consecutive frames with no active stepping; used to drop stale animations.

  UiNodeFloatField* = enum
    ## Each animatable field inside `UiNode` or its side data (style, gap,
    ## anchor, transform). Lets the generic animation engine animate any field without
    ## per-field code.
    UiNodeFieldPosX
      ## `UiNode.pos.x`
    UiNodeFieldPosY
      ## `UiNode.pos.y`
    UiNodeFieldSizeX
      ## `UiNode.size.x`
    UiNodeFieldSizeY
      ## `UiNode.size.y`
    UiNodeFieldMinSizeX
      ## `UiNode.minSize.x`
    UiNodeFieldMinSizeY
      ## `UiNode.minSize.y`
    UiNodeFieldMaxSizeX
      ## `UiNode.maxSize.x`
    UiNodeFieldMaxSizeY
      ## `UiNode.maxSize.y`
    UiNodeFieldCursorX
      ## `UiNode.cursor.x`
    UiNodeFieldCursorY
      ## `UiNode.cursor.y`
    UiNodeFieldContentExtentX
      ## `UiNode.contentExtent.x`
    UiNodeFieldContentExtentY
      ## `UiNode.contentExtent.y`
    UiNodeFieldStylePaddingX
      ## `UiStyle.paddingX`
    UiNodeFieldStylePaddingY
      ## `UiStyle.paddingY`
    UiNodeFieldStyleBorderWidth
      ## `UiStyle.borderWidth`
    UiNodeFieldStyleCornerRadius
      ## `UiStyle.cornerRadius`
    UiNodeFieldStyleFillColorR
      ## `UiStyle.fillColor.r`
    UiNodeFieldStyleFillColorG
      ## `UiStyle.fillColor.g`
    UiNodeFieldStyleFillColorB
      ## `UiStyle.fillColor.b`
    UiNodeFieldStyleFillColorA
      ## `UiStyle.fillColor.a`
    UiNodeFieldStyleBorderColorR
      ## `UiStyle.borderColor.r`
    UiNodeFieldStyleBorderColorG
      ## `UiStyle.borderColor.g`
    UiNodeFieldStyleBorderColorB
      ## `UiStyle.borderColor.b`
    UiNodeFieldStyleBorderColorA
      ## `UiStyle.borderColor.a`
    UiNodeFieldStyleTextColorR
      ## `UiNodeText.textColor.r`
    UiNodeFieldStyleTextColorG
      ## `UiNodeText.textColor.g`
    UiNodeFieldStyleTextColorB
      ## `UiNodeText.textColor.b`
    UiNodeFieldStyleTextColorA
      ## `UiNodeText.textColor.a`
    UiNodeFieldGap
      ## `UiFrame.gaps` entry referenced by `UiNode.gapIndex`.
    UiNodeFieldAnchorTopLeftX
      ## `UiNodeAnchor.topLeft.x`
    UiNodeFieldAnchorTopLeftY
      ## `UiNodeAnchor.topLeft.y`
    UiNodeFieldAnchorBottomRightX
      ## `UiNodeAnchor.bottomRight.x`
    UiNodeFieldAnchorBottomRightY
      ## `UiNodeAnchor.bottomRight.y`
    UiNodeFieldAnchorTopLeftOffsetX
      ## `UiNodeAnchor.topLeftOffset.x`
    UiNodeFieldAnchorTopLeftOffsetY
      ## `UiNodeAnchor.topLeftOffset.y`
    UiNodeFieldAnchorBottomRightOffsetX
      ## `UiNodeAnchor.bottomRightOffset.x`
    UiNodeFieldAnchorBottomRightOffsetY
      ## `UiNodeAnchor.bottomRightOffset.y`
    UiNodeFieldAnchorPivotX
      ## `UiNodeAnchor.pivot.x`
    UiNodeFieldAnchorPivotY
      ## `UiNodeAnchor.pivot.y`
    UiNodeFieldAnchoredOffsetX
      ## `UiNode.pos` X offset applied by the anchor blend.
    UiNodeFieldAnchoredOffsetY
      ## `UiNode.pos` Y offset applied by the anchor blend.
    UiNodeFieldTransformOffsetX
      ## `UiNodeTransform.offset.x`
    UiNodeFieldTransformOffsetY
      ## `UiNodeTransform.offset.y`
    UiNodeFieldTransformRotation
      ## `UiNodeTransform.rotation`
    UiNodeFieldTransformScaleX
      ## `UiNodeTransform.scale.x`
    UiNodeFieldTransformScaleY
      ## `UiNodeTransform.scale.y`
    UiNodeFieldTransformPivotX
      ## `UiNodeTransform.pivot.x`
    UiNodeFieldTransformPivotY
      ## `UiNodeTransform.pivot.y`

  UiMouseButtons* = set[UiMouseButton]
    ## Set of `UiMouseButton`s (used for down/pressed/released state).

  UiKey* = enum
    ## Keyboard keys recognized by the UI input system. Each field name maps directly
    ## to the physical key it represents: letters `KeyA`..`KeyZ`, digits `Key0`..`Key9`,
    ## `KeyF1`..`KeyF12` function keys, `KeyKp*` numpad keys, and `KeyWorld1`/`KeyWorld2`
    ## for locale-specific keys.
    KeyA, KeyB, KeyC, KeyD, KeyE, KeyF, KeyG, KeyH, KeyI, KeyJ, KeyK, KeyL, KeyM
    KeyN, KeyO, KeyP, KeyQ, KeyR, KeyS, KeyT, KeyU, KeyV, KeyW, KeyX, KeyY, KeyZ
    Key0, Key1, Key2, Key3, Key4, Key5, Key6, Key7, Key8, Key9
    KeySpace, KeyEnter, KeyEscape, KeyBackspace, KeyTab
    KeyLeft, KeyRight, KeyUp, KeyDown
    KeyF1, KeyF2, KeyF3, KeyF4, KeyF5, KeyF6, KeyF7, KeyF8, KeyF9, KeyF10, KeyF11, KeyF12
    KeyDelete, KeyHome, KeyEnd, KeyPageUp, KeyPageDown
    KeyShiftLeft, KeyShiftRight, KeyControlLeft, KeyControlRight
    KeyAltLeft, KeyAltRight, KeySuperLeft, KeySuperRight
    KeyCapsLock, KeyScrollLock, KeyNumLock
    KeyInsert, KeyPause, KeyMenu
    KeyKp0, KeyKp1, KeyKp2, KeyKp3, KeyKp4
    KeyKp5, KeyKp6, KeyKp7, KeyKp8, KeyKp9
    KeyKpDivide, KeyKpMultiply, KeyKpSubtract, KeyKpAdd, KeyKpDecimal, KeyKpEnter
    KeySemicolon, KeyApostrophe, KeyComma, KeyMinus, KeyPeriod, KeySlash, KeyBackslash
    KeyLeftBracket, KeyRightBracket, KeyGrave, KeyWorld1, KeyWorld2

  UiKeys* = set[UiKey]
    ## Set of `UiKey`s (used for down/pressed/released/repeated state).

  UiModifier* = enum
    ## Keyboard modifier keys.
    ModShift
      ## Shift key (left or right).
    ModControl
      ## Control key (left or right).
    ModAlt
      ## Alt key (left or right).
    ModSuper
      ## OS "super"/GUI key (left or right, e.g. Windows/Command).

  UiModifiers* = set[UiModifier]
    ## Set of `UiModifier`s currently held.

  UiNavigationDirection* = enum
    ## Logical navigation directions shared by keyboard and controller input.
    NavLeft, NavRight, NavUp, NavDown

  UiNavigationDirections* = set[UiNavigationDirection]

  UiFocusFlag* = enum
    ## Keyboard-focus behavior declared by a node for the current frame.
    FocusTabStop
      ## Include the node in Tab and Shift+Tab traversal.
    FocusActivatable
      ## Enter or Space may activate the focused node.
    FocusTextInput
      ## The focused node accepts text input.
    FocusDirectionalInput
      ## The focused node consumes arrow/controller directions itself.
    FocusDisabled
      ## Exclude the node from keyboard focus while retaining its declaration.
    FocusNoClick
      ## Pointer interaction does not move keyboard focus to this node.

  UiFocusFlags* = set[UiFocusFlag]

  UiFocusItem* = object
    ## A frame-local declaration that a node can receive keyboard focus.
    nodeId*: UiNodeId
    nodeIndex*: int
    scopeId*: UiNodeId
    flags*: UiFocusFlags
    tabOrder*: int
      ## Explicit Tab rank; equal ranks retain deterministic build order.
    navigationTargets*: array[UiNavigationDirection, UiNodeId]
      ## Explicit directional edges for arrow and controller navigation.
    shiftNavigationTargets*: array[UiNavigationDirection, UiNodeId]
      ## Optional directional edges used while Shift is held.

  UiFocusScope* = object
    ## A frame-local logical focus scope, independent of render parentage.
    nodeId*: UiNodeId
    parentScopeId*: UiNodeId

  UiEventKind* = enum
    ## Kinds of ordered input events. The first group comes from the backend; the
    ## `ueClick`/`ueHover*` kinds are derived by the builder from pointer events.
    ueMouseMove, ueMouseDown, ueMouseUp, ueWheel, ueKeyDown, ueKeyRepeat, ueKeyUp,
    ueText, ueFocusLost, ueClick, ueHoverBegin, ueHoverEnd

  UiEventKinds* = set[UiEventKind]

  UiEvent* = object
    ## One input event in frame order. Backends append these to `UiInputSnapshot.events`;
    ## the builder routes them to nodes (target + bubbling path) and tracks `handled`.
    kind*: UiEventKind
    mouse*: Vec2
      ## Pointer position when the event happened.
    delta*: Vec2
      ## Movement for `ueMouseMove`, scroll amount for `ueWheel`.
    button*: UiMouseButton
      ## Button for mouse events and `ueClick`.
    key*: UiKey
      ## Key for keyboard events.
    mods*: UiModifiers
      ## Modifiers held when the event happened.
    clickCount*: uint8
      ## Consecutive click count for left-button down/click events.
    text*: string
      ## Committed text for `ueText`.
    captured*: bool
      ## Pointer event routed to the node a held button went down on (pointer capture).
    handled*: bool
      ## Set once a handler consumed the event; it no longer bubbles or can be polled.
    target*: UiNodeId
      ## Node the event was routed to (hit node, pressed node while captured, or focused node).
    path*: seq[UiNodeId]
      ## Bubbling order: `target` first, then its ancestors up to the root.

  UiEventMode* = enum
    ## When registered event handlers run relative to building the frame.
    emDuringBuild
      ## Handlers run when their node ends, so they see this frame's layout.
    emPreBuild
      ## Handlers run in `beginUiFrame` against the previous frame's tree, before building.

  UiEventHandler* = proc(ev: var UiEvent): bool {.closure, gcsafe, raises: [].}
    ## Returns true when the event was handled (stops bubbling).

  UiEventHandlerEntry* = object
    kinds*: UiEventKinds
    handler*: UiEventHandler

  UiInputSnapshot* = object
    ## Raw input for a single frame, fed into `beginUiFrame`. `computeFrameInteraction`
    ## uses it (against the previous frame's node positions) to produce `UiFrameOutput`.
    frameIndex*: uint64
      ## Monotonically increasing frame counter; also used as the "last access" stamp for node storage.
    mouse*: Vec2
      ## Mouse cursor position in viewport pixels.
    mouseDelta*: Vec2
      ## Mouse movement since the previous frame, in pixels.
    wheel*: Vec2
      ## Scroll wheel delta this frame.
    mouseDown*: UiMouseButtons
      ## Buttons currently held down.
    mousePressed*: UiMouseButtons
      ## Buttons that went down this frame.
    mouseClickCount*: uint8
      ## Consecutive click count for the left-button press; zero when unavailable.
    mouseReleased*: UiMouseButtons
      ## Buttons that went up this frame.
    keysDown*: UiKeys
      ## Keyboard keys currently held down.
    keysPressed*: UiKeys
      ## Keyboard keys that went down this frame.
    keysReleased*: UiKeys
      ## Keyboard keys that went up this frame.
    keysRepeated*: UiKeys
      ## Keyboard keys emitting auto-repeat this frame.
    modsDown*: UiModifiers
      ## Modifier keys currently held.
    navigationPressed*: UiNavigationDirections
      ## Logical controller/D-pad navigation pressed this frame.
    textInput*: string
      ## Committed text typed this frame (for text fields).
    events*: seq[UiEvent]
      ## Every input event of this frame in order. The aggregate fields above stay
      ## populated for state queries; events preserve ordering and repeats.
    externalDragActive*: bool
      ## An OS drag-and-drop operation from another application is over the
      ## window. Its payload is unknown until it is dropped. `mouse` should
      ## follow the drag position while this is set.
    externalDropped*: bool
      ## The OS drag was released over the window this frame; its payload is in
      ## `droppedFiles` / `droppedTexts`.
    droppedFiles*: seq[string]
      ## File paths dropped this frame (valid when `externalDropped`).
    droppedTexts*: seq[string]
      ## Text items dropped this frame (valid when `externalDropped`).

  UiStyle* = object
    ## Visual style for a node: padding, border, corner radius, fill/border colors,
    ## plus per-corner/per-side overrides. Any non-default value in a `*Radii`/
    ## `*Widths`/`*Colors` group activates that whole group (see `hasPerCornerRadii` etc.).
    paddingX*, paddingY*: float32
      ## Inner padding applied on each axis before laying out children / drawing content.
    borderWidth*: float32
      ## Uniform border width; fallback used when `borderWidths` is unset.
    cornerRadius*: float32
      ## Uniform corner radius; fallback used when `cornerRadii` is unset.
    fillColor*: UiColor
      ## Background fill color.
    borderColor*: UiColor
      ## Border color; fallback used when `borderColors` is unset.
    cornerRadii*: UiCornerRadii
      ## Per-corner radii (topLeft, topRight, bottomRight, bottomLeft).
    borderWidths*: UiBorderWidths
      ## Per-side border widths (left, top, right, bottom).
    borderColors*: UiBorderColors
      ## Per-side border colors (left, top, right, bottom).

  UiFontId* = int16
    ## Handle identifying a loaded font face within the font atlas.

  UiSemanticRole* = enum
    ## Toolkit-agnostic semantic role of a node, used to build accessibility
    ## trees (see docs/accessibility.md). The core only stores these; mapping
    ## to concrete backend roles (e.g. AccessKit) happens outside the core.
    SemanticNone
      ## No explicit role; the accessibility backend may infer one.
    SemanticGroup
      ## Meaningful container (e.g. a form section).
    SemanticWindow
    SemanticDialog
    SemanticTooltip
    SemanticTitleBar
    SemanticLabel
    SemanticButton
    SemanticCheckBox
    SemanticRadioButton
    SemanticSwitch
    SemanticSlider
    SemanticSpinButton
    SemanticProgressIndicator
    SemanticTextInput
    SemanticMultilineTextInput
    SemanticComboBox
    SemanticListBox
    SemanticListItem
    SemanticTabList
    SemanticTab
    SemanticTabPanel
    SemanticTree
    SemanticTreeItem
    SemanticTable
    SemanticRow
    SemanticCell
    SemanticColumnHeader
    SemanticMenu
    SemanticMenuBar
    SemanticMenuItem
    SemanticScrollView
    SemanticImage
    SemanticCanvas

  UiSemanticState* = enum
    ## Accessibility-relevant states declared by a node for the current frame.
    SemanticChecked
    SemanticCheckedMixed
    SemanticSelected
    SemanticExpanded
    SemanticCollapsed
    SemanticDisabled
    SemanticReadOnly
    SemanticRequired
    SemanticModal
    SemanticHideSubtree
      ## Exclude this node and all of its descendants from accessibility.
    SemanticLiveRegion
      ## Content changes should be announced (politely).

  UiSemanticStates* = set[UiSemanticState]

  UiSemanticAction* = enum
    SemanticFocus, SemanticActivate, SemanticExpand, SemanticCollapse,
    SemanticSetNumericValue, SemanticSetTextValue, SemanticSelect
  UiSemanticActions* = set[UiSemanticAction]
  UiSemanticRequest* = object
    target*: UiNodeId
    action*: UiSemanticAction
    numericValue*: float64
    textValue*: string

  UiSemantics* = object
    ## Semantic metadata attached to a node (lazily created via
    ## `ensureNodeSemantics`). Stored per frame like `UiNodeText`; nothing in
    ## layout or rendering reads it.
    role*: UiSemanticRole
    states*: UiSemanticStates
    label*: UiString
      ## Explicit accessible name (overrides all other name sources).
    description*: UiString
      ## Longer help/description text.
    valueText*: UiString
      ## Textual value (text input content, combo box selection).
    labelledBy*: UiNodeId
      ## Node whose text names this control.
    numericValue*, numericMin*, numericMax*, numericStep*: float32
      ## Numeric value and range (sliders, progress bars); only meaningful
      ## when `hasNumericValue` is set.
    hasNumericValue*: bool
    actions*: UiSemanticActions

  UiNodeText* = object
    ## Text payload attached to a node (lazily created via `ensureNodeText`).
    text*: UiString
      ## The string to render (hash-cached for fast comparison/ID derivation).
    fontSize*: float32
      ## Font size in pixels (before `UiBuilder.fontScale`).
    fontId*: UiFontId
      ## Font face used to render `text`.
    textColor*: UiColor
      ## Color of the rendered text.
    underlineColor*: UiColor
      ## Color of the underline; transparent falls back to `textColor`.
    underlineThickness*: float32
      ## Thickness in pixels; zero scales with font size. Rounded to whole pixels.
    textFlags*: UiTextFlags
      ## Style flags (bold, italic, underline, strikethrough) passed to the
      ## arrangement backend and included in the font cache key.
    layout*: UiTextLayoutOptions
      ## Line layout overrides (first line offset in layout pixels, not scaled by `fontScale`,
      ## line height and baseline). Needs `UiBuilder.measureTextLayout`.
    runs*: ArrayView[UiTextStyleRun]
      ## Style overrides for byte ranges of `text` (see `textRuns`). Borrowed, typically
      ## allocated on the frame arena (`allocTextRuns`); the arrangement cache copies them.
      ## The node's own text properties apply wherever no run overrides them.
    measuredTextSizeCache*: Vec2
      ## Cached measured size of the laid-out text, invalidated by `measuredTextDirty`.
    measuredTextDirty*: bool
      ## When true, `measuredTextSizeCache` must be recomputed.

  UiNodeAnchor* = object
    ## Anchor definition for a node: anchor points are fractions (0..1) of the parent
    ## size; offsets are added in pixels. Resolved during the post-processing pass when
    ## `AnchorX`/`AnchorY` flags are set.
    topLeft*: Vec2
      ## Anchor fraction for the node's top-left corner (x = left, y = top).
    bottomRight*: Vec2
      ## Anchor fraction for the node's bottom-right corner (x = right, y = bottom).
    topLeftOffset*: Vec2
      ## Pixel offset added to the top-left anchor position.
    bottomRightOffset*: Vec2
      ## Pixel offset added to the bottom-right anchor position.
    pivot*: Vec2
      ## Fraction (0..1) of the node's own size used as the anchor pivot.
    offset*: Vec2
      ## Extra pixel offset applied to the resolved anchored position.

  UiCustomLayoutProc* = proc(b: var UiBuilder, nodeIdx: int, userData: int) {.raises: [].}
    ## Callback that positions/measures the children of node `nodeIdx` during layout
    ## (custom layout / custom child layout).

  UiNodeCustomLayout* = object
    ## Pair of a custom layout callback and its user data.
    layoutProc*: UiCustomLayoutProc
      ## The layout callback (nil = no custom layout).
    userData*: int
      ## Opaque value passed back to `layoutProc`.

  UiDeferredBuildProc* = proc(b: var UiBuilder, nodeIdx: int, userData: int) {.nimcall, raises: [].}
    ## Callback whose body builds a node's children; executed during `flushDeferredNodes`
    ## at `endUiFrame` (after the whole tree has been described).

  UiDragUserData* = ref object of RootObj
    ## Base type for application-defined drag payloads.

  UiExternalDragUserData* = ref object of UiDragUserData
    ## Payload of a drag coming from outside the application (OS drag and drop).
    ## `files` / `texts` are only filled once `dropped` is true, since platforms
    ## only deliver the payload on release.
    files*: seq[string]
    texts*: seq[string]
    dropped*: bool

  UiDragUiCallback* = proc(b: var UiBuilder, userData: UiDragUserData, canDrop: bool) {.nimcall, raises: [].}
    ## Callback that builds the contents of the tooltip shown during a drag.

  UiDeferredNode* = object
    ## A node whose child-building is deferred to `endUiFrame` (see `deferBuild`).
    nodeIdx*: int
      ## Index of the node whose children the callback builds.
    buildProc*: UiDeferredBuildProc
      ## The deferred build callback.
    userData*: int
      ## Opaque value passed back to `buildProc`.
    storageParentStack: seq[UiNodeId]
      ## Storage-parent stack to restore while running `buildProc`.
    focusScopeStack: seq[UiNodeId]
      ## Logical focus-scope stack to restore while running `buildProc`.

  UiVirtualTree* = object
    ## A buffered subtree that is inserted into the actual tree under `parent`
    ## during `endUiFrame`. `nodes` is the full flat list of `UiNode`s forming
    ## the subtree (or forest); internal `parent`/`lastChild`/`nextSibling` links
    ## are relative to this list. The side arrays (texts, styles, gaps, anchors,
    ## transforms, customCommands, customLayouts) hold the sub-data referenced by
    ## the nodes' 1-based indices; they are appended to the frame's own arrays on
    ## insertion and the node indices are remapped accordingly. `animations` holds
    ## per-field animations (by `UiNode` byte-offset) applied to this subtree.
    parent*: UiNodeId
      ## Node under which this subtree is inserted at `endUiFrame`.
    nodes*: seq[UiNode]
      ## Flat list of nodes forming the subtree (or forest).
    animations*: seq[UiFieldAnimation]
      ## Per-field animations applied to the subtree's root node.
    texts*: seq[UiNodeText]
      ## Side-array: node text data referenced by 1-based `textIndex`.
    styles*: seq[UiStyle]
      ## Side-array: node styles referenced by 1-based `styleIndex`.
    gaps*: seq[float32]
      ## Side-array: node gaps referenced by 1-based `gapIndex`.
    anchors*: seq[UiNodeAnchor]
      ## Side-array: node anchors referenced by 1-based `anchorIndex`.
    transforms*: seq[UiNodeTransform]
      ## Side-array: node transforms referenced by 1-based `transformIndex`.
    customCommands*: seq[ArrayView[UiRenderCommand]]
      ## Side-array: custom render commands referenced by 1-based `commandsIndex`.
    customLayouts*: seq[UiNodeCustomLayout]
      ## Side-array: custom layouts referenced by 1-based `customLayoutIndex`/`customChildLayoutIndex`.
    semantics*: seq[UiSemantics]
      ## Side-array: semantic accessibility metadata referenced by 1-based `semanticsIndex`.
    # Persistent (frame-independent) copies of custom render command data and the
    # vertex buffers they reference. Required because a virtual node outlives the
    # frame arena the original commands/vertices were allocated in; the
    # `customCommands` ArrayViews point into `commandData`, and each command's
    # `vertexData` is repointed into `commandVertices`.
    commandData*: seq[UiRenderCommand]
      ## Persistent copy of custom render command data (outlives the frame arena).
    commandVertices*: seq[UiVertex]
      ## Persistent copy of the vertex buffers referenced by `commandData`.

  UiNodeTransform* = object
    ## 2D affine transform applied to a node at render time (offset/rotation/scale about a pivot).
    offset*: Vec2
      ## Translation offset in pixels, applied about `pivot`.
    rotation*: float32
      ## Rotation in radians, applied about `pivot`.
    scale*: Vec2
      ## Scale factors, applied about `pivot`.
    pivot*: Vec2
      ## Fraction (0..1) of the node's size used as the transform origin.

  UiFrameContext* = object
    ## Per-frame environment passed to `beginUiFrame`.
    viewportSize*: Vec2
      ## Size of the render viewport in pixels (becomes the root node's size).
    animationTick*: float32
      ## Time elapsed since the previous frame, used to step animations.
    time*: float32
      ## Accumulated wall-clock time of the UI session.
    input*: UiInputSnapshot
      ## Raw input for this frame.
    eventMode*: UiEventMode
      ## When registered event handlers run; see `UiEventMode`.

  UiRenderCommandKind* = enum
    ## Kind of draw operation an `UiRenderCommand` represents. The renderer interprets
    ## only the relevant payload fields for each kind.
    CmdRectFill
      ## Filled rounded rectangle (`pos`, `size`, `color`, `radius`).
    CmdRectStroke
      ## Rectangle outline (`pos`, `size`, `color`, `thickness`, `radius`).
    CmdCircleFill
      ## Filled circle (`pos` = center, `radius`).
    CmdLine
      ## Line segment (`pos` -> `pos2`, `thickness`, `color`).
    CmdText
      ## Text glyphs (`imageId` = font atlas, `textIndex`, `pos`, `color`).
    CmdImage
      ## Textured quad (`imageId`, `pos`, `size`, `uv0`, `uv1`, `samplerMode`).
    CmdClipPush
      ## Push a clip rectangle (intersected with the current clip stack).
    CmdClipPop
      ## Pop the top clip rectangle.
    CmdTransformPush
      ## Push an affine transform (`pivot`, `offset`, `scale`, `rotation`, `transformOrigin`).
    CmdTransformPop
      ## Pop the top transform.
    CmdRawVertices
      ## User-supplied vertex batch (`vertexData`, `vertexCount`, `materialId`, `materialUniform`).
    CmdRenderTarget
      ## Bind `imageId` with pixel `size` and clear it; zero restores the main target.

  UiImageId* = distinct uint64
    ## Handle identifying a texture (image, font atlas, or render target) for `CmdImage`/`CmdText`.

  TextureSamplerMode* {.pure.} = enum
    ## Texture filtering mode for image/text render commands.
    Linear
      ## Bilinear filtering (smooth scaling).
    Nearest
      ## Nearest-neighbor filtering (crisp pixels).

  UiRenderCommand* = object
    ## A single renderer-agnostic draw command. Only the fields relevant to `kind` are used.
    kind*: UiRenderCommandKind
      ## Which draw operation this command performs.
    nodeIndex*: int32 = -1
      ## Index of the owning node (for hover/debug); -1 when not associated with a node.
    textIndex*: uint16 = 0
      ## Index into the frame's text array for `CmdText`.
    clipDepth*: uint16
      ## Clip-stack depth in effect when this command was emitted.
    color*: UiColor
      ## Primary color (fill, stroke, line, or text color).
    pos*: Vec2
      ## Primary position: rect origin, circle center, or text baseline origin.
    pos2*: Vec2
      ## Secondary position: line end point.
    size*: Vec2
      ## Size for `CmdRectFill`/`CmdRectStroke`/`CmdImage`.
    uv0*: Vec2
      ## Texture UV minimum for `CmdImage` (default (0,0)).
    uv1*: Vec2
      ## Texture UV maximum for `CmdImage` (default (1,1)).
    samplerMode*: TextureSamplerMode
      ## Texture filtering for `CmdImage`.
    radius*: float32
      ## Corner radius (`CmdRectFill`/`CmdRectStroke`) or circle radius (`CmdCircleFill`).
    thickness*: float32
      ## Line/stroke thickness (`CmdLine`/`CmdRectStroke`).
    imageId*: UiImageId
      ## Texture handle for `CmdImage` or font atlas for `CmdText`.
    premultipliedAlpha*: bool
      ## Cached images contain premultiplied color and require ONE/SRC_ALPHA blending.
    textRenderMode*: UiTextRenderMode
      ## Compositing mode for text meshes (`CmdText`, or `CmdRawVertices`
      ## produced by `UiBuildTextMeshFn`). When not `Gray`, `color` carries the
      ## straight text color to use as the per-draw LCD blend constant and the
      ## renderer must sample the atlas with nearest filtering.
    opaqueLcd*: bool
      ## `CmdRenderTarget`: the bound cache asserts an opaque background behind
      ## all text, so LCD text inside it composites with alpha preservation.
    vertexData*: ptr UncheckedArray[UiVertex]
      ## Vertex pointer for `CmdRawVertices`.
    vertexCount*: int32
      ## Number of vertices in `vertexData`.
    vertexCoordinatesLocal*: bool
      ## Custom raw vertices are relative to node content; translated at render time.
    transformOrigin*: Vec2
      ## Transform origin used by `CmdTransformPush`.
    pivot*: Vec2
      ## Pivot (fraction of node size) for `CmdTransformPush`.
    offset*: Vec2
      ## Translation offset for `CmdTransformPush`.
    scale*: Vec2
      ## Scale for `CmdTransformPush`.
    rotation*: float32
      ## Rotation (radians) for `CmdTransformPush`.
    materialId*: MaterialId
      ## Material/pipeline for `CmdRawVertices`.
    materialUniform*: ArrayView[uint8]
      ## Material uniform data for `CmdRawVertices`.

  UiFrameOutput* = object
    ## Result of a frame's interaction + build: hover/press/scroll/drag/click state plus
    ## the emitted render commands. Queried via `wasHovered`/`wasPressed`/`wasClicked` etc.
    hoveredId*: UiNodeId
      ## Node currently under the cursor (none if nothing).
    hoveredIndex*: int
      ## Frame index of `hoveredId` (-1 if none).
    scrolledId*: UiNodeId
      ## Scrollable node currently under the cursor / being middle-drag scrolled.
    scrolledIndex*: int
      ## Frame index of `scrolledId` (-1 if none).
    hoverBeganId*: UiNodeId
      ## Node the cursor entered this frame (none if none).
    hoverEndedId*: UiNodeId
      ## Node the cursor left this frame (none if none).
    pressedId*: UiNodeId
      ## Node on which the left button was pressed this frame.
    heldId*: UiNodeId
      ## Node currently held by the left button.
    draggedId*: UiNodeId
      ## Node being dragged (held + moved, or released after a drag) this frame.
    pressedIndex*: int
      ## Frame index of `pressedId`.
    heldIndex*: int
      ## Frame index of `heldId`.
    draggedIndex*: int
      ## Frame index of `draggedId`.
    rightPressedId*: UiNodeId
      ## Node on which the right button was pressed this frame.
    rightPressedIndex*: int
      ## Frame index of `rightPressedId`.
    clickedId*: UiNodeId
      ## Node released by the left button over the node it was pressed on.
    clickedIndex*: int
      ## Frame index of `clickedId`.
    pressedClickCount: uint8
      ## Click count from the left press, preserved while the button is held.
    clickedClickCount: uint8
      ## Click count from the press associated with `clickedId`.
    rightClickedId*: UiNodeId
      ## Node released by the right button over the node it was pressed on.
    rightClickedIndex*: int
      ## Frame index of `rightClickedId`.
    commandLayers*: seq[seq[UiRenderCommand]]
      ## Render commands grouped by layer (e.g. windows vs overlays) before flattening.
    commands*: seq[UiRenderCommand]
      ## All render commands of the frame, concatenated from `commandLayers`.

  UiNode* = object
    ## A single node in the UI tree. Stored as a flat array entry; tree structure is
    ## expressed via integer indices (not heap pointers). `-1` indices mean "none".
    id*: UiNodeId
      ## Stable per-frame identifier (see `UiNodeId`).
    parent*: int32
      ## Index of this node's parent in `UiFrame.nodes` (-1 for the root).
    lastChild*: int32
      ## Index of the last child; the child ring is traversed from `nextSibling` of the tail to the tail (-1 if no children).
    nextSibling*: int32
      ## Index of the next sibling in the child ring (-1 for the only/last child).
    flags*: UiFlags
      ## Behavior flags (see `UiFlag`).
    pos*: Vec2
      ## Position relative to the parent's content origin.
    size*: Vec2
      ## Resolved size of the node.
    minSize*: Vec2
      ## Minimum size clamp applied by `clampNodeSize`.
    maxSize*: Vec2
      ## Maximum size clamp applied by `clampNodeSize`.
    cursor*: Vec2
      ## Current layout cursor (where the next child is placed) within this node.
    contentExtent*: Vec2
      ## Accumulated extent of children/content, used by `Fit` sizing.
    renderParent*: int32
      ## Index of the node this node is drawn under in the render tree (for layering / render-under); -1 = its tree parent.
    renderChildLast*: int32
      ## Index of the last child in render order; -1 if none.
    renderSibling*: int32
      ## Index of the next sibling in render order; -1 if none.
    layerIndex*: int32 = 0
      ## Layer index inherited from the parent (determines render layer).

    # Indices into arrays in the UiBuilder
    textIndex*: uint16
      ## 1-based index into `UiFrame.texts`; 0 = no text.
    anchorIndex*: uint16
      ## 1-based index into `UiFrame.anchors`; 0 = none.
    gapIndex*: uint16
      ## 1-based index into `UiFrame.gaps`; 0 = none (gap 0).
    styleIndex*: uint16
      ## 1-based index into `UiFrame.styles` (or a theme `UiStyleIndex`); 0 = default.
    transformIndex*: uint16
      ## 1-based index into `UiFrame.transforms`; 0 = none.
    commandsIndex*: uint16
      ## 1-based index into `UiFrame.customCommands`; 0 = none.
    customLayoutIndex*: uint16
      ## 1-based index into `UiFrame.customLayouts`; 0 = none.
    customChildLayoutIndex*: uint16
      ## 1-based index into `UiFrame.customLayouts` for child layout; 0 = none.
    semanticsIndex*: uint16
      ## 1-based index into `UiFrame.semantics`; 0 = none.
    textSnap*: UiTextSnap
      ## Text snapping for this node's text and, for axes not `Inherit`, all descendants.
      ## Set via `textSnap`.

    when defined(nuiDebug):
      debugName*: string
        ## Human-readable name for debugging/inspection.
      postProcessCounter*: int32
        ## Debug counter of how many times this node was post-processed in a frame.
    when not defined(nimony) and defined(nuiDebug):
      debugSourceFile*: string
        ## Source file where the node was created (debug only).
      debugSourceLine*: int32
        ## Source line where the node was created (debug only).
      debugSourceColumn*: int32
        ## Source column where the node was created (debug only).

  UiFrame* = object
    ## One frame's UI tree and its side data. Swapped with `previousFrame` each frame so
    ## state survives across rebuilds.
    arena*: ptr Arena
      ## Arena allocator backing this frame's transient data.
    arenaCheckpoint*: uint64
      ## Checkpoint to restore the arena at the next `beginUiFrame`.
    nodes*: seq[UiNode]
      ## Flat list of all nodes in the tree.
    nodeIdToIndex*: Table[uint64, int]
      ## Maps node ID -> index in `nodes` for fast lookup.
    duplicateNodeIds*: Table[uint64, seq[int]]
      ## Records nodes that shared an ID (duplicate ID detection).
    texts*: seq[UiNodeText]
      ## Side-array: node text data (1-based `textIndex`).
    styles*: seq[UiStyle]
      ## Side-array: node styles (1-based `styleIndex`); starts with a copy of the theme styles.
    gaps*: seq[float32]
      ## Side-array: node gaps (1-based `gapIndex`).
    anchors*: seq[UiNodeAnchor]
      ## Side-array: node anchors (1-based `anchorIndex`).
    transforms*: seq[UiNodeTransform]
      ## Side-array: node transforms (1-based `transformIndex`).
    customCommands*: seq[ArrayView[UiRenderCommand]]
      ## Side-array: custom render commands (1-based `commandsIndex`).
    customLayouts*: seq[UiNodeCustomLayout]
      ## Side-array: custom layouts (1-based `customLayoutIndex`/`customChildLayoutIndex`).
    semantics*: seq[UiSemantics]
      ## Side-array: semantic accessibility metadata (1-based `semanticsIndex`).
    focusItems*: seq[UiFocusItem]
      ## Focusable nodes in deterministic build order for this frame.
    focusScopes*: seq[UiFocusScope]
      ## Logical focus scopes registered in build order for this frame.

  UiNodeStorageData* = ref object of RootObj
    ## Base type for custom data for widgets. Create subtype and access using `proc nodeStorage`

  UiNodeStorage* = object
    ## Per-node storage entry; keyed by node ID in `UiBuilder.nodeStorage`.
    data*: UiNodeStorageData
      ## The widget's custom storage (nil if none).
    lastAccess*: uint64
      ## Frame index of last access; used by GC to drop stale entries.
    parents*: seq[UiNodeId]
      ## Storage-parent chain this entry belongs to.
    clearOldChildren*: bool
      ## When true, storage of non-rendered children is not kept alive.
    rememberedFocusChild*: UiNodeId
      ## Next scope or focusable item along this scope's last focused path.

  UiTextArrangementCacheEntry = object
    ## Cache entry mapping a (text, font, size, maxWidth) tuple to a laid-out `UiTextArrangement`.
    key*: uint64
      ## Hash key identifying the arrangement inputs.
    text*: UiString
      ## The text that was arranged.
    fontSize*: float32
      ## Font size at arrangement time.
    fontId*: UiFontId
      ## Font face used.
    textFlags*: UiTextFlags
      ## Style flags used (part of the cache key).
    lastUsedTick*: uint64
      ## Tick of last use; drives LRU eviction.
    maxWidth*: float32
      ## Wrap width used (<= 0 means no wrap).
    layout*: UiTextLayoutOptions
      ## Layout overrides used (part of the cache key).
    runs: seq[UiTextStyleRun]
      ## Copy of the style runs used (part of the cache key).
    arrangement*: UiTextArrangement
      ## The cached text arrangement (glyph positions, no atlas UVs).

  UiMeasureTextFn* = proc(text: openArray[char], fontId: UiFontId, fontSize: float32, maxWidth: float32, textFlags: UiTextFlags): UiTextArrangement {.raises: [].}
    ## Callback that shapes/wraps `text` into a cached `UiTextArrangement` (no atlas UVs).
  UiMeasureTextLayoutFn* = proc(text: openArray[char], fontId: UiFontId, fontSize: float32, maxWidth: float32, textFlags: UiTextFlags, layout: UiTextLayoutOptions): UiTextArrangement {.raises: [].}
    ## Like `UiMeasureTextFn`, with line layout overrides.
  UiMeasureStyledTextFn* = proc(text: openArray[char], fontId: UiFontId, fontSize: float32, maxWidth: float32, textFlags: UiTextFlags, layout: UiTextLayoutOptions, runs: openArray[UiTextStyleRun], sizeScale: float32): UiTextArrangement {.raises: [].}
    ## Like `UiMeasureTextLayoutFn`, with style runs applied; `sizeScale` (the builder's `fontScale`)
    ## multiplies the run font sizes. Produces one arrangement for the whole text.
  UiBuildTextMeshFn* = proc(arrangement: UiTextArrangement, pos: Vec2,
    screenOffset: Vec2, color: UiColor, transform: UiAffine2,
    mode: UiTextRenderMode, snap: UiTextSnap): tuple[data: ptr UncheckedArray[UiVertex], count: int, mode: UiTextRenderMode] {.raises: [].}
    ## Callback that rasterizes `arrangement` into renderer-owned `UiVertex` data (runs during render-command build).
    ## `snap` selects per-axis glyph snapping (`Inherit` axes follow the renderer's global flags).
    ## `mode` requests the compositing mode; the returned `mode` is the effective
    ## one after renderer-side fallbacks (transform, color glyphs, LCD disabled).
  UiOpenUrlFn* = proc(url: string): bool {.nimcall, raises: [].}
    ## Optional callback that asks the host application to open a URL.
  UiReadClipboardFn* = proc(): string {.nimcall, raises: [].}
    ## Optional callback that returns the platform clipboard text.
  UiWriteClipboardFn* = proc(text: string): bool {.nimcall, raises: [].}
    ## Optional callback that writes text to the platform clipboard.
  UiNextFrameAction* = proc() {.closure, gcsafe, raises: [].}
    ## Application callback deferred until the start of the next UI frame.

  UiTextInputRequest* = object
    ## Frame-local request for platform text input and IME candidate placement.
    active*: bool
    rectPos*: Vec2
    rectSize*: Vec2
    cursorOffset*: float32

  DragData* = object
    ## Data for the current drag operation, owned by `UiBuilder`.
    nodeId*: UiNodeId
      ## Node that is currently being dragged (`noneNodeId` if no drag).
    userData*: UiDragUserData
      ## Application-defined data associated with the drag.
    canDrop*: bool
      ## Whether the drop target processed most recently this frame accepts the drag.
    uiCallback*: UiDragUiCallback
      ## Callback that builds the drag tooltip contents.
    external*: bool
      ## True when the drag comes from outside the application. `nodeId` is then
      ## `externalDragNodeId()` and `userData` a `UiExternalDragUserData`.

  UiCreateCacheTextureFn* = proc(userData: pointer, width, height: int): UiImageId {.nimcall, raises: [].}
  UiFreeCacheTextureFn* = proc(userData: pointer, image: UiImageId) {.nimcall, raises: [].}

  UiSvgImage* = object
    ## Premultiplied RGBA texture region. The host keeps it alive until builder teardown.
    imageId*: UiImageId
    uv0*, uv1*: Vec2
    error*: string

  UiRasterizeSvgFn* = proc(userData: pointer, source: string,
    width, height: int): UiSvgImage {.nimcall, gcsafe, raises: [].}
    ## Optional SVG provider; caches rasterizations at the requested pixel size.

  UiWidgetCache = object
    image: UiImageId
    size, viewport: Vec2
    ready: bool
    bakedLcdOpaque: bool
      ## Whether the cache was painted with LCD text in opaque-cache mode;
      ## a changed LCD state forces a repaint.
    release: UiFreeCacheTextureFn
    context: pointer

  UiBuilder* = object
    ## The central UI object. Owns the current and previous frames, the node stack,
    ## ID scopes, theme styles, animations, node storage, and frame output. Mutators
    ## return `var UiBuilder` (`.discardable`) so calls chain.
    backendType*: UiBackendType
      ## Rendering environment used to select backend-appropriate UI behavior.
    cachingEnabled*: bool = true
      ## Enable subtree texture caching. Disabling releases caches when rendering the frame.
    textLcdEnabled*: bool
      ## Allow LCD subpixel compositing for direct text draws and opt-in opaque
      ## caches. Hosts enable it when their renderer supports the LCD blend
      ## state; changing it invalidates affected widget caches automatically.
    cacheCaptureDepth: int
      ## Nonzero while render commands are captured into a widget cache.
    activeTextSnap: UiTextSnap
      ## Snapping inherited from ancestors while building render commands.
    cacheCaptureOpaqueLcd: bool
      ## Whether the cache currently being captured asserts opaque LCD text.
    createCacheTextureFn*: UiCreateCacheTextureFn
    freeCacheTextureFn*: UiFreeCacheTextureFn
    cacheTextureUserData*: pointer
      ## Host context for the optional texture callbacks. Clear caches before replacing it.
    widgetCaches: Table[uint64, UiWidgetCache]
    stack*: seq[int]
      ## Index stack of nodes currently being built (innermost last); mirrors the begin/end nesting.
    nodeIdStack*: seq[UiNodeId]
      ## Parallel stack of node IDs matching `stack`.
    # Composed ID scopes from pushId/popId; mixed into child node IDs.
    idScopeStack*: seq[uint64]
      ## Active `pushId`/`popId` ID scopes, mixed into child node IDs.
    storageParentStack: seq[UiNodeId]
      ## Stack of storage-parent node IDs for scoping child node storage.
    focusScopeStack: seq[UiNodeId]
      ## Logical focus ancestry, independent of render-tree parentage.
    # Per-parent counter used for deterministic auto-generated child IDs.
    autoChildCounter*: seq[uint32]
      ## Per-node counter producing deterministic auto-generated child IDs.
    frame*: UiFrame
      ## The frame currently being built.
    previousFrame*: UiFrame
      ## The previous frame (swapped each `beginUiFrame`); source of stable state.
    frameCtx*: UiFrameContext
      ## Per-frame environment (viewport, input, time).
    previousOutput*: UiFrameOutput
      ## Output of the previous frame; queried by `wasHovered`/`wasClicked` etc.
    frameOutput*: UiFrameOutput
      ## Output produced for the current frame.
    themeStyles*: seq[UiStyle]
      ## Named theme styles addressed by `UiStyleIndex`.
    themeStyleIndices*: Table[string, uint16]
      ## Case-sensitive names and aliases for widget theme slots.
    themeTextStyles*: seq[UiNodeText]
      ## Named theme text styles addressed by `UiTextStyleIndex`.
    themeTextStyleIndices*: Table[string, uint16]
      ## Case-sensitive names and aliases for text theme slots.
    animations*: seq[UiAnimation]
      ## Active per-node animations.
    animationSpeed*: float32 = 1.0'f32
    textArrangementCacheCapacity*: int
      ## Global multiplier applied to every animation track's speed.
    configuringAnimationStack*: seq[bool]
      ## Per-node flag: whether an `animate:` block is active (gates `...Anim` mutators).
    animationTriggerStack*: seq[bool]
      ## Per-node flag: whether new animation tracks may be created this frame.
    anythingAnimating*: bool
      ## True if any animation is actively stepping this frame.
    renderedOnDemandLastPoll: bool
      ## Whether the previous render-on-demand poll had a real activity trigger.
    anyHoverChangeWanted: bool
      ## Set during a frame by `wantsAnyHoverChange`: any hovered-node change must re-render.
    antialiasMeshWidth*: float32
      ## Width in pixels of alpha fringes around rectangle fill and border meshes; zero disables them.
    windows*: UiNodeId
      ## ID of the window-space root node (windows layer).
    overlays*: UiNodeId
      ## ID of the overlay root node (drawn above windows).
    focusedNode*: UiNodeId
      ## ID of the currently focused node (for keyboard/text input).
    focusNavigationHandled: bool
      ## Whether directional focus navigation moved focus at frame start.
    focusChangedByKeyboard: bool
      ## Whether Tab or directional keyboard navigation changed focus this frame.
    nextFrameActions: seq[UiNextFrameAction]
    eventHandlers: Table[uint64, seq[UiEventHandlerEntry]]
      ## Handlers registered while building the current frame, keyed by node ID.
    uiEvents: seq[UiEvent]
      ## This frame's events with routing info, resolved in `beginUiFrame`.
    eventHoverId: UiNodeId
      ## Node under the pointer after the last routed event (carried across frames).
    eventPressedIds: array[UiMouseButton, UiNodeId]
      ## Node each button went down on; receives moves/releases while held (pointer capture).
    pendingSemanticRequests: seq[UiSemanticRequest]
    semanticRequests: seq[UiSemanticRequest]
    semanticRequestConsumed: seq[bool]
      ## Application actions queued during construction and run before next-frame interaction.
    debugDrawGridLines*: bool
      ## When true, draw layout grid/debug guides.
    showDebugPanel*: bool = false
      ## Toggle the node-inspector debug panel.
    showDebugPanel2*: bool = false
      ## Toggle the secondary debug panel.
    showThemeEditor*: bool = false
      ## Toggle the live theme editor.
    fontAtlasImageId*: UiImageId
      ## Image ID of the font atlas texture.
    rasterizeSvgFn*: UiRasterizeSvgFn
    svgUserData*: pointer
      ## Host-owned SVG provider. Clear widget caches before replacing or destroying it.

    nodeStorage: Table[uint64, UiNodeStorage]
      ## Node-ID -> storage map; GC'd by `collectGarbage` at `endUiFrame`.

    currentNode: ptr UiNode
      ## Pointer to the node currently being built (innermost begin/endNode).
    currentParent: ptr UiNode
      ## Pointer to the parent of the current node (nil at root).
    lastNode: ptr UiNode
      ## Pointer to the node finished most recently.
    lastNodeIndex: int
      ## Index of `lastNode`.

    sentinelNode: ref UiNode

    defaultText*: UiNodeText
      ## Default text style applied to new nodes.
    defaultStyle*: UiStyle
      ## Default visual style applied to new nodes.
    defaultAnchor*: UiNodeAnchor
      ## Default (empty) anchor returned when a node has no anchor.
    defaultTransform*: UiNodeTransform
      ## Default (identity) transform returned when a node has none.
    defaultCustomCommands*: ArrayView[UiRenderCommand]
      ## Default (empty) custom-command view returned when a node has none.
    defaultCustomLayout*: UiNodeCustomLayout
      ## Default (no-op) custom layout returned when a node has none.

    deferredNodes*: seq[UiDeferredNode]
      ## Nodes whose child-building is deferred to `flushDeferredNodes`.
    virtualNodes*: seq[UiVirtualTree]
      ## Buffered virtual subtrees to splice in at `endUiFrame`.
    retiredVirtualNodes: seq[UiVirtualTree]
    retiredVirtualNodesPrev: seq[UiVirtualTree]
      ## Virtual subtrees removed during the current and the previous frame. They
      ## are kept alive because those frames still reference their command data.
    virtualNodeAnimations*: Table[uint64, seq[UiFieldAnimation]]
      ## Per virtualized node ID, the animations to attach to its virtual node.

    textArrangementLookup: Table[uint64, int]
      ## Maps a text-arrangement key to its cache index.
    textArrangementEntries: seq[UiTextArrangementCacheEntry]
      ## LRU cache of text arrangements.
    textArrangementTick: uint64
      ## Monotonic tick used for LRU eviction.
    measureText*: UiMeasureTextFn
      ## Callback that lays out text (set at `newBuilder`).
    measureTextLayout*: UiMeasureTextLayoutFn
      ## Optional; without it layout overrides are ignored by measurement.
    measureStyledText*: UiMeasureStyledTextFn
      ## Optional; without it text runs are ignored by measurement and rendering.
    buildTextMesh*: UiBuildTextMeshFn
      ## Optional callback that builds text meshes (set at `newBuilder`).
    openUrlFn*: UiOpenUrlFn
      ## Optional callback supplied by the host application for opening URLs.
    readClipboardFn*: UiReadClipboardFn
      ## Optional platform clipboard reader used by text-editing widgets.
    writeClipboardFn*: UiWriteClipboardFn
      ## Optional platform clipboard writer used by text-editing widgets.
    textInputRequest*: UiTextInputRequest
      ## Text-input activation and IME location requested by the focused widget this frame.
    fonts*: Table[string, UiFontId]
      ## Maps font names to loaded font IDs.
    fontScale*: float32
      ## Global scale applied to font sizes (DPI/accessibility).

    # Event tracing for debugging: maps a node id to the sequence of events
    # recorded for that node during the current frame. Cleared at frame start.
    eventTraces*: Table[uint64, seq[string]]
      ## Per-node sequence of recorded events (when tracing is enabled).
    # Controls which nodes have their events recorded. In `TraceNodeId` mode,
    # only events for `traceNodeId` are recorded.
    traceMode*: UiTraceMode
      ## Which nodes have their events recorded (see `UiTraceMode`).
    traceNodeId*: UiNodeId
      ## Node to trace when `traceMode == TraceNodeId`.

    # Middle-click drag scrolling: while the middle mouse button is held over a
    # scrollable node, the offset of the cursor from the drag start drives the
    # scroll position. `middleDragScroll` holds the per-frame scroll delta (in
    # pixels) to apply during the current frame's build.
    middleDragActive*: bool
      ## True while a middle-button drag-scroll is in progress.
    middleDragScrollStart*: Vec2
      ## Cursor position where the middle-drag scroll started.
    middleDragScroll*: Vec2
      ## Per-frame scroll delta (pixels) from the middle-drag.

    dragData*: DragData
      ## Current drag operation data (node id + user pointer).
    externalDropConsumed*: bool
      ## Set during a frame when a drop target handled (accepted or rejected) an OS drop.
      ## Reset at the start of every frame.

  UiClipRect* = object
    ## An axis-aligned clipping rectangle.
    x*, y*, w*, h*: float32
      ## Top-left origin (`x`,`y`) and size (`w`,`h`), in pixels.

const
  DefaultAnimationSpeed* = 18.0'f32

type
  UiStyleIndex* = enum
    ## Named theme style slots in `UiBuilder.themeStyles`. Slots are 1-based when
    ## used as node `styleIndex` (slot 0 / `None` means "unset"). `initDefaultThemeStyles`
    ## fills these from `UiStyleIndexDefault` through `UiStyleIndex.high`.
    UiStyleIndexNone
      ## Sentinel: no style assigned.
    UiStyleIndexDefault
      ## Default node style; also copied into `UiBuilder.defaultStyle`.
    UiStyleIndexWindow
      ## Window frame (border + rounded corners).
    UiStyleIndexWindowTitleBar
      ## Window title bar background.
    UiStyleIndexButton
      ## Button background.
    UiStyleIndexButtonHover
      ## Button background while hovered.
    UiStyleIndexCheckbox
      ## Checkbox box background.
    UiStyleIndexCheckboxHover
      ## Checkbox box background while hovered.
    UiStyleIndexCheckboxMark
      ## Checkbox check mark fill.
    UiStyleIndexSlider
      ## Slider container.
    UiStyleIndexSliderTrack
      ## Slider track background.
    UiStyleIndexSliderTrackHover
      ## Slider track background while hovered.
    UiStyleIndexSliderFill
      ## Slider fill (selected portion).
    UiStyleIndexSliderHandle
      ## Slider handle.
    UiStyleIndexScrollBar
      ## Scrollbar background.
    UiStyleIndexScrollBarHandle
      ## Scrollbar handle.
    UiStyleIndexScrollBarHandleHover
      ## Scrollbar handle while hovered.
    UiStyleIndexWindowContent
      ## Window content area.
    UiStyleIndexWindowResizeHandle
      ## Window resize-handle grip.
    UiStyleIndexTabBarHeader
      ## Tab bar header strip.
    UiStyleIndexTabBarItem
      ## Inactive tab item.
    UiStyleIndexTabBarItemActive
      ## Active tab item.
    UiStyleIndexTabBarContent
      ## Tab content panel.
    UiStyleIndexTextField
      ## Text field background.
    UiStyleIndexTextFieldFocused
      ## Text field background while focused.
    UiStyleIndexTextFieldHint
      ## Text field placeholder/hint.
    UiStyleIndexTextCursor
      ## Text field caret.
    UiStyleIndexMenu
      ## Menu popup background.
    UiStyleIndexMenuItem
      ## Menu item background.
    UiStyleIndexMenuItemHover
      ## Menu item background while hovered.
    UiStyleIndexWindowTitleBarCollapseHover
      ## Window collapse button while hovered.
    UiStyleIndexMenuBar
      ## Menu bar background.
    UiStyleIndexPanel
      ## Generic panel/container.
    UiStyleIndexStage
      ## Top-level stage/root panel.
    UiStyleIndexCard
      ## Card container.
    UiStyleIndexHeader
      ## Section header bar.
    UiStyleIndexRow
      ## List row.
    UiStyleIndexRowAlt
      ## Alternating (zebra) list row.
    UiStyleIndexTooltip
      ## Tooltip popup.
    UiStyleIndexAccent
      ## Accent color block (base for `accentVariation`).
    UiStyleIndexCursor
    UiStyleIndexSelection
    UiStyleIndexSearchMatch
    UiStyleIndexMatchingText
    UiStyleIndexContext
    UiStyleIndexDiffInsertedLine
    UiStyleIndexDiffRemovedLine
    UiStyleIndexDiffChangedLine
    UiStyleIndexDiffInsertedText
    UiStyleIndexDiffRemovedText
    UiStyleIndexDiffChangedText
    UiStyleIndexPanelActive
      ## Active view surface.
    UiStyleIndexHeaderActive
      ## Active view header.
    UiStyleIndexMenuItemSelected
      ## Menu/list item background while selected (stronger than `UiStyleIndexMenuItemHover`).

  UiTextStyleIndex* = enum
    ## Named theme text-style slots in `UiBuilder.themeTextStyles`. Like `UiStyleIndex`,
    ## slots are 1-based as node `textIndex` (slot 0 / `None` means "unset"). `initDefaultThemeTextStyles`
    ## fills these from `UiStyleIndexDefaultText` up to `UiStyleIndexHeaderText`.
    UiTextStyleIndexNone
      ## Sentinel: no text style assigned.
    UiStyleIndexDefaultText
      ## Default text style; also copied into `UiBuilder.defaultText`.
    UiStyleIndexSmallText
      ## Small text.
    UiStyleIndexLargeText
      ## Large text.
    UiStyleIndexExtraLargeText
      ## Extra-large text (headings/display).
    UiStyleIndexButtonText
      ## Button label.
    UiStyleIndexMenuItemHoverText
      ## Menu item label while hovered.
    UiStyleIndexMenuItemText
      ## Menu item label.
    UiStyleIndexLabelText
      ## Form label.
    UiStyleIndexWindowText
      ## Window body text.
    UiStyleIndexWindowTitleBarText
      ## Window title bar text.
    UiStyleIndexWindowContentText
      ## Window content text.
    UiStyleIndexButtonHoverText
      ## Button label while hovered.
    UiStyleIndexCheckboxText
      ## Checkbox label.
    UiStyleIndexCheckboxHoverText
      ## Checkbox label while hovered.
    UiStyleIndexCheckboxMarkText
      ## Checkbox mark text/icon.
    UiStyleIndexSliderText
      ## Slider label.
    UiStyleIndexTabBarHeaderText
      ## Tab bar header text.
    UiStyleIndexTabBarItemText
      ## Inactive tab item text.
    UiStyleIndexTabBarItemActiveText
      ## Active tab item text.
    UiStyleIndexTabBarContentText
      ## Tab content text.
    UiStyleIndexTextFieldText
      ## Text field text.
    UiStyleIndexTextFieldFocusedText
      ## Text field text while focused.
    UiStyleIndexTextFieldHintText
      ## Text field hint/placeholder text.
    UiStyleIndexHeadingText
      ## Heading text.
    UiStyleIndexMutedText
      ## De-emphasized (muted) text.
    UiStyleIndexHeaderText
      ## Header/section-title text (last slot; `UiTextStyleCount`).
    UiStyleIndexDefaultMono
      ## Default monospace text style.
    UiStyleIndexCursorText
    UiStyleIndexErrorText
    UiStyleIndexWarningText
    UiStyleIndexInfoText
    UiStyleIndexHintText
    UiStyleIndexContextText
    UiStyleIndexSignatureActiveParamText
    UiStyleIndexSignatureActiveText
    UiStyleIndexSignatureInactiveParamText
    UiStyleIndexSignatureInactiveText
    UiStyleIndexRainbow0Text
    UiStyleIndexRainbow1Text
    UiStyleIndexRainbow2Text
    UiStyleIndexRainbow3Text
    UiStyleIndexRainbow4Text
    UiStyleIndexRainbow5Text
    UiStyleIndexRainbow6Text
    UiStyleIndexRainbow7Text
    UiStyleIndexRainbow8Text
    UiStyleIndexRainbow9Text
    UiStyleIndexTerminalAnsiBlackText
    UiStyleIndexTerminalAnsiRedText
    UiStyleIndexTerminalAnsiGreenText
    UiStyleIndexTerminalAnsiYellowText
    UiStyleIndexTerminalAnsiBlueText
    UiStyleIndexTerminalAnsiMagentaText
    UiStyleIndexTerminalAnsiCyanText
    UiStyleIndexTerminalAnsiWhiteText
    UiStyleIndexTerminalAnsiBrightBlackText
    UiStyleIndexTerminalAnsiBrightRedText
    UiStyleIndexTerminalAnsiBrightGreenText
    UiStyleIndexTerminalAnsiBrightYellowText
    UiStyleIndexTerminalAnsiBrightBlueText
    UiStyleIndexTerminalAnsiBrightMagentaText
    UiStyleIndexTerminalAnsiBrightCyanText
    UiStyleIndexTerminalAnsiBrightWhiteText
    UiStyleIndexMenuItemSelectedText
      ## Menu/list item label while selected.

const
  UiThemeStyleSlotCount* = int(UiStyleIndex.high)
  UiTextStyleCount* = int(UiTextStyleIndex.high)

func menuItemStyleIndex*(selected, hovered: bool): UiStyleIndex =
  ## Background style for a list/menu item. Selection wins over hover; an item
  ## that is neither uses the transparent `UiStyleIndexMenuItem`.
  if selected: UiStyleIndexMenuItemSelected
  elif hovered: UiStyleIndexMenuItemHover
  else: UiStyleIndexMenuItem

func menuItemTextStyleIndex*(selected, hovered: bool): UiTextStyleIndex =
  if selected: UiStyleIndexMenuItemSelectedText
  elif hovered: UiStyleIndexMenuItemHoverText
  else: UiStyleIndexMenuItemText

proc accentVariation*(base: UiColor, hueShift: float32, brightness: float32): UiColor =
  ## Derive a color from `base` by rotating hue (`hueShift` in turns, 0..1)
  ## and scaling brightness (V) by `brightness`. Used to generate the varied
  ## colored blocks in the demos from a single `Accent` theme color.
  let r = base.r
  let g = base.g
  let b = base.b
  let maxc = max(r, max(g, b))
  let minc = min(r, min(g, b))
  let d = maxc - minc
  var h = 0.0'f32
  if d > 0.00001'f32:
    if maxc == r:
      h = (g - b) / d
    elif maxc == g:
      h = (b - r) / d + 2.0'f32
    else:
      h = (r - g) / d + 4.0'f32
    h = h / 6.0'f32
    if h < 0.0'f32:
      h += 1.0'f32
  let s = if maxc <= 0.00001'f32: 0.0'f32 else: d / maxc
  let v = clamp(maxc * brightness, 0.0'f32, 1.0'f32)
  let hh = h + hueShift - floor(h + hueShift)
  let i = int(hh * 6.0'f32)
  let f = hh * 6.0'f32 - i.float32
  let p = v * (1.0'f32 - s)
  let q = v * (1.0'f32 - f * s)
  let t = v * (1.0'f32 - (1.0'f32 - f) * s)
  case i mod 6
  of 0: return UiColor(r: v, g: t, b: p, a: base.a)
  of 1: return UiColor(r: q, g: v, b: p, a: base.a)
  of 2: return UiColor(r: p, g: v, b: t, a: base.a)
  of 3: return UiColor(r: p, g: q, b: v, a: base.a)
  of 4: return UiColor(r: t, g: p, b: v, a: base.a)
  else: return UiColor(r: v, g: p, b: q, a: base.a)

func uiString*(s: string): UiString =
  ## Owned copy: keeps a ref to `s` so the content stays alive.
  return UiString(valueHash: nui_hash.hash(s), value: s)

func uiString*(s: openArray[char]): UiString =
  ## Borrowed view: no copy or allocation. The caller must keep the backing
  ## storage alive while the `UiString` is used (at least until the end of
  ## the frame). The arrangement cache copies views into `value` on insert.
  if s.len <= 0:
    return UiString(valueHash: nui_hash.hash(s), value: "")
  UiString(
    valueHash: nui_hash.hash(s),
    value: "",
    viewData: cast[ptr UncheckedArray[char]](unsafeAddr s[0]),
    viewLen: s.len,
  )

func isBorrowed*(s: UiString): bool {.inline.} =
  ## True when `s` holds a borrowed view instead of an owned string.
  s.viewData != nil

func hash*(s: UiString): Hash =
  return s.valueHash

func len*(s: UiString): int =
  if s.viewData != nil:
    return s.viewLen
  return s.value.len

func `[]`*(s: UiString, i: int): char {.inline.} =
  ## Allocation-free indexed access into owned or borrowed content.
  if s.viewData != nil:
    s.viewData[i]
  else:
    s.value[i]

template toOpenArray*(s: UiString): openArray[char] =
  ## View of the content without allocating. Valid as long as `s` and, for
  ## borrowed strings, the external backing storage are alive. Must be passed
  ## directly to an `openArray` parameter (it cannot be stored in a variable).
  block:
    if s.viewData != nil:
      toOpenArray(s.viewData, 0, s.viewLen - 1)
    elif s.value.len > 0:
      s.value.toOpenArray(0, s.value.high)
    else:
      s.value.toOpenArray(0, -1)

func value*(s: UiString): string =
  ## Owned string content. Copies borrowed views (allocates); use
  ## `toOpenArray` on hot paths to avoid allocations.
  if s.viewData != nil:
    if s.viewLen <= 0:
      return ""
    result = ""
    let destination = result.beginStore(s.viewLen)
    copyMem(destination, s.viewData, s.viewLen)
    result.endStore()
    return result
  return s.value

func contentEquals*(s: UiString, o: openArray[char]): bool =
  ## Allocation-free content comparison against a char slice.
  if s.len != o.len:
    return false
  for i in 0 ..< o.len:
    if s[i] != o[i]:
      return false
  return true

func toOwned*(s: UiString): UiString =
  ## Copy a borrowed view into the owned `value` (allocates once). Owned
  ## strings are returned unchanged.
  if s.viewData == nil:
    return s
  UiString(valueHash: s.valueHash, value: value(s))

proc ensureOwned*(s: var UiString) {.inline.} =
  ## Copy a borrowed view into `value` in place (allocates once if borrowed).
  if s.viewData != nil:
    s = s.toOwned

func `==`*(a, b: UiString): bool =
  if a.valueHash != b.valueHash:
    return false
  if a.len != b.len:
    return false
  for i in 0 ..< a.len:
    if a[i] != b[i]:
      return false
  return true

func `$`*(s: UiString): string {.inline.} =
  value(s)

func intersectClipRect*(a, b: UiClipRect): UiClipRect =
  ## Compute the intersection of two clip rectangles. Returns an empty rect if they don't overlap.
  let x1 = max(a.x, b.x)
  let y1 = max(a.y, b.y)
  let x2 = min(a.x + a.w, b.x + b.w)
  let y2 = min(a.y + a.h, b.y + b.h)
  UiClipRect(
    x: x1,
    y: y1,
    w: max(0.0'f32, x2 - x1),
    h: max(0.0'f32, y2 - y1),
  )

func isEmpty*(r: UiClipRect): bool {.inline.} =
  ## Returns true if the clip rect has zero or negative width/height.
  r.w <= 0.0'f32 or r.h <= 0.0'f32

func intersectsClipRect*(clipStack: seq[UiClipRect], cmdPos, cmdSize: Vec2): bool =
  ## Returns true if a rectangle at cmdPos with cmdSize intersects the topmost clip rect on the stack.
  if clipStack.len == 0:
    return true
  let clip = clipStack[^1]
  if isEmpty(clip):
    return false
  let cmdRight = cmdPos.x + cmdSize.x
  let cmdBottom = cmdPos.y + cmdSize.y
  cmdRight > clip.x and cmdPos.x < clip.x + clip.w and
    cmdBottom > clip.y and cmdPos.y < clip.y + clip.h

proc cachedMeasuredTextSize*(b: var UiBuilder, node: ptr UiNode): Vec2 {.raises: [].}
proc updateNodeFit*(b: var UiBuilder, n: ptr UiNode)
proc postProcessChildren*(b: var UiBuilder, idx: int): var UiBuilder {.discardable.}
proc clampNodeSize*(b: var UiBuilder, n: ptr UiNode) {.inline.}
proc updateParentAfterChildEnd(b: var UiBuilder, child: ptr UiNode)
proc removeStaleAnimations(b: var UiBuilder)
proc buildRenderCommands(b: var UiBuilder, idx: int, ox, oy: float32, inheritedLayoutIndex: int32,
  clipStack: var seq[UiClipRect], parentTransform: UiAffine2)
proc buildMeshRenderCommands(b: var UiBuilder, idx: int, ox, oy: float32, inheritedLayoutIndex: int32, clipStack: var seq[UiClipRect])
proc absoluteNodePos*(b: UiBuilder, idx: int): Vec2
proc contentSize*(b: var UiBuilder, n: ptr UiNode): Vec2 {.raises: [].}
proc applyDeferredAnimationTracks(b: var UiBuilder, nodeIdx: int, sizeOnly: bool = false)
proc deferredAnimationBuildProc(b: var UiBuilder, nodeIdx: int, userData: int) {.nimcall.}
proc deferredPostProcessBuildProc(b: var UiBuilder, nodeIdx: int, userData: int) {.nimcall.}
proc buildDragUi(b: var UiBuilder)
when defined(nuiDebug):
  proc buildDebugHoverTooltip(b: var UiBuilder)
proc beginAttach*(b: var UiBuilder, parentIdx: int): bool
proc endAttach*(b: var UiBuilder)
proc deferBuild*(b: var UiBuilder, buildProc: UiDeferredBuildProc, userData: int = 0): var UiBuilder {.discardable.}
proc deferPostProcess*(b: var UiBuilder): var UiBuilder {.discardable.}
proc keepAlive*(b: var UiBuilder, nodeId: UiNodeId)
  ## Prevent node storage from being garbage-collected this frame.

proc runsHash(runs: ArrayView[UiTextStyleRun]): int {.inline.} =
  # Unsigned arithmetic wraps; signed overflow raises when overflow checks are enabled.
  var h = 0'u64
  for run in runs:
    h = h * 1000003'u64 + cast[uint64](int(nui_text.hash(run)))
  cast[int](h)

proc runsEqual(a: seq[UiTextStyleRun], b: ArrayView[UiTextStyleRun]): bool {.inline.} =
  if a.len != b.len:
    return false
  for i in 0 ..< a.len:
    if not (a[i] == b.toOpenArray[i]):
      return false
  true

proc makeTextArrangementKey(text: UiString, fontSize: float32, fontId: UiFontId, maxWidth: float32 = -1, textFlags: UiTextFlags = {}, layout: UiTextLayoutOptions = UiTextLayoutOptions(), runs: ArrayView[UiTextStyleRun] = ArrayView[UiTextStyleRun]()): uint64 {.inline, raises: [].} =
  var a = !$(text.valueHash !& nui_hash.hash(fontSize) !& nui_hash.hash(maxWidth) !& nui_hash.hash(fontId) !& nui_hash.hash(textFlagBits(textFlags)) !& nui_hash.hash(layout.firstLineOffset) !& nui_hash.hash(layout.lineHeight) !& nui_hash.hash(layout.baseline))
  if runs.len > 0:
    a = !$(a !& nui_hash.Hash(runsHash(runs)))
  uint64(a)

proc evictOldestTextArrangement(b: var UiBuilder) {.raises: [].} =
  prof("evictOldestTextArrangement")
  if b.textArrangementEntries.len <= 0:
    return

  var oldestIdx = 0
  var oldestTick = b.textArrangementEntries[0].lastUsedTick
  for i in 1 ..< b.textArrangementEntries.len:
    let tick = b.textArrangementEntries[i].lastUsedTick
    if tick < oldestTick:
      oldestTick = tick
      oldestIdx = i

  let oldKey = b.textArrangementEntries[oldestIdx].key
  if onRaiseQuit(b.textArrangementLookup.hasKey(oldKey)):
    del(b.textArrangementLookup, oldKey)

  let lastIdx = b.textArrangementEntries.high
  if oldestIdx != lastIdx:
    let moved = b.textArrangementEntries[lastIdx]
    b.textArrangementEntries[oldestIdx] = moved
    b.textArrangementLookup[moved.key] = oldestIdx

  b.textArrangementEntries.setLen(lastIdx)

proc buildTextArrangement(b: UiBuilder, text: ptr UiNodeText, key: uint64, maxWidth: float32 = -1): UiTextArrangementCacheEntry =
  ## Arrange text without building atlas UVs or render vertices.
  prof("buildTextArrangement")
  result = UiTextArrangementCacheEntry()
  if b.measureStyledText != nil and text.runs.len > 0:
    result.arrangement = b.measureStyledText(text.text.toOpenArray, text.fontId, text.fontSize * b.fontScale, maxWidth, text.textFlags, text.layout, text.runs.toOpenArray, b.fontScale)
  elif b.measureTextLayout != nil and not text.layout.isDefault:
    result.arrangement = b.measureTextLayout(text.text.toOpenArray, text.fontId, text.fontSize * b.fontScale, maxWidth, text.textFlags, text.layout)
  elif b.measureText != nil:
    result.arrangement = b.measureText(text.text.toOpenArray, text.fontId, text.fontSize * b.fontScale, maxWidth, text.textFlags)
  result.arrangement.fontSize = text.fontSize * b.fontScale
  result.arrangement.textFlags = text.textFlags
  result.key = key
  # Cache entries outlive the frame, so borrowed views must be copied into
  # the owned string here (the only allocation on this path).
  result.text = text.text.toOwned
  result.fontSize = text.fontSize
  result.fontId = text.fontId
  result.textFlags = text.textFlags
  result.maxWidth = maxWidth
  result.layout = text.layout
  result.runs.setLen(text.runs.len)
  for i in 0 ..< text.runs.len:
    result.runs[i] = text.runs.toOpenArray[i]

proc getTextArrangement*(b: var UiBuilder, text: ptr UiNodeText, maxWidth: float32 = -1): ptr UiTextArrangement {.raises: [].} =
  prof("getTextArrangement")
  let key = makeTextArrangementKey(text.text, text.fontSize * b.fontScale, text.fontId, maxWidth, text.textFlags, text.layout, text.runs)
  inc b.textArrangementTick

  let idx = onRaiseQuit(b.textArrangementLookup.getOrDefault(key, -1))
  if idx >= 0 and idx < b.textArrangementEntries.len:
    let entry = b.textArrangementEntries[idx].addr
    if entry.key == key and entry.text == text.text and entry.fontSize == text.fontSize and entry.fontId == text.fontId and entry.textFlags == text.textFlags and entry.maxWidth == maxWidth and entry.layout == text.layout and runsEqual(entry.runs, text.runs):
      entry.lastUsedTick = b.textArrangementTick
      return entry.arrangement.addr

    entry[] = b.buildTextArrangement(text, key, maxWidth)
    entry.lastUsedTick = b.textArrangementTick
    return entry.arrangement.addr
  elif idx >= b.textArrangementEntries.len:
    if onRaiseQuit(b.textArrangementLookup.hasKey(key)):
      del(b.textArrangementLookup, key)

  if b.textArrangementEntries.len >= b.textArrangementCacheCapacity:
    b.evictOldestTextArrangement()

  let newIdx = b.textArrangementEntries.len
  b.textArrangementEntries.add(b.buildTextArrangement(text, key, maxWidth))
  b.textArrangementEntries[newIdx].lastUsedTick = b.textArrangementTick
  b.textArrangementLookup[key] = newIdx
  b.textArrangementEntries[newIdx].arrangement.addr

proc getTextArrangement*(b: var UiBuilder, text: openArray[char], fontId: UiFontId,
    fontSize: float32, maxWidth: float32 = -1, textFlags: UiTextFlags = {},
    layout: UiTextLayoutOptions = UiTextLayoutOptions()): ptr UiTextArrangement {.raises: [].} =
  ## Borrowed-view arrangement lookup without allocating. The caller must keep
  ## `text` alive until the call returns; cache inserts copy into an owned string.
  prof("getTextArrangementView")
  let borrowed = uiString(text)
  let key = makeTextArrangementKey(borrowed, fontSize * b.fontScale, fontId, maxWidth, textFlags, layout)
  inc b.textArrangementTick

  let idx = onRaiseQuit(b.textArrangementLookup.getOrDefault(key, -1))
  if idx >= 0 and idx < b.textArrangementEntries.len:
    let entry = b.textArrangementEntries[idx].addr
    if entry.key == key and entry.text == borrowed and entry.fontSize == fontSize and
        entry.fontId == fontId and entry.textFlags == textFlags and entry.maxWidth == maxWidth and
        entry.layout == layout:
      entry.lastUsedTick = b.textArrangementTick
      return entry.arrangement.addr
    var tmp = UiNodeText(text: borrowed, fontSize: fontSize, fontId: fontId, textFlags: textFlags,
      layout: layout)
    entry[] = b.buildTextArrangement(tmp.addr, key, maxWidth)
    entry.lastUsedTick = b.textArrangementTick
    return entry.arrangement.addr
  elif idx >= b.textArrangementEntries.len:
    if onRaiseQuit(b.textArrangementLookup.hasKey(key)):
      del(b.textArrangementLookup, key)

  if b.textArrangementEntries.len >= b.textArrangementCacheCapacity:
    b.evictOldestTextArrangement()

  var tmp = UiNodeText(text: borrowed, fontSize: fontSize, fontId: fontId, textFlags: textFlags,
    layout: layout)
  let newIdx = b.textArrangementEntries.len
  b.textArrangementEntries.add(b.buildTextArrangement(tmp.addr, key, maxWidth))
  b.textArrangementEntries[newIdx].lastUsedTick = b.textArrangementTick
  b.textArrangementLookup[key] = newIdx
  b.textArrangementEntries[newIdx].arrangement.addr


func noneNodeId*(): UiNodeId {.inline.} =
  ## Returns the sentinel "no node" ID (value 0).
  UiNodeId(0'u64)

func externalDragNodeId*(): UiNodeId {.inline.} =
  ## Sentinel `DragData.nodeId` used while a drag from outside the application is active.
  UiNodeId(high(uint64))

func `==`*(a, b: UiNodeId): bool {.borrow.}

template nodes*(b: var UiBuilder): var seq[UiNode] = b.frame.nodes
  ## Access the node array of the current frame.

proc currentNode*(b: var UiBuilder): ptr UiNode =
  ## Pointer to the node currently being built (innermost begin/endNode).
  b.currentNode

proc lastNode*(b: var UiBuilder): ptr UiNode =
  ## Pointer to the node which was finished most recently (most recent endNode call)
  b.lastNode

proc lastNodeIndex*(b: var UiBuilder): int =
  ## Index of the node which was finished most recently (most recent endNode call)
  b.lastNodeIndex

proc currentParent*(b: var UiBuilder): ptr UiNode =
  ## Pointer to the parent of the current node, or nil if at root.
  b.currentParent

proc nodeStorageParent*(b: var UiBuilder) {.inline.} =
  ## Mark the current node as a storage parent; its ID is recorded for child storage lookup.
  b.frame.nodeIdToIndex[b.currentNode.id.uint64] = b.stack[^1]
  b.storageParentStack.add(b.currentNode.id)
  b.currentNode.flags.incl NodeStorageParent

proc focusScope*(b: var UiBuilder): var UiBuilder {.discardable.} =
  ## Make the current node a logical focus scope with storage-lifetime memory.
  let nodeId = b.currentNode.id
  let parentScopeId =
    if b.focusScopeStack.len > 0: b.focusScopeStack[^1]
    else: noneNodeId()
  b.frame.focusScopes.add UiFocusScope(
    nodeId: nodeId,
    parentScopeId: parentScopeId,
  )

  var storageParents = b.storageParentStack
  if storageParents.len > 0 and storageParents[^1] == nodeId:
    storageParents.setLen(storageParents.len - 1)
  let storage = b.nodeStorage.mgetOrPut(nodeId.uint64, UiNodeStorage()).addr
  storage.parents = storageParents
  storage.lastAccess = b.frameCtx.input.frameIndex

  b.focusScopeStack.add nodeId
  b.currentNode.flags.incl NodeFocusScope
  if NodeStorageParent notin b.currentNode.flags:
    b.nodeStorageParent()
  b

proc registerFocusScope*(b: var UiBuilder, nodeId: UiNodeId,
    parentScopeId: UiNodeId = noneNodeId()) =
  ## Register a logical focus scope that does not require a rendered node.
  for scope in b.frame.focusScopes:
    if scope.nodeId == nodeId:
      return
  b.frame.focusScopes.add UiFocusScope(
    nodeId: nodeId,
    parentScopeId: parentScopeId,
  )
  let storage = b.nodeStorage.mgetOrPut(nodeId.uint64, UiNodeStorage()).addr
  storage.parents = b.storageParentStack
  storage.lastAccess = b.frameCtx.input.frameIndex

proc pushFocusScope*(b: var UiBuilder, nodeId: UiNodeId) =
  ## Enter a balanced logical focus scope without requiring a rendered node.
  let parentScopeId =
    if b.focusScopeStack.len > 0: b.focusScopeStack[^1]
    else: noneNodeId()
  b.registerFocusScope(nodeId, parentScopeId)
  b.focusScopeStack.add nodeId

proc popFocusScope*(b: var UiBuilder) =
  ## Leave the logical focus scope entered by `pushFocusScope`.
  assert b.focusScopeStack.len > 0
  discard b.focusScopeStack.pop()

proc nodeStorage*(b: var UiBuilder, node: ptr UiNode, data: UiNodeStorageData) {.inline.} =
  ## Store node storage for given node.
  let nodeId = node.id.uint64
  b.nodeStorage[nodeId] = UiNodeStorage(data: data, parents: b.storageParentStack, lastAccess: b.frameCtx.input.frameIndex)

proc nodeStorageClearOldChildren*(b: var UiBuilder, node: ptr UiNode) {.inline.} =
  ## Don't keep node storage of non-rendered children alive.
  let nodeId = node.id.uint64
  b.nodeStorage.mgetOrPut(nodeId, UiNodeStorage()).clearOldChildren = true
  b.nodeStorage.getOrQuit(nodeId).lastAccess = b.frameCtx.input.frameIndex

proc nodeStorageGet*(b: var UiBuilder, node: ptr UiNode): UiNodeStorageData {.inline.} =
  ## Get node storage for given node, or nil if not found.
  let nodeId = node.id.uint64
  if b.nodeStorage.hasKey(nodeId):
    var found = b.nodeStorage.getOrQuit(nodeId).addr
    found.lastAccess = b.frameCtx.input.frameIndex
    return found.data
  return nil

iterator nodeStorageParents*(b: var UiBuilder): UiNodeStorageData =
  ## Iterate active storage-parent data from innermost to outermost.
  for index in countdown(b.storageParentStack.high, 0):
    let nodeId = b.storageParentStack[index].uint64
    if b.nodeStorage.hasKey(nodeId):
      b.nodeStorage.getOrQuit(nodeId).lastAccess = b.frameCtx.input.frameIndex
      let data = b.nodeStorage.getOrQuit(nodeId).data
      if data != nil:
        yield data

proc ensureNodeText*(b: var UiBuilder, node: ptr UiNode): var UiNodeText {.inline.} =
  ## Lazily initialize and return a mutable reference to the node's text data.
  let slot = int(b.currentNode.textIndex)
  if slot > 0 and slot <= b.themeTextStyles.len:
    let currentStyle = b.frame.texts[slot - 1]
    b.frame.texts.add(currentStyle)
    node.textIndex = b.frame.texts.len.uint16
    return b.frame.texts[^1]
  if node.textIndex == 0:
    node.textIndex = (b.frame.texts.len + 1).uint16
    b.frame.texts.add(UiNodeText(measuredTextDirty: true, fontSize: b.defaultText.fontSize, fontId: b.defaultText.fontId, textColor: b.defaultText.textColor, underlineColor: b.defaultText.underlineColor, underlineThickness: b.defaultText.underlineThickness, textFlags: b.defaultText.textFlags))
    return b.frame.texts[^1]
  b.frame.texts[node.textIndex - 1]

proc ensureNodeStyle*(b: var UiBuilder, node: ptr UiNode): var UiStyle {.inline.} =
  ## Lazily initialize and return a mutable reference to the node's style data.
  let slot = int(b.currentNode.styleIndex)
  if slot > 0 and slot <= b.themeStyles.len:
    let currentStyle = b.frame.styles[slot - 1]
    b.frame.styles.add(currentStyle)
    node.styleIndex = b.frame.styles.len.uint16
    return b.frame.styles[^1]
  if node.styleIndex == 0:
    node.styleIndex = (b.frame.styles.len + 1).uint16
    b.frame.styles.add(b.defaultStyle)
    return b.frame.styles[^1]
  b.frame.styles[node.styleIndex - 1]

proc ensureNodeGap*(b: var UiBuilder, node: ptr UiNode): var float32 {.inline.} =
  ## Lazily initialize and return a mutable reference to the node's gap value.
  if node.gapIndex == 0:
    node.gapIndex = (b.frame.gaps.len + 1).uint16
    b.frame.gaps.add(0.0'f32)
    return b.frame.gaps[^1]
  b.frame.gaps[node.gapIndex - 1]

proc ensureNodeSemantics*(b: var UiBuilder, node: ptr UiNode): var UiSemantics {.inline.} =
  ## Lazily initialize and return a mutable reference to the node's semantic
  ## accessibility metadata (see docs/accessibility.md).
  if node.semanticsIndex == 0:
    node.semanticsIndex = (b.frame.semantics.len + 1).uint16
    b.frame.semantics.add(UiSemantics())
    return b.frame.semantics[^1]
  b.frame.semantics[node.semanticsIndex - 1]

proc nodeSemantics*(b: UiBuilder, idx: int): ptr UiSemantics {.inline.} =
  ## Semantic metadata of the node at `idx` in the current frame, or nil if
  ## the node has none.
  if idx < 0 or idx >= b.frame.nodes.len:
    return nil
  let slot = int(b.frame.nodes[idx].semanticsIndex)
  if slot > 0 and slot <= b.frame.semantics.len:
    addr(b.frame.semantics[slot - 1])
  else:
    nil

proc ensureNodeAnchor*(b: var UiBuilder, node: ptr UiNode): var UiNodeAnchor {.inline.} =
  ## Lazily initialize and return a mutable reference to the node's anchor data.
  if node.anchorIndex == 0:
    node.anchorIndex = (b.frame.anchors.len + 1).uint16
    b.frame.anchors.add(UiNodeAnchor())
    return b.frame.anchors[^1]
  b.frame.anchors[node.anchorIndex - 1]

proc ensureNodeTransform*(b: var UiBuilder, node: ptr UiNode): var UiNodeTransform {.inline.} =
  ## Lazily initialize and return a mutable reference to the node's transform data.
  if node.transformIndex == 0:
    node.transformIndex = (b.frame.transforms.len + 1).uint16
    b.frame.transforms.add(UiNodeTransform(scale: vec2(1.0'f32, 1.0'f32), pivot: vec2(0.5'f32, 0.5'f32)))
    return b.frame.transforms[^1]
  b.frame.transforms[node.transformIndex - 1]

proc ensureNodeCustomCommands*(b: var UiBuilder, node: ptr UiNode): var ArrayView[UiRenderCommand] {.inline.} =
  ## Lazily initialize and return a mutable reference to the node's custom render commands.
  if node.commandsIndex == 0:
    node.commandsIndex = (b.frame.customCommands.len + 1).uint16
    b.frame.customCommands.add(default(ArrayView[UiRenderCommand]))
    return b.frame.customCommands[^1]
  b.frame.customCommands[node.commandsIndex - 1]

proc ensureNodeCustomLayout*(b: var UiBuilder, node: ptr UiNode): var UiNodeCustomLayout {.inline.} =
  ## Lazily initialize and return a mutable reference to the node's custom layout proc.
  if node.customLayoutIndex == 0:
    node.customLayoutIndex = (b.frame.customLayouts.len + 1).uint16
    b.frame.customLayouts.add(default(UiNodeCustomLayout))
    return b.frame.customLayouts[^1]
  b.frame.customLayouts[node.customLayoutIndex - 1]

proc ensureNodeCustomChildLayout*(b: var UiBuilder, node: ptr UiNode): var UiNodeCustomLayout {.inline.} =
  ## Lazily initialize and return a mutable reference to the node's custom child layout proc.
  if node.customChildLayoutIndex == 0:
    node.customChildLayoutIndex = (b.frame.customLayouts.len + 1).uint16
    b.frame.customLayouts.add(default(UiNodeCustomLayout))
    return b.frame.customLayouts[^1]
  b.frame.customLayouts[node.customChildLayoutIndex - 1]

proc nodeText*(b: UiBuilder, idx: int): ptr UiNodeText {.inline.} =
  ## Get the text data for node at idx, or a pointer to the default text if unset.
  let n = b.frame.nodes[idx]
  let textSlot = int(n.textIndex)
  if textSlot > 0 and textSlot <= b.frame.texts.len: addr(b.frame.texts[textSlot - 1]) else: addr(b.defaultText)

proc nodeStyle*(b: UiBuilder, idx: int): ptr UiStyle {.inline.} =
  ## Get the style for node at idx, or a pointer to the default style if unset.
  let n = b.frame.nodes[idx]
  let styleSlot = int(n.styleIndex)
  if styleSlot > 0 and styleSlot <= b.frame.styles.len: addr(b.frame.styles[styleSlot - 1]) else: addr(b.defaultStyle)

proc nodeGap*(b: UiBuilder, idx: int): float32 {.inline.} =
  ## Get the gap value for node at idx, or 0.0 if unset.
  let n = b.frame.nodes[idx]
  let gapSlot = int(n.gapIndex)
  if gapSlot > 0 and gapSlot <= b.frame.gaps.len: b.frame.gaps[gapSlot - 1] else: 0.0'f32

proc nodeAnchor*(b: UiBuilder, idx: int): ptr UiNodeAnchor {.inline.} =
  ## Get the anchor data for node at idx, or a pointer to the default anchor if unset.
  let n = b.frame.nodes[idx]
  let anchorSlot = int(n.anchorIndex)
  if anchorSlot > 0 and anchorSlot <= b.frame.anchors.len: addr(b.frame.anchors[anchorSlot - 1]) else: addr(b.defaultAnchor)

proc nodeTransform*(b: UiBuilder, idx: int): ptr UiNodeTransform {.inline.} =
  ## Get the transform for node at idx, or a pointer to the default transform if unset.
  let n = b.frame.nodes[idx]
  let transformSlot = int(n.transformIndex)
  if transformSlot > 0 and transformSlot <= b.frame.transforms.len: addr(b.frame.transforms[transformSlot - 1]) else: addr(b.defaultTransform)

proc nodeCustomCommands*(b: UiBuilder, idx: int): ptr ArrayView[UiRenderCommand] {.inline.} =
  ## Get the custom render commands for node at idx, or a pointer to the default empty view if unset.
  let n = b.frame.nodes[idx]
  let commandsSlot = int(n.commandsIndex)
  if commandsSlot > 0 and commandsSlot <= b.frame.customCommands.len: addr(b.frame.customCommands[commandsSlot - 1]) else: addr(b.defaultCustomCommands)

proc nodeCustomLayout*(b: UiBuilder, idx: int): ptr UiNodeCustomLayout {.inline.} =
  ## Get the custom layout for node at idx, or a pointer to the default (no-op) layout if unset.
  let n = b.frame.nodes[idx]
  let customLayoutSlot = int(n.customLayoutIndex)
  if customLayoutSlot > 0 and customLayoutSlot <= b.frame.customLayouts.len: addr(b.frame.customLayouts[customLayoutSlot - 1]) else: addr(b.defaultCustomLayout)

proc nodeCustomChildLayout*(b: UiBuilder, idx: int): ptr UiNodeCustomLayout {.inline.} =
  ## Get the custom child layout for node at idx, or a pointer to the default (no-op) layout if unset.
  let n = b.frame.nodes[idx]
  let customLayoutSlot = int(n.customChildLayoutIndex)
  if customLayoutSlot > 0 and customLayoutSlot <= b.frame.customLayouts.len: addr(b.frame.customLayouts[customLayoutSlot - 1]) else: addr(b.defaultCustomLayout)

proc nodeText*(b: UiBuilder, node: ptr UiNode): ptr UiNodeText {.inline.} =
  ## Get the text data for the given node, or a pointer to the default text if unset.
  let textSlot = int(node.textIndex)
  if textSlot > 0 and textSlot <= b.frame.texts.len: addr(b.frame.texts[textSlot - 1]) else: addr(b.defaultText)

proc nodeStyle*(b: UiBuilder, node: ptr UiNode): ptr UiStyle {.inline.} =
  ## Get the style for the given node, or a pointer to the default style if unset.
  let styleSlot = int(node.styleIndex)
  if styleSlot > 0 and styleSlot <= b.frame.styles.len: addr(b.frame.styles[styleSlot - 1]) else: addr(b.defaultStyle)

proc nodeGap*(b: UiBuilder, node: ptr UiNode): float32 {.inline.} =
  ## Get the gap value for the given node, or 0.0 if unset.
  let gapSlot = int(node.gapIndex)
  if gapSlot > 0 and gapSlot <= b.frame.gaps.len: b.frame.gaps[gapSlot - 1] else: 0.0'f32

proc nodeAnchor*(b: UiBuilder, node: ptr UiNode): ptr UiNodeAnchor {.inline.} =
  ## Get the anchor data for the given node, or a pointer to the default anchor if unset.
  let anchorSlot = int(node.anchorIndex)
  if anchorSlot > 0 and anchorSlot <= b.frame.anchors.len: addr(b.frame.anchors[anchorSlot - 1]) else: addr(b.defaultAnchor)

proc nodeTransform*(b: UiBuilder, node: ptr UiNode): ptr UiNodeTransform {.inline.} =
  ## Get the transform for the given node, or a pointer to the default transform if unset.
  let transformSlot = int(node.transformIndex)
  if transformSlot > 0 and transformSlot <= b.frame.transforms.len: addr(b.frame.transforms[transformSlot - 1]) else: addr(b.defaultTransform)

proc nodeCustomCommands*(b: UiBuilder, node: ptr UiNode): ptr ArrayView[UiRenderCommand] {.inline.} =
  ## Get the custom render commands for the given node, or a pointer to the default empty view if unset.
  let commandsSlot = int(node.commandsIndex)
  if commandsSlot > 0 and commandsSlot <= b.frame.customCommands.len: addr(b.frame.customCommands[commandsSlot - 1]) else: addr(b.defaultCustomCommands)

proc nodeCustomLayout*(b: UiBuilder, node: ptr UiNode): ptr UiNodeCustomLayout {.inline.} =
  ## Get the custom layout for the given node, or a pointer to the default (no-op) layout if unset.
  let customLayoutSlot = int(node.customLayoutIndex)
  if customLayoutSlot > 0 and customLayoutSlot <= b.frame.customLayouts.len: addr(b.frame.customLayouts[customLayoutSlot - 1]) else: addr(b.defaultCustomLayout)

proc nodeCustomChildLayout*(b: UiBuilder, node: ptr UiNode): ptr UiNodeCustomLayout {.inline.} =
  ## Get the custom child layout for the given node, or a pointer to the default (no-op) layout if unset.
  let customLayoutSlot = int(node.customChildLayoutIndex)
  if customLayoutSlot > 0 and customLayoutSlot <= b.frame.customLayouts.len: addr(b.frame.customLayouts[customLayoutSlot - 1]) else: addr(b.defaultCustomLayout)

proc setNodeText*(b: var UiBuilder, idx: int, value: UiNodeText) {.inline.} =
  ## Set the text data for the node at idx.
  b.ensureNodeText(b.frame.nodes[idx].addr) = value

proc setNodeStyle*(b: var UiBuilder, idx: int, value: UiStyle) {.inline.} =
  ## Set the style for the node at idx.
  b.ensureNodeStyle(b.frame.nodes[idx].addr) = value

proc setNodeStyleIndex*(b: var UiBuilder, idx: int, value: uint16) {.inline.} =
  ## Set the style index for the node at idx, referencing a theme style slot directly.
  b.frame.nodes[idx].styleIndex = value

proc setNodeStyleIndex*(b: var UiBuilder, idx: int, value: int) {.inline.} =
  ## Set the style index for the node at idx. Negative values are clamped to 0.
  b.setNodeStyleIndex(idx, max(0, value).uint16)

proc copyNodeStyleAtIndex*(b: var UiBuilder, idx: int, styleIndex: uint16) {.inline.} =
  ## Copy a theme style into the node's own style slot by theme index.
  let slot = int(styleIndex)
  if slot <= 0 or slot > b.frame.styles.len:
    return
  b.ensureNodeStyle(b.frame.nodes[idx].addr) = b.frame.styles[slot - 1]

proc copyNodeStyleAtIndex*(b: var UiBuilder, idx: int, styleIndex: int) {.inline.} =
  ## Copy a theme style into the node's own style slot by theme index (int overload).
  b.copyNodeStyleAtIndex(idx, max(0, styleIndex).uint16)

proc setNodeGap*(b: var UiBuilder, idx: int, value: float32) {.inline.} =
  ## Set the gap value for the node at idx.
  b.ensureNodeGap(b.frame.nodes[idx].addr) = value

proc setNodeAnchor*(b: var UiBuilder, idx: int, value: UiNodeAnchor) {.inline.} =
  ## Set the anchor data for the node at idx.
  b.ensureNodeAnchor(b.frame.nodes[idx].addr) = value

proc setNodeTransform*(b: var UiBuilder, idx: int, value: UiNodeTransform) {.inline.} =
  ## Set the transform for the node at idx.
  b.ensureNodeTransform(b.frame.nodes[idx].addr) = value

proc setNodeCustomCommands*(b: var UiBuilder, idx: int, value: ArrayView[UiRenderCommand]) {.inline.} =
  ## Set the custom render commands for the node at idx.
  b.ensureNodeCustomCommands(b.frame.nodes[idx].addr) = value

proc setNodeCustomChildLayout*(b: var UiBuilder, idx: int, value: UiNodeCustomLayout) {.inline.} =
  ## Set the custom child layout for the node at idx.
  b.ensureNodeCustomChildLayout(b.frame.nodes[idx].addr) = value

proc currentNodeText*(b: UiBuilder): ptr UiNodeText {.inline.} =
  ## Get the text data for the current node.
  b.nodeText(b.currentNode)

proc currentNodeStyle*(b: UiBuilder): ptr UiStyle {.inline.} =
  ## Get the style for the current node.
  b.nodeStyle(b.currentNode)

proc currentNodeGap*(b: UiBuilder): float32 {.inline.} =
  ## Get the gap value for the current node.
  b.nodeGap(b.currentNode)

proc currentNodeAnchor*(b: UiBuilder): ptr UiNodeAnchor {.inline.} =
  ## Get the anchor data for the current node.
  b.nodeAnchor(b.currentNode)

proc currentNodeTransform*(b: UiBuilder): ptr UiNodeTransform {.inline.} =
  ## Get the transform for the current node.
  b.nodeTransform(b.currentNode)

proc currentNodeCustomCommands*(b: UiBuilder): ptr ArrayView[UiRenderCommand] {.inline.} =
  ## Get the custom render commands for the current node.
  b.nodeCustomCommands(b.currentNode)

proc currentNodeCustomChildLayout*(b: UiBuilder): ptr UiNodeCustomLayout {.inline.} =
  ## Get the custom child layout for the current node.
  b.nodeCustomChildLayout(b.currentNode)

proc traceEvent*(b: var UiBuilder, nodeId: UiNodeId, event: string) {.inline, raises: [].} =
  ## Record an event string for the node with the given id. Events are cleared
  ## at the beginning of each frame (see `beginUiFrame`). Recording is gated by
  ## `traceMode`: nothing is recorded in `TraceNone`, only `traceNodeId` in
  ## `TraceNodeId`, and all nodes in `TraceAll`.
  case b.traceMode
  of TraceNone:
    return
  of TraceNodeId:
    if nodeId != b.traceNodeId:
      return
  of TraceAll:
    discard
  let key = uint64(nodeId)
  b.eventTraces.mgetOrPut(key, @[]).add(event)

proc traceEvent*(b: var UiBuilder, event: string): var UiBuilder {.discardable, inline, raises: [].} =
  ## Record an event string for the current node. Returns the builder for chaining
  ## (see `traceEvent`).
  b.traceEvent(b.currentNode.id, event)
  b

proc eventTracesFor*(b: UiBuilder, nodeId: UiNodeId): seq[string] {.inline, raises: [].} =
  ## Return the recorded event sequence for the node with the given id, or an empty seq.
  let key = uint64(nodeId)
  return b.eventTraces.getOrDefault(key, @[])

proc currentNodeEventTraces*(b: UiBuilder): seq[string] {.inline, raises: [].} =
  ## Return the recorded event sequence for the current node.
  b.eventTracesFor(b.currentNode.id)

proc setTraceMode*(b: var UiBuilder, mode: UiTraceMode): var UiBuilder {.discardable, inline, raises: [].} =
  ## Set the trace mode. For `TraceNodeId`, also set `traceNodeId` via the
  ## `nodeId` argument (defaults to none).
  b.traceMode = mode
  b

proc setTraceMode*(b: var UiBuilder, mode: UiTraceMode, nodeId: UiNodeId): var UiBuilder {.discardable, inline, raises: [].} =
  ## Set the trace mode and, for `TraceNodeId`, the specific node to trace.
  b.traceMode = mode
  b.traceNodeId = nodeId
  b

proc themeStyleIndex*(b: UiBuilder, name: string): uint16 =
  if not b.themeStyleIndices.hasKey(name):
    quit "Unknown theme style: " & name
  result = b.themeStyleIndices.getOrQuit(name)
  if result == 0 or result.int > b.themeStyles.len:
    quit "Invalid theme style index for: " & name

proc themeTextStyleIndex*(b: UiBuilder, name: string): uint16 =
  if not b.themeTextStyleIndices.hasKey(name):
    quit "Unknown theme text style: " & name
  result = b.themeTextStyleIndices.getOrQuit(name)
  if result == 0 or result.int > b.themeTextStyles.len:
    quit "Invalid theme text style index for: " & name

proc setThemeStyleIndex*(b: var UiBuilder, name: string, index: uint16): var UiBuilder {.discardable.} =
  ## Register or rebind a name to an existing nonzero theme slot.
  if name.len == 0 or index == 0 or index.int > b.themeStyles.len:
    quit "Invalid theme style registration: " & name
  b.themeStyleIndices[name] = index
  b

proc setThemeStyleIndex*(b: var UiBuilder, name: string, index: UiStyleIndex): var UiBuilder {.discardable.} =
  b.setThemeStyleIndex(name, index.uint16)

proc setThemeTextStyleIndex*(b: var UiBuilder, name: string, index: uint16): var UiBuilder {.discardable.} =
  ## Register or rebind a name to an existing nonzero text theme slot.
  if name.len == 0 or index == 0 or index.int > b.themeTextStyles.len:
    quit "Invalid theme text style registration: " & name
  b.themeTextStyleIndices[name] = index
  b

proc setThemeTextStyleIndex*(b: var UiBuilder, name: string, index: UiTextStyleIndex): var UiBuilder {.discardable.} =
  b.setThemeTextStyleIndex(name, index.uint16)

proc setCurrentNodeText*(b: var UiBuilder, value: UiNodeText) {.inline.} =
  ## Set the text data for the current node.
  b.ensureNodeText(b.currentNode) = value

proc setCurrentNodeTextIndex*(b: var UiBuilder, value: uint16) {.inline.} =
  ## Set the text index for the current node, referencing a theme text slot directly.
  b.currentNode.textIndex = value

proc setCurrentNodeTextIndex*(b: var UiBuilder, value: int) {.inline.} =
  ## Set the text index for the current node. Negative values are clamped to 0.
  b.currentNode.textIndex = max(0, value).uint16

proc setCurrentNodeTextIndex*(b: var UiBuilder, name: string) {.inline.} =
  b.setCurrentNodeTextIndex(b.themeTextStyleIndex(name))

proc copyCurrentNodeTextAtIndex*(b: var UiBuilder, textIndex: uint16) {.inline.} =
  ## Copy a theme style into the current node's own style slot by theme index.
  let slot = int(textIndex)
  if slot <= 0 or slot > b.frame.texts.len:
    return
  if b.currentNode.textIndex.int < b.themeTextStyles.len:
    b.currentNode.textIndex = 0
  let dst = b.ensureNodeText(b.currentNode).addr
  let source = b.frame.texts[slot - 1].addr
  dst.fontSize = source.fontSize
  dst.fontId = source.fontId
  dst.textColor = source.textColor
  dst.text = "".uiString
  dst.measuredTextSizeCache = vec2(0)
  dst.measuredTextDirty = false

proc copyCurrentNodeTextAtIndex*(b: var UiBuilder, textIndex: int) {.inline.} =
  ## Copy a theme style into the current node's own style slot by theme index (int overload).
  b.copyCurrentNodeTextAtIndex(max(0, textIndex).uint16)

proc copyCurrentNodeTextAtIndex*(b: var UiBuilder, name: string) {.inline.} =
  b.copyCurrentNodeTextAtIndex(b.themeTextStyleIndex(name))

proc ensureThemeTextStyleSlot(b: var UiBuilder, styleIndex: uint16): var UiNodeText =
  let slot = int(styleIndex)
  if slot <= 0:
    return b.defaultText
  if b.themeTextStyles.len < slot:
    let oldLen = b.themeTextStyles.len
    b.themeTextStyles.setLen(slot)
    for i in oldLen ..< b.themeTextStyles.len:
      b.themeTextStyles[i] = b.defaultText
  b.themeTextStyles[slot - 1]

proc addThemeTextStyle*(b: var UiBuilder, text: UiNodeText): uint16 =
  result = b.themeTextStyles.len.uint16 + 1
  b.ensureThemeTextStyleSlot(result) = text

proc themeTextStyle*(b: UiBuilder, textStyleIndex: uint16): ptr UiNodeText {.inline.} =
  ## Get a pointer to a theme text style slot by index.
  let slot = int(textStyleIndex)
  if slot > 0 and slot <= b.themeTextStyles.len: addr(b.themeTextStyles[slot - 1]) else: addr(b.defaultText)

proc themeTextStyle*(b: UiBuilder, textStyleIndex: int): ptr UiNodeText {.inline.} =
  ## Get a pointer to a theme text style slot by index (int overload).
  b.themeTextStyle(max(0, textStyleIndex).uint16)

proc themeTextStyle*(b: UiBuilder, textStyleIndex: UiTextStyleIndex): ptr UiNodeText {.inline.} =
  ## Get a pointer to a theme text style slot by index (int overload).
  b.themeTextStyle(textStyleIndex.uint16)

proc setThemeTextStyle*(b: var UiBuilder, textStyleIndex: uint16, value: UiNodeText): var UiBuilder {.discardable.} =
  ## Set a theme text style slot by index. Also updates defaultText if setting the default slot.
  b.ensureThemeTextStyleSlot(textStyleIndex) = value
  if textStyleIndex == UiStyleIndexDefault.uint16:
    b.defaultText = value
  b

proc setThemeTextStyle*(b: var UiBuilder, styleIndex: int, value: UiNodeText): var UiBuilder {.discardable.} =
  ## Set a theme style slot by index (int overload).
  b.setThemeTextStyle(max(0, styleIndex).uint16, value)

proc themeTextStyle*(b: UiBuilder, name: string): ptr UiNodeText {.inline.} =
  b.themeTextStyle(b.themeTextStyleIndex(name))

proc setThemeTextStyle*(b: var UiBuilder, name: string, value: UiNodeText): var UiBuilder {.discardable.} =
  ## Update a named slot, or append and register a new one.
  if name.len == 0:
    quit "Theme text style name must not be empty"
  if b.themeTextStyleIndices.hasKey(name):
    return b.setThemeTextStyle(b.themeTextStyleIndex(name), value)
  if b.themeTextStyles.len >= high(uint16).int:
    quit "Theme text style slots exhausted"
  let index = b.addThemeTextStyle(value)
  b.setThemeTextStyleIndex(name, index)

proc setCurrentNodeStyle*(b: var UiBuilder, value: UiStyle) {.inline.} =
  ## Set the style for the current node.
  b.ensureNodeStyle(b.currentNode) = value

proc setCurrentNodeStyleIndex*(b: var UiBuilder, value: uint16) {.inline.} =
  ## Set the style index for the current node, referencing a theme style slot directly.
  b.currentNode.styleIndex = value

proc setCurrentNodeStyleIndex*(b: var UiBuilder, value: int) {.inline.} =
  ## Set the style index for the current node. Negative values are clamped to 0.
  b.currentNode.styleIndex = max(0, value).uint16

proc setCurrentNodeStyleIndex*(b: var UiBuilder, name: string) {.inline.} =
  b.setCurrentNodeStyleIndex(b.themeStyleIndex(name))

proc copyCurrentNodeStyleAtIndex*(b: var UiBuilder, styleIndex: uint16) {.inline.} =
  ## Copy a theme style into the current node's own style slot by theme index.
  let slot = int(styleIndex)
  if slot <= 0 or slot > b.frame.styles.len:
    return
  b.ensureNodeStyle(b.currentNode) = b.frame.styles[slot - 1]

proc copyCurrentNodeStyleAtIndex*(b: var UiBuilder, styleIndex: int) {.inline.} =
  ## Copy a theme style into the current node's own style slot by theme index (int overload).
  b.copyCurrentNodeStyleAtIndex(max(0, styleIndex).uint16)

proc copyCurrentNodeStyleAtIndex*(b: var UiBuilder, name: string) {.inline.} =
  b.copyCurrentNodeStyleAtIndex(b.themeStyleIndex(name))

proc ensureThemeStyleSlot(b: var UiBuilder, styleIndex: uint16): var UiStyle =
  let slot = int(styleIndex)
  if slot <= 0:
    return b.defaultStyle
  if b.themeStyles.len < slot:
    let oldLen = b.themeStyles.len
    b.themeStyles.setLen(slot)
    for i in oldLen ..< b.themeStyles.len:
      b.themeStyles[i] = b.defaultStyle
  b.themeStyles[slot - 1]

proc themeStyle*(b: UiBuilder, styleIndex: uint16): ptr UiStyle {.inline.} =
  ## Get a pointer to a theme style slot by index.
  let slot = int(styleIndex)
  if slot > 0 and slot <= b.themeStyles.len: addr(b.themeStyles[slot - 1]) else: addr(b.defaultStyle)

proc themeStyle*(b: UiBuilder, styleIndex: int): ptr UiStyle {.inline.} =
  ## Get a pointer to a theme style slot by index (int overload).
  b.themeStyle(max(0, styleIndex).uint16)

proc themeStyle*(b: UiBuilder, styleIndex: UiStyleIndex): ptr UiStyle {.inline.} =
  ## Get a pointer to a theme style slot by index (int overload).
  b.themeStyle(styleIndex.uint16)

proc setThemeStyle*(b: var UiBuilder, styleIndex: uint16, value: UiStyle): var UiBuilder {.discardable.} =
  ## Set a theme style slot by index. Also updates defaultStyle if setting the default slot.
  b.ensureThemeStyleSlot(styleIndex) = value
  if styleIndex == UiStyleIndexDefault.uint16:
    b.defaultStyle = value
  b

proc setThemeStyle*(b: var UiBuilder, styleIndex: int, value: UiStyle): var UiBuilder {.discardable.} =
  ## Set a theme style slot by index (int overload).
  b.setThemeStyle(max(0, styleIndex).uint16, value)

proc themeStyle*(b: UiBuilder, name: string): ptr UiStyle {.inline.} =
  b.themeStyle(b.themeStyleIndex(name))

proc setThemeStyle*(b: var UiBuilder, name: string, value: UiStyle): var UiBuilder {.discardable.} =
  ## Update a named slot, or append and register a new one.
  if name.len == 0:
    quit "Theme style name must not be empty"
  if b.themeStyleIndices.hasKey(name):
    return b.setThemeStyle(b.themeStyleIndex(name), value)
  if b.themeStyles.len >= high(uint16).int:
    quit "Theme style slots exhausted"
  let index = (b.themeStyles.len + 1).uint16
  discard b.setThemeStyle(index, value)
  b.setThemeStyleIndex(name, index)

proc virtualizeNode*(b: var UiBuilder): var UiBuilder {.discardable.} =
  ## Mark the current node so that, if it is absent from a future frame, it is
  ## automatically promoted into a persistent virtual node (see `endUiFrame`).
  b.currentNode.flags.incl VirtualizeNode
  b

proc virtualizeNode*(b: var UiBuilder, animations: seq[UiFieldAnimation]): var UiBuilder {.discardable.} =
  ## Mark the current node to be virtualized (see `virtualizeNode()`) and record the
  ## given per-field `animations` to attach to the resulting virtual node.
  b.currentNode.flags.incl VirtualizeNode
  b.virtualNodeAnimations[uint64(b.currentNode.id)] = animations
  b

proc styleIndex*(b: var UiBuilder, value: uint16): var UiBuilder {.discardable.} =
  ## Fluent setter: set the current node's style index to a theme slot.
  b.setCurrentNodeStyleIndex(value)
  b

proc styleIndex*(b: var UiBuilder, value: int): var UiBuilder {.discardable.} =
  ## Fluent setter: set the current node's style index to a theme slot (int overload).
  b.setCurrentNodeStyleIndex(value)
  b

proc styleIndex*(b: var UiBuilder, value: UiStyleIndex): var UiBuilder {.discardable.} =
  ## Fluent setter: set the current node's style index to a theme slot (int overload).
  b.setCurrentNodeStyleIndex(value.uint16)
  b

proc styleIndex*(b: var UiBuilder, name: string): var UiBuilder {.discardable.} =
  b.setCurrentNodeStyleIndex(name)
  b

proc copyStyleIndex*(b: var UiBuilder, value: uint16): var UiBuilder {.discardable.} =
  ## Fluent setter: copy a theme style into the current node's style slot.
  b.copyCurrentNodeStyleAtIndex(value)
  b

proc copyStyleIndex*(b: var UiBuilder, value: int): var UiBuilder {.discardable.} =
  ## Fluent setter: copy a theme style into the current node's style slot (int overload).
  b.copyCurrentNodeStyleAtIndex(value)
  b

proc copyStyleIndex*(b: var UiBuilder, value: UiStyleIndex): var UiBuilder {.discardable.} =
  ## Fluent setter: copy a theme style into the current node's style slot (int overload).
  b.copyCurrentNodeStyleAtIndex(value.uint16)
  b

proc copyStyleIndex*(b: var UiBuilder, name: string): var UiBuilder {.discardable.} =
  b.copyCurrentNodeStyleAtIndex(name)
  b

proc textStyleIndex*(b: var UiBuilder, value: uint16): var UiBuilder {.discardable.} =
  ## Fluent setter: set the current node's text style index to a theme slot.
  b.setCurrentNodeTextIndex(value)
  b

proc textStyleIndex*(b: var UiBuilder, value: int): var UiBuilder {.discardable.} =
  ## Fluent setter: set the current node's text style index to a theme slot (int overload).
  b.setCurrentNodeTextIndex(value)
  b

proc textStyleIndex*(b: var UiBuilder, name: string): var UiBuilder {.discardable.} =
  b.setCurrentNodeTextIndex(name)
  b

proc copyTextStyleIndex*(b: var UiBuilder, value: uint16): var UiBuilder {.discardable.} =
  ## Fluent setter: copy a theme text style into the current node's text slot.
  b.copyCurrentNodeTextAtIndex(value)
  b

proc copyTextStyleIndex*(b: var UiBuilder, value: int): var UiBuilder {.discardable.} =
  ## Fluent setter: copy a theme text style into the current node's text slot (int overload).
  b.copyCurrentNodeTextAtIndex(value)
  b

proc copyTextStyleIndex*(b: var UiBuilder, value: UiTextStyleIndex): var UiBuilder {.discardable.} =
  ## Fluent setter: copy a theme text style into the current node's text slot (int overload).
  b.copyCurrentNodeTextAtIndex(value.uint16)
  b

proc copyTextStyleIndex*(b: var UiBuilder, name: string): var UiBuilder {.discardable.} =
  b.copyCurrentNodeTextAtIndex(name)
  b

proc setCurrentNodeGap*(b: var UiBuilder, value: float32) {.inline.} =
  ## Set the gap value for the current node.
  b.ensureNodeGap(b.currentNode) = value

proc setCurrentNodeAnchor*(b: var UiBuilder, value: UiNodeAnchor) {.inline.} =
  ## Set the anchor data for the current node.
  b.ensureNodeAnchor(b.currentNode) = value

proc setCurrentNodeTransform*(b: var UiBuilder, value: UiNodeTransform) {.inline.} =
  ## Set the transform for the current node.
  b.ensureNodeTransform(b.currentNode) = value

proc setCurrentNodeCustomCommands*(b: var UiBuilder, value: ArrayView[UiRenderCommand]) {.inline.} =
  ## Set the custom render commands for the current node.
  b.ensureNodeCustomCommands(b.currentNode) = value

proc setCurrentNodeCustomChildLayout*(b: var UiBuilder, value: UiNodeCustomLayout) {.inline.} =
  ## Set the custom child layout for the current node.
  b.ensureNodeCustomChildLayout(b.currentNode) = value

const
  UiIdOffsetBasis = 1469598103934665603'u64
  UiIdPrime = 1099511628211'u64
  UiIdRootSeed = 0xD1CE_BA5E_1234_5678'u64
  UiIdAutoSeed = 0x9E37_79B9_7F4A_7C15'u64

func mixIdByte(hash: uint64, value: uint8): uint64 {.inline.} =
  (hash xor value.uint64) * UiIdPrime

func hashUint64(value: uint64): uint64 =
  var hash = UiIdOffsetBasis
  var v = value
  for _ in 0 ..< 8:
    hash = mixIdByte(hash, (v and 0xFF'u64).uint8)
    v = v shr 8
  hash

func hashChars*(value: openArray[char]): uint64 =
  ## Hash a char sequence using FNV-1a for deterministic node ID generation.
  var hash = UiIdOffsetBasis
  for ch in value:
    hash = mixIdByte(hash, ch.uint8)
  hash

func combineIdHash(seed, part: uint64): uint64 {.inline.} =
  var hash = (seed xor UiIdOffsetBasis) * UiIdPrime
  hash = (hash xor part) * UiIdPrime
  if hash == 0'u64:
    return 1'u64
  hash

func toNodeId*(value: uint64): UiNodeId {.inline.} =
  ## Convert a uint64 to a UiNodeId. Zero is remapped to 1 (the none node is 0).
  UiNodeId(if value == 0'u64: 1'u64 else: value)

func nodeIdValue*(value: UiNodeId): uint64 {.inline.} =
  ## Extract the raw uint64 value from a UiNodeId.
  uint64(value)

func deriveNodeId*(parent: UiNodeId, value: openArray[char]): UiNodeId {.inline.} =
  ## Derive a stable logical ID from a parent ID and character key.
  toNodeId(combineIdHash(nodeIdValue(parent), hashChars(value)))

func rootNodeId*(): UiNodeId {.inline.} =
  ## Returns the deterministic ID of the root node (always created at frame start).
  toNodeId(combineIdHash(UiIdRootSeed, hashChars("root")))

iterator children*(b: UiBuilder, idx: int, frame: ptr UiFrame): int =
  ## Iterate over the child indices of the node at idx in the given frame.
  if idx >= 0 and idx < frame.nodes.len:
    let tail = frame.nodes[idx].lastChild
    if tail >= 0:
      let start = int(frame.nodes[int(tail)].nextSibling)
      var child = start
      while true:
        yield child
        if child == int(tail):
          break
        child = int(frame.nodes[child].nextSibling)

iterator children*(b: UiBuilder, node: ptr UiNode, frame: ptr UiFrame): int =
  ## Iterate over the child indices of the node in the given frame.
  let tail = node.lastChild
  if tail >= 0:
    let start = int(frame.nodes[int(tail)].nextSibling)
    var child = start
    while true:
      yield child
      if child == int(tail):
        break
      child = int(frame.nodes[child].nextSibling)

iterator children*(b: UiBuilder, idx: int): int =
  ## Iterate over the child indices of the node at idx in the current frame.
  if idx >= 0 and idx < b.frame.nodes.len:
    let tail = b.frame.nodes[idx].lastChild
    if tail >= 0:
      let start = int(b.frame.nodes[int(tail)].nextSibling)
      var child = start
      while true:
        yield child
        if child == int(tail):
          break
        child = int(b.frame.nodes[child].nextSibling)

proc childCount*(b: UiBuilder, idx: int): int =
  ## Return the number of children of the node at idx.
  result = 0
  for _ in b.children(idx):
    result.inc

proc firstChildIndex*(b: UiBuilder, idx: int): int {.inline.} =
  ## Return the index of the first child of the node at idx, or -1 if it has no children.
  if idx < 0 or idx >= b.frame.nodes.len:
    return -1

  let tail = b.frame.nodes[idx].lastChild
  if tail < 0:
    return -1

  int(b.frame.nodes[int(tail)].nextSibling)

proc hasLayout*(flags: UiFlags): bool {.inline.} =
  ## Returns true if the flags contain either LayoutVertical or LayoutHorizontal.
  LayoutVertical in flags or LayoutHorizontal in flags

proc isAnchoredLayoutX*(node: UiNode): bool {.inline.} =
  ## Returns true if the node uses anchored layout on the X axis.
  AnchorX in node.flags

proc isAnchoredLayoutY*(node: UiNode): bool {.inline.} =
  ## Returns true if the node uses anchored layout on the Y axis.
  AnchorY in node.flags

proc isAnchoredLayout*(node: UiNode): bool {.inline.} =
  ## Returns true if the node uses anchored layout on either axis.
  isAnchoredLayoutX(node) or isAnchoredLayoutY(node)

proc isHorizontalLayout*(flags: UiFlags): bool {.inline.} =
  ## Returns true if the flags indicate a horizontal layout.
  LayoutHorizontal in flags

proc isVerticalLayout*(flags: UiFlags): bool {.inline.} =
  ## Returns true if the flags indicate a vertical layout.
  LayoutVertical in flags

proc isReverseLayout*(flags: UiFlags): bool {.inline.} =
  ## Returns true if the flags indicate reverse direction layout.
  DirectionReverse in flags

proc setNodeLayoutKind*(flags: var UiFlags, value: UiFlag) {.inline.} =
  ## Set the layout kind flag, clearing both LayoutVertical and LayoutHorizontal first.
  flags.excl LayoutVertical
  flags.excl LayoutHorizontal
  flags.incl value

proc setNodeDirectionKind*(flags: var UiFlags, value: UiFlag) {.inline.} =
  ## Set the direction kind flag, clearing DirectionReverse first.
  flags.excl DirectionReverse
  if value == DirectionReverse:
    flags.incl DirectionReverse

proc nextAutoNodeKey*(b: var UiBuilder, parentIndex: int): uint64 =
  ## Return the next auto-generated child key for the given parent, incrementing its counter.
  if parentIndex < 0 or parentIndex >= b.autoChildCounter.len:
    return 1'u64

  let current = b.autoChildCounter[parentIndex]
  b.autoChildCounter[parentIndex] = current + 1
  current.uint64 + 1'u64

func noneIdScopeHash*(): uint64 {.inline.} =
  ## Returns the base hash value used when no ID scope is active.
  UiIdOffsetBasis

func currentNodePathId*(b: UiBuilder): UiNodeId {.inline.} =
  ## Returns the node ID at the top of the ID stack, or the root node ID if empty.
  if b.nodeIdStack.len > 0:
    b.nodeIdStack[^1]
  else:
    rootNodeId()

func currentIdSeed*(b: UiBuilder): uint64 {.inline.} =
  ## Compute the current ID seed by combining the node path ID with any active ID scope.
  var seed = nodeIdValue(b.currentNodePathId())
  if b.idScopeStack.len > 0:
    seed = combineIdHash(seed, b.idScopeStack[^1])
  seed

proc computeChildNodeId(b: var UiBuilder, parentIndex: int, explicitKeyHash: uint64): UiNodeId =
  let keyHash =
    if explicitKeyHash != 0'u64:
      explicitKeyHash
    else:
      combineIdHash(UiIdAutoSeed, hashUint64(b.nextAutoNodeKey(parentIndex)))
  toNodeId(combineIdHash(b.currentIdSeed(), keyHash))

proc generateId*(b: var UiBuilder): UiNodeId =
  b.computeChildNodeId(b.stack[^1], 0)

proc generateId*(b: var UiBuilder, value: uint64): UiNodeId =
  b.computeChildNodeId(b.stack[^1], hashUint64(value))

proc generateId*(b: var UiBuilder, value: string): UiNodeId =
  b.computeChildNodeId(b.stack[^1], hashChars(value))

proc pushId*(b: var UiBuilder, value: uint64): var UiBuilder {.discardable.} =
  ## Push an ID scope by hashing the given uint64 value onto the scope stack.
  let parentHash = if b.idScopeStack.len > 0: b.idScopeStack[^1] else: noneIdScopeHash()
  b.idScopeStack.add combineIdHash(parentHash, hashUint64(value))
  b

proc pushId*(b: var UiBuilder, value: openArray[char]): var UiBuilder {.discardable.} =
  ## Push an ID scope by hashing the given char array onto the scope stack.
  let parentHash = if b.idScopeStack.len > 0: b.idScopeStack[^1] else: noneIdScopeHash()
  b.idScopeStack.add combineIdHash(parentHash, hashChars(value))
  b

proc popId*(b: var UiBuilder): var UiBuilder {.discardable.} =
  ## Pop the top ID scope from the stack.
  if b.idScopeStack.len > 0:
    discard b.idScopeStack.pop()
  b

proc clearFrameOutput(output: var UiFrameOutput) =
  output.hoveredId = noneNodeId()
  output.hoveredIndex = -1
  output.scrolledId = noneNodeId()
  output.scrolledIndex = -1
  output.hoverBeganId = noneNodeId()
  output.hoverEndedId = noneNodeId()
  output.pressedId = noneNodeId()
  output.pressedIndex = -1
  output.heldId = noneNodeId()
  output.heldIndex = -1
  output.draggedId = noneNodeId()
  output.draggedIndex = -1
  output.rightPressedId = noneNodeId()
  output.rightPressedIndex = -1
  output.clickedId = noneNodeId()
  output.clickedIndex = -1
  output.pressedClickCount = 0
  output.clickedClickCount = 0
  output.rightClickedId = noneNodeId()
  output.rightClickedIndex = -1
  output.commandLayers.setLen(0)
  output.commands.setLen(0)

proc initDefaultThemeStyles*(): seq[UiStyle] =
  result = newSeq[UiStyle](UiThemeStyleSlotCount)

  let grayWindow = UiColor(r: 0.07'f32, g: 0.07'f32, b: 0.08'f32, a: 1.0'f32)
  let grayBg = UiColor(r: 0.07'f32, g: 0.07'f32, b: 0.08'f32, a: 1.0'f32)
  let graySurface = UiColor(r: 0.10'f32, g: 0.10'f32, b: 0.11'f32, a: 1.0'f32)
  let grayButton = UiColor(r: 0.18'f32, g: 0.18'f32, b: 0.20'f32, a: 1.0'f32)
  let graySurfaceHi = UiColor(r: 0.15'f32, g: 0.15'f32, b: 0.16'f32, a: 1.0'f32)
  let grayHover = UiColor(r: 0.26'f32, g: 0.26'f32, b: 0.29'f32, a: 1.0'f32)
  let grayBorder = UiColor(r: 0.22'f32, g: 0.22'f32, b: 0.25'f32, a: 1.0'f32)
  let grayBorderStrong = UiColor(r: 0.32'f32, g: 0.32'f32, b: 0.36'f32, a: 1.0'f32)
  let grayScroll = UiColor(r: 0.30'f32, g: 0.30'f32, b: 0.34'f32, a: 0.95'f32)
  let accent = UiColor(r: 0.95'f32, g: 0.55'f32, b: 0.15'f32, a: 1.0'f32)

  result[int(UiStyleIndexDefault) - 1] = UiStyle(
  )
  result[int(UiStyleIndexWindow) - 1] = UiStyle(
    borderWidth: 1.0'f32,
    cornerRadius: 6.0'f32,
    fillColor: grayWindow,
    borderColor: grayBorderStrong,
  )
  result[int(UiStyleIndexWindowTitleBar) - 1] = UiStyle(
    paddingX: 4.0'f32,
    paddingY: 4.0'f32,
    fillColor: graySurface,
  )
  result[int(UiStyleIndexWindowTitleBarCollapseHover) - 1] = UiStyle(
    cornerRadius: 2.0'f32,
    fillColor: grayHover,
  )
  result[int(UiStyleIndexWindowContent) - 1] = UiStyle(
    paddingX: 0.0'f32,
    paddingY: 0.0'f32,
  )
  result[int(UiStyleIndexWindowResizeHandle) - 1] = UiStyle(
    cornerRadius: 2.0'f32,
    fillColor: grayBorderStrong,
  )
  result[int(UiStyleIndexButton) - 1] = UiStyle(
    paddingX: 4.0'f32,
    paddingY: 0.0'f32,
    borderWidth: 0.0'f32,
    cornerRadius: 4.0'f32,
    fillColor: grayButton,
    borderColor: grayBorder,
  )
  result[int(UiStyleIndexButtonHover) - 1] = UiStyle(
    paddingX: 4.0'f32,
    paddingY: 0.0'f32,
    borderWidth: 1.0'f32,
    cornerRadius: 4.0'f32,
    fillColor: grayHover,
    borderColor: accent,
  )
  result[int(UiStyleIndexCheckbox) - 1] = UiStyle(
    borderWidth: 0.0'f32,
    cornerRadius: 4.0'f32,
    fillColor: grayButton,
    borderColor: grayBorderStrong,
  )
  result[int(UiStyleIndexCheckboxHover) - 1] = UiStyle(
    borderWidth: 1.0'f32,
    cornerRadius: 4.0'f32,
    fillColor: grayHover,
    borderColor: accent,
  )
  result[int(UiStyleIndexCheckboxMark) - 1] = UiStyle(
    fillColor: accent,
  )
  result[int(UiStyleIndexSlider) - 1] = UiStyle(
  )
  result[int(UiStyleIndexSliderTrack) - 1] = UiStyle(
    borderWidth: 0.0'f32,
    cornerRadius: 4.0'f32,
    fillColor: graySurface,
    borderColor: grayBorderStrong,
  )
  result[int(UiStyleIndexSliderTrackHover) - 1] = UiStyle(
    borderWidth: 0.0'f32,
    cornerRadius: 4.0'f32,
    fillColor: grayHover,
    borderColor: grayBorderStrong,
  )
  result[int(UiStyleIndexSliderFill) - 1] = UiStyle(
    cornerRadius: 4.0'f32,
    fillColor: accent,
    borderColor: accent,
  )
  result[int(UiStyleIndexSliderHandle) - 1] = UiStyle(
    cornerRadius: 4.0'f32,
    fillColor: accent,
  )
  result[int(UiStyleIndexScrollBar) - 1] = UiStyle(
    cornerRadius: 4.0'f32,
    fillColor: UiColor(r: 0.10'f32, g: 0.10'f32, b: 0.11'f32, a: 0.92'f32),
  )
  result[int(UiStyleIndexScrollBarHandle) - 1] = UiStyle(
    cornerRadius: 4.0'f32,
    fillColor: grayScroll,
  )
  result[int(UiStyleIndexScrollBarHandleHover) - 1] = UiStyle(
    cornerRadius: 4.0'f32,
    fillColor: grayBorderStrong,
  )
  result[int(UiStyleIndexTabBarHeader) - 1] = UiStyle(
    paddingX: 4.0'f32,
    paddingY: 4.0'f32,
    borderWidth: 0.0'f32,
    cornerRadius: 6.0'f32,
    fillColor: graySurface,
    borderColor: grayBorder,
  )
  result[int(UiStyleIndexTabBarItem) - 1] = UiStyle(
    paddingX: 6.0'f32,
    paddingY: 2.0'f32,
    borderWidth: 0.0'f32,
    cornerRadius: 4.0'f32,
    fillColor: grayButton,
    borderColor: grayBorder,
  )
  result[int(UiStyleIndexTabBarItemActive) - 1] = UiStyle(
    paddingX: 6.0'f32,
    paddingY: 2.0'f32,
    borderWidth: 1.0'f32,
    cornerRadius: 4.0'f32,
    fillColor: grayHover,
    borderColor: accent,
  )
  result[int(UiStyleIndexTabBarContent) - 1] = UiStyle(
    paddingX: 6.0'f32,
    paddingY: 6.0'f32,
    borderWidth: 0.0'f32,
    cornerRadius: 6.0'f32,
    fillColor: grayBg,
    borderColor: grayBorder,
  )
  result[int(UiStyleIndexTextField) - 1] = UiStyle(
    paddingX: 6.0'f32,
    paddingY: 6.0'f32,
    borderWidth: 0.0'f32,
    cornerRadius: 4.0'f32,
    fillColor: graySurface,
    borderColor: grayBorder,
  )
  result[int(UiStyleIndexTextFieldFocused) - 1] = UiStyle(
    paddingX: 6.0'f32,
    paddingY: 6.0'f32,
    borderWidth: 1.0'f32,
    cornerRadius: 4.0'f32,
    fillColor: graySurfaceHi,
    borderColor: accent,
  )
  result[int(UiStyleIndexTextFieldHint) - 1] = UiStyle(
  )
  result[int(UiStyleIndexTextCursor) - 1] = UiStyle(
    fillColor: accent,
  )
  result[int(UiStyleIndexMenu) - 1] = UiStyle(
    paddingX: 4.0'f32,
    paddingY: 4.0'f32,
    borderWidth: 1.0'f32,
    cornerRadius: 6.0'f32,
    fillColor: graySurface,
    borderColor: grayBorder,
  )
  result[int(UiStyleIndexMenuItem) - 1] = UiStyle(
    paddingX: 4.0'f32,
    paddingY: 2.0'f32,
    borderWidth: 0.0'f32,
    cornerRadius: 4.0'f32,
    fillColor: UiColor(r: 0.13'f32, g: 0.13'f32, b: 0.14'f32, a: 0.0'f32),
    borderColor: UiColor(r: 0.13'f32, g: 0.13'f32, b: 0.14'f32, a: 0.0'f32),
  )
  result[int(UiStyleIndexMenuItemHover) - 1] = UiStyle(
    paddingX: 4.0'f32,
    paddingY: 2.0'f32,
    borderWidth: 0.0'f32,
    cornerRadius: 4.0'f32,
    fillColor: graySurfaceHi,
    borderColor: graySurfaceHi,
  )
  result[int(UiStyleIndexMenuItemSelected) - 1] = UiStyle(
    paddingX: 4.0'f32,
    paddingY: 2.0'f32,
    borderWidth: 0.0'f32,
    cornerRadius: 4.0'f32,
    fillColor: grayHover,
    borderColor: grayHover,
  )
  result[int(UiStyleIndexMenuBar) - 1] = UiStyle(
    paddingX: 4.0'f32,
    paddingY: 4.0'f32,
    borderWidth: 0.0'f32,
    cornerRadius: 0.0'f32,
    fillColor: graySurfaceHi,
    borderColor: grayBorder,
  )
  result[int(UiStyleIndexPanel) - 1] = UiStyle(
    paddingX: 8.0'f32,
    paddingY: 8.0'f32,
    borderWidth: 0.0'f32,
    cornerRadius: 4.0'f32,
    fillColor: grayWindow,
    borderColor: grayBorder,
  )
  result[int(UiStyleIndexStage) - 1] = UiStyle(
    paddingX: 8.0'f32,
    paddingY: 8.0'f32,
    borderWidth: 0.0'f32,
    cornerRadius: 4.0'f32,
    fillColor: grayWindow,
    borderColor: grayBorder,
  )
  result[int(UiStyleIndexCard) - 1] = UiStyle(
    paddingX: 10.0'f32,
    paddingY: 10.0'f32,
    borderWidth: 0.0'f32,
    cornerRadius: 4.0'f32,
    fillColor: grayWindow,
    borderColor: grayBorder,
  )
  result[int(UiStyleIndexHeader) - 1] = UiStyle(
    paddingX: 8.0'f32,
    paddingY: 6.0'f32,
    borderWidth: 0.0'f32,
    cornerRadius: 4.0'f32,
    fillColor: graySurfaceHi,
    borderColor: grayBorder,
  )
  result[int(UiStyleIndexRow) - 1] = UiStyle(
    paddingX: 4.0'f32,
    paddingY: 2.0'f32,
    borderWidth: 0.0'f32,
    cornerRadius: 3.0'f32,
    fillColor: graySurface,
    borderColor: graySurface,
  )
  result[int(UiStyleIndexRowAlt) - 1] = UiStyle(
    paddingX: 4.0'f32,
    paddingY: 2.0'f32,
    borderWidth: 0.0'f32,
    cornerRadius: 3.0'f32,
    fillColor: graySurfaceHi,
    borderColor: graySurfaceHi,
  )
  result[int(UiStyleIndexTooltip) - 1] = UiStyle(
    paddingX: 4.0'f32,
    paddingY: 2.0'f32,
    borderWidth: 1.0'f32,
    cornerRadius: 4.0'f32,
    fillColor: graySurface,
    borderColor: grayBorder,
  )
  result[int(UiStyleIndexAccent) - 1] = UiStyle(
    paddingX: 4.0'f32,
    paddingY: 2.0'f32,
    borderWidth: 1.0'f32,
    cornerRadius: 4.0'f32,
    fillColor: accent,
    borderColor: accent,
  )
  result[int(UiStyleIndexCursor) - 1] = UiStyle(fillColor: graySurfaceHi)
  result[int(UiStyleIndexSelection) - 1] = UiStyle(fillColor: UiColor(r: 0.3'f32, g: 0.4'f32, b: 0.6'f32, a: 0.5'f32))
  result[int(UiStyleIndexSearchMatch) - 1] = UiStyle(fillColor: UiColor(r: 0.9'f32, g: 0.7'f32, b: 0.2'f32, a: 0.4'f32))
  let searchMatchStyle = result[int(UiStyleIndexSearchMatch) - 1]
  result[int(UiStyleIndexMatchingText) - 1] = searchMatchStyle
  result[int(UiStyleIndexContext) - 1] = UiStyle(fillColor: graySurface)
  for index in UiStyleIndexDiffInsertedLine .. UiStyleIndexDiffChangedText:
    let fill = case index
      of UiStyleIndexDiffInsertedLine, UiStyleIndexDiffInsertedText: UiColor(r: 0.1'f32, g: 0.2'f32, b: 0.1'f32, a: 1)
      of UiStyleIndexDiffRemovedLine, UiStyleIndexDiffRemovedText: UiColor(r: 0.2'f32, g: 0.1'f32, b: 0.1'f32, a: 1)
      else: UiColor(r: 0.2'f32, g: 0.2'f32, b: 0.1'f32, a: 1)
    result[index.int - 1] = UiStyle(fillColor: fill)
  var activePanel = result[int(UiStyleIndexPanel) - 1]
  activePanel.fillColor = UiColor(r: 0.08'f32, g: 0.08'f32, b: 0.09'f32, a: 1.0'f32)
  result[int(UiStyleIndexPanelActive) - 1] = activePanel
  var activeHeader = result[int(UiStyleIndexHeader) - 1]
  activeHeader.fillColor = grayHover
  result[int(UiStyleIndexHeaderActive) - 1] = activeHeader

proc initDefaultThemeTextStyles*(): seq[UiNodeText] =
  result = newSeq[UiNodeText](UiTextStyleCount)

  let defaultText = UiColor(r: 0.86'f32, g: 0.86'f32, b: 0.88'f32, a: 1.0'f32)
  let accentWarm = UiColor(r: 0.95'f32, g: 0.55'f32, b: 0.15'f32, a: 1.0'f32)

  result[int(UiStyleIndexDefaultText) - 1] = UiNodeText(
    fontSize: 14,
    text: "Default".uiString,
    textColor: defaultText,
  )
  result[int(UiStyleIndexSmallText) - 1] = UiNodeText(
    fontSize: 12,
    text: "Small".uiString,
    textColor: defaultText,
  )
  result[int(UiStyleIndexLargeText) - 1] = UiNodeText(
    fontSize: 18,
    text: "Large".uiString,
    textColor: defaultText,
  )
  result[int(UiStyleIndexExtraLargeText) - 1] = UiNodeText(
    fontSize: 50,
    text: "Extra Large".uiString,
    textColor: defaultText,
  )
  result[int(UiStyleIndexButtonText) - 1] = UiNodeText(
    fontSize: 14,
    text: "Button".uiString,
    textColor: UiColor(r: 0.96'f32, g: 0.96'f32, b: 0.98'f32, a: 1.0'f32),
  )
  result[int(UiStyleIndexMenuItemHoverText) - 1] = UiNodeText(
    fontSize: 14,
    text: "Menu Item Hover".uiString,
    textColor: UiColor(r: 0.98'f32, g: 0.98'f32, b: 0.99'f32, a: 1.0'f32),
  )
  result[int(UiStyleIndexMenuItemText) - 1] = UiNodeText(
    fontSize: 14,
    text: "Menu Item".uiString,
    textColor: UiColor(r: 0.94'f32, g: 0.95'f32, b: 0.97'f32, a: 1.0'f32),
  )
  result[int(UiStyleIndexLabelText) - 1] = UiNodeText(
    fontSize: 14,
    text: "Label".uiString,
    textColor: UiColor(r: 0.94'f32, g: 0.94'f32, b: 0.97'f32, a: 1.0'f32),
  )
  result[int(UiStyleIndexWindowText) - 1] = UiNodeText(
    fontSize: 14,
    text: "Window".uiString,
    textColor: defaultText,
  )
  result[int(UiStyleIndexWindowTitleBarText) - 1] = UiNodeText(
    fontSize: 16,
    text: "Window Title Bar".uiString,
    textColor: UiColor(r: 0.95'f32, g: 0.96'f32, b: 0.99'f32, a: 1.0'f32),
  )
  result[int(UiStyleIndexWindowContentText) - 1] = UiNodeText(
    fontSize: 14,
    text: "Window Content".uiString,
    textColor: UiColor(r: 0.90'f32, g: 0.92'f32, b: 0.96'f32, a: 1.0'f32),
  )
  result[int(UiStyleIndexButtonHoverText) - 1] = UiNodeText(
    fontSize: 14,
    text: "Button Hover".uiString,
    textColor: UiColor(r: 0.96'f32, g: 0.96'f32, b: 0.98'f32, a: 1.0'f32),
  )
  result[int(UiStyleIndexCheckboxText) - 1] = UiNodeText(
    fontSize: 14,
    text: "Checkbox".uiString,
    textColor: defaultText,
  )
  result[int(UiStyleIndexCheckboxHoverText) - 1] = UiNodeText(
    fontSize: 14,
    text: "Checkbox Hover".uiString,
    textColor: defaultText,
  )
  result[int(UiStyleIndexCheckboxMarkText) - 1] = UiNodeText(
    fontSize: 14,
    text: "Checkbox Mark".uiString,
    textColor: accentWarm,
  )
  result[int(UiStyleIndexSliderText) - 1] = UiNodeText(
    fontSize: 14,
    text: "Slider".uiString,
    textColor: UiColor(r: 0.94'f32, g: 0.94'f32, b: 0.97'f32, a: 1.0'f32),
  )
  result[int(UiStyleIndexTabBarHeaderText) - 1] = UiNodeText(
    fontSize: 14,
    text: "Tab Bar Header".uiString,
    textColor: defaultText,
  )
  result[int(UiStyleIndexTabBarItemText) - 1] = UiNodeText(
    fontSize: 14,
    text: "Tab Bar Item".uiString,
    textColor: UiColor(r: 0.86'f32, g: 0.88'f32, b: 0.92'f32, a: 1.0'f32),
  )
  result[int(UiStyleIndexTabBarItemActiveText) - 1] = UiNodeText(
    fontSize: 14,
    text: "Tab Bar Item Active".uiString,
    textColor: UiColor(r: 0.98'f32, g: 0.98'f32, b: 0.98'f32, a: 1.0'f32),
  )
  result[int(UiStyleIndexTabBarContentText) - 1] = UiNodeText(
    fontSize: 14,
    text: "Tab Bar Content".uiString,
    textColor: defaultText,
  )
  result[int(UiStyleIndexTextFieldText) - 1] = UiNodeText(
    fontSize: 14,
    text: "Text Field".uiString,
    textColor: UiColor(r: 0.94'f32, g: 0.94'f32, b: 0.97'f32, a: 1.0'f32),
  )
  result[int(UiStyleIndexTextFieldFocusedText) - 1] = UiNodeText(
    fontSize: 14,
    text: "Text Field Focused".uiString,
    textColor: UiColor(r: 0.94'f32, g: 0.94'f32, b: 0.97'f32, a: 1.0'f32),
  )
  result[int(UiStyleIndexTextFieldHintText) - 1] = UiNodeText(
    fontSize: 14,
    text: "Text Field Hint".uiString,
    textColor: UiColor(r: 0.50'f32, g: 0.55'f32, b: 0.65'f32, a: 1.0'f32),
  )
  result[int(UiStyleIndexHeadingText) - 1] = UiNodeText(
    fontSize: 18,
    text: "Heading".uiString,
    textColor: UiColor(r: 0.95'f32, g: 0.55'f32, b: 0.15'f32, a: 1.0'f32),
  )
  result[int(UiStyleIndexMutedText) - 1] = UiNodeText(
    fontSize: 12,
    text: "Muted".uiString,
    textColor: UiColor(r: 0.84'f32, g: 0.88'f32, b: 0.94'f32, a: 1.0'f32),
  )
  result[int(UiStyleIndexHeaderText) - 1] = UiNodeText(
    fontSize: 12,
    text: "Header".uiString,
    textColor: UiColor(r: 0.95'f32, g: 0.55'f32, b: 0.15'f32, a: 1.0'f32),
  )
  result[int(UiStyleIndexDefaultMono) - 1] = UiNodeText(
    fontSize: 14,
    text: "Mono".uiString,
    textColor: defaultText,
  )
  let baseTextStyle = result[int(UiStyleIndexDefaultText) - 1]
  for index in UiStyleIndexCursorText .. UiTextStyleIndex.high:
    result[index.int - 1] = baseTextStyle
  result[int(UiStyleIndexErrorText) - 1].textColor = UiColor(r: 1, g: 0.3'f32, b: 0.3'f32, a: 1)
  result[int(UiStyleIndexWarningText) - 1].textColor = accentWarm
  result[int(UiStyleIndexInfoText) - 1].textColor = UiColor(r: 0.3'f32, g: 0.7'f32, b: 1, a: 1)
  result[int(UiStyleIndexHintText) - 1].textColor = UiColor(r: 0.5'f32, g: 0.8'f32, b: 0.6'f32, a: 1)
  result[int(UiStyleIndexMenuItemSelectedText) - 1] = result[int(UiStyleIndexMenuItemHoverText) - 1]
  for index in UiStyleIndexRainbow0Text .. UiStyleIndexRainbow9Text:
    result[index.int - 1].textColor = UiColor()
  let ansiColors = [
    UiColor(r: 0.5'f32, g: 0.5'f32, b: 0.5'f32, a: 1), UiColor(r: 1, g: 0.5'f32, b: 0.5'f32, a: 1),
    UiColor(r: 0.5'f32, g: 1, b: 0.5'f32, a: 1), UiColor(r: 1, g: 1, b: 0.5'f32, a: 1),
    UiColor(r: 0.5'f32, g: 0.5'f32, b: 1, a: 1), UiColor(r: 1, g: 0.5'f32, b: 1, a: 1),
    UiColor(r: 0.5'f32, g: 1, b: 1, a: 1), UiColor(r: 1, g: 1, b: 1, a: 1),
    UiColor(r: 0.7'f32, g: 0.7'f32, b: 0.7'f32, a: 1), UiColor(r: 1, g: 0.7'f32, b: 0.7'f32, a: 1),
    UiColor(r: 0.7'f32, g: 1, b: 0.7'f32, a: 1), UiColor(r: 1, g: 1, b: 0.7'f32, a: 1),
    UiColor(r: 0.7'f32, g: 0.7'f32, b: 1, a: 1), UiColor(r: 1, g: 0.7'f32, b: 1, a: 1),
    UiColor(r: 0.7'f32, g: 1, b: 1, a: 1), UiColor(r: 1, g: 1, b: 1, a: 1)]
  for i, tint in ansiColors:
    result[UiStyleIndexTerminalAnsiBlackText.int - 1 + i].textColor = tint

func rgba*[T: SomeNumber](r, g, b: T, a: T = T(1)): UiColor =
  ## Construct a UiColor from numeric values (0-1 range for float, 0-255 for int).
  UiColor(r: r.float32, g: g.float32, b: b.float32, a: a.float32)

func hasPerCornerRadii*(style: UiStyle): bool {.inline.} =
  style.cornerRadii.topLeft != 0.0'f32 or
    style.cornerRadii.topRight != 0.0'f32 or
    style.cornerRadii.bottomRight != 0.0'f32 or
    style.cornerRadii.bottomLeft != 0.0'f32

func hasPerSideBorderWidths*(style: UiStyle): bool {.inline.} =
  style.borderWidths.left != 0.0'f32 or
    style.borderWidths.top != 0.0'f32 or
    style.borderWidths.right != 0.0'f32 or
    style.borderWidths.bottom != 0.0'f32

func hasColor(color: UiColor): bool {.inline.} =
  color.r != 0.0'f32 or color.g != 0.0'f32 or
    color.b != 0.0'f32 or color.a != 0.0'f32

func hasPerSideBorderColors*(style: UiStyle): bool {.inline.} =
  style.borderColors.left.hasColor or
    style.borderColors.top.hasColor or
    style.borderColors.right.hasColor or
    style.borderColors.bottom.hasColor

func resolvedCornerRadii*(style: UiStyle): UiCornerRadii {.inline.} =
  if style.hasPerCornerRadii: style.cornerRadii
  else: uniformCornerRadii(style.cornerRadius)

func resolvedBorderWidths*(style: UiStyle): UiBorderWidths {.inline.} =
  if style.hasPerSideBorderWidths: style.borderWidths
  else: uniformBorderWidths(style.borderWidth)

func resolvedBorderColors*(style: UiStyle): UiBorderColors {.inline.} =
  if style.hasPerSideBorderColors: style.borderColors
  else: uniformBorderColors(style.borderColor)

proc fmt1*(value: float32): string =
  ## Format a float32 to 1 decimal place.
  formatFloat(value.float64, ffDecimal, 1)

proc fmt2*(value: float32): string =
  ## Format a float32 to 2 decimal places.
  formatFloat(value.float64, ffDecimal, 2)

proc nodeDebugName*(node: UiNode): string =
  ## Return the debug name of a node, or "<unnamed>" if debug names are disabled or empty.
  when defined(nuiDebug):
    if node.debugName.len <= 0:
      return "<unnamed>"
    result = node.debugName
  else:
    return "<unnamed>"

template traceUiNode*(b: UiBuilder, eventName: string, idx: int): untyped =
  ## Log node details (id, pos, size, flags) when debugLogUi is defined.
  when defined(debugLogUi) and not defined(nimony):
    if idx >= 0 and idx < b.frame.nodes.len:
      let n = b.frame.nodes[idx].addr
      debugLog(
        eventName &
        " idx=" & $idx &
        " id=" & $nodeIdValue(n.id) &
        " pos=(" & fmt1(n.pos.x) & "," & fmt1(n.pos.y) & ")" &
        " size=(" & fmt1(n.size.x) & "," & fmt1(n.size.y) & ")" &
        " flags=" & $n.flags
      )

proc themeSlotName*(name: string): string =
  result = ""
  let suffix = name["UiStyleIndex".len .. ^1].replace("ScrollBar", "Scrollbar")
  for c in suffix:
    if c in {'A' .. 'Z'}:
      if result.len > 0:
        result.add '-'
      result.add c.toLowerAscii
    else:
      result.add c

proc newBuilder*(measureText: UiMeasureTextFn, buildTextMesh: UiBuildTextMeshFn = nil,
  textHeight = 16.0'f32, antialiasMeshWidth = 0.0'f32,
  backendType = UiBackendType.Graphical): UiBuilder =
  ## Create a new UiBuilder with default theme styles and the given text metrics.
  let frameArenaPtr = cast[ptr Arena](alloc0(sizeof(Arena)))
  let previousFrameArenaPtr = cast[ptr Arena](alloc0(sizeof(Arena)))
  frameArenaPtr[] = initArena(3 * 1024 * 1024)
  previousFrameArenaPtr[] = initArena(3 * 1024 * 1024)

  var sentinelNode: ref UiNode = (ref UiNode)()
  result = UiBuilder(
    backendType: backendType,
    frame: UiFrame(
      arena: frameArenaPtr,
      arenaCheckpoint: 0'u64,
      nodeIdToIndex: initTable[uint64, int](),
    ),
    previousFrame: UiFrame(
      arena: previousFrameArenaPtr,
      arenaCheckpoint: 0'u64,
      nodeIdToIndex: initTable[uint64, int](),
    ),
    themeStyles: initDefaultThemeStyles(),
    themeTextStyles: initDefaultThemeTextStyles(),
    animations: @[],
    animationSpeed: 1.0'f32,
    antialiasMeshWidth: max(0.0'f32, antialiasMeshWidth),
    defaultText: UiNodeText(measuredTextDirty: true, fontSize: textHeight, textColor: UiColor(r: 0.92'f32, g: 0.92'f32, b: 0.92'f32, a: 1.0'f32)),
    defaultStyle: UiStyle(),
    defaultAnchor: UiNodeAnchor(),
    defaultTransform: UiNodeTransform(scale: vec2(1.0'f32, 1.0'f32), pivot: vec2(0.5'f32, 0.5'f32)),
    measureText: measureText,
    sentinelNode: sentinelNode,
    currentNode: cast[ptr UiNode](sentinelNode),
    lastNode: cast[ptr UiNode](sentinelNode),
    fontScale: 1,
  )

  for index in UiStyleIndexDefault .. UiStyleIndex.high:
    discard result.setThemeStyleIndex(themeSlotName($index), index)
  for index in UiStyleIndexDefaultText .. UiTextStyleIndex.high:
    discard result.setThemeTextStyleIndex(themeSlotName($index), index)

  result.textArrangementCacheCapacity = 4096
  result.measureText = measureText
  result.buildTextMesh = buildTextMesh
  result.previousOutput.clearFrameOutput()
  result.frameOutput.clearFrameOutput()
  if result.themeStyles.len >= int(UiStyleIndexDefault):
    result.defaultStyle = result.themeStyles[int(UiStyleIndexDefault) - 1]

proc shouldRender*(b: var UiBuilder, hadEvents: bool): bool =
  ## Return whether an on-demand host should render, including one grace frame
  ## after the last frame with a real activity trigger.
  var hasActivity = hadEvents or b.anythingAnimating or b.pendingSemanticRequests.len > 0 or b.virtualNodes.len > 0 or
    b.middleDragScroll != vec2(0.0'f32, 0.0'f32)

  if not hasActivity:
    for animation in b.animations:
      if animation.unchangedFrames == 0:
        for field in animation.fields:
          if field.currentValue != field.targetValue:
            hasActivity = true
            break
      if hasActivity:
        break

  result = hasActivity or b.renderedOnDemandLastPoll
  b.renderedOnDemandLastPoll = hasActivity

proc openUrl*(b: var UiBuilder, url: string): bool {.raises: [].} =
  let openUrlFn = b.openUrlFn
  if openUrlFn != nil:
    return openUrlFn(url)
  false

proc findNodeIndexById*(nodes: openArray[UiNode], id: UiNodeId, indexHint = -1): int =
  ## Find a node's index by its ID in a node array. Uses indexHint for a fast local search first.
  if id == noneNodeId():
    return -1

  prof("findNodeIndexById")
  if indexHint > 0 and nodes.len > 1:
    let clampedIndexHint = clamp(indexHint, 0, nodes.high)
    # prof("fast")
    if nodes[clampedIndexHint].id == id:
      return clampedIndexHint

    var left = clampedIndexHint - 1
    var right = clampedIndexHint + 1
    while left >= 0 or right < nodes.len:
      if right < nodes.len and nodes[right].id == id:
        return right
      if left >= 0 and nodes[left].id == id:
        return left
      dec left
      inc right

    return -1

  # prof("slow")
  for i in 0 ..< nodes.len:
    if nodes[i].id == id:
      return i
  return -1

proc indexNode*(b: var UiBuilder, nodeId: UiNodeId = noneNodeId(), nodeIdx = -1): var UiBuilder {.discardable.} =
  ## Register a node's ID-to-index mapping in the lookup table for the current frame.
  let resolvedIdx =
    if nodeIdx >= 0:
      nodeIdx
    elif b.stack.len > 0:
      b.stack[^1]
    else:
      -1

  if resolvedIdx < 0 or resolvedIdx >= b.frame.nodes.len:
    return b

  let resolvedId =
    if nodeId != noneNodeId():
      nodeId
    else:
      b.frame.nodes[resolvedIdx].id

  if resolvedId != noneNodeId():
    b.frame.nodeIdToIndex[nodeIdValue(resolvedId)] = resolvedIdx
  b

proc nodeIndex*(b: UiBuilder, nodeId: UiNodeId, indexHint: int = -1, usePreviousFrame = false): int =
  ## Look up a node's index by its ID. Uses the lookup table first, falls back to linear search.
  if nodeId == noneNodeId():
    return -1

  let key = nodeIdValue(nodeId)
  if usePreviousFrame:
    if b.previousFrame.nodeIdToIndex.hasKey(key):
      return b.previousFrame.nodeIdToIndex.getOrQuit(key)

    return findNodeIndexById(b.previousFrame.nodes, nodeId, indexHint)

  if b.frame.nodeIdToIndex.hasKey(key):
    return b.frame.nodeIdToIndex.getOrQuit(key)
  findNodeIndexById(b.frame.nodes, nodeId, indexHint)

proc previousNodeIndex*(b: UiBuilder, nodeId: UiNodeId, indexHint: int = -1): int {.inline.} =
  ## Look up a node's index in the previous frame's node array.
  prof("previousNodeIndex")
  b.nodeIndex(nodeId, indexHint, usePreviousFrame = true)

proc currentNodeIndex*(b: UiBuilder, nodeId: UiNodeId, indexHint: int = -1): int {.inline.} =
  ## Look up a node's index in the current frame's node array.
  prof("currentNodeIndex")
  b.nodeIndex(nodeId, indexHint, usePreviousFrame = false)

proc currentNodeIndex*(b: UiBuilder): int {.inline.} =
  ## Index of the current node in the current frame.
  b.stack[^1]

proc registerFocusItem*(b: var UiBuilder, nodeId: UiNodeId, nodeIndex: int,
    scopeId: UiNodeId = noneNodeId(), flags: UiFocusFlags = {FocusTabStop},
    tabOrder = 0): var UiBuilder {.discardable.} =
  ## Register a logical focus item, optionally backed by a rendered node.
  for index in 0 ..< b.frame.focusItems.len:
    if b.frame.focusItems[index].nodeId == nodeId:
      if nodeIndex >= 0 or b.frame.focusItems[index].nodeIndex < 0:
        b.frame.focusItems[index].nodeIndex = nodeIndex
      b.frame.focusItems[index].scopeId = scopeId
      b.frame.focusItems[index].flags = flags
      b.frame.focusItems[index].tabOrder = tabOrder
      return b
  b.frame.focusItems.add UiFocusItem(
    nodeId: nodeId,
    nodeIndex: nodeIndex,
    scopeId: scopeId,
    flags: flags,
    tabOrder: tabOrder,
  )
  b

proc focusable*(b: var UiBuilder, flags: UiFocusFlags = {FocusTabStop},
  tabOrder = 0): var UiBuilder {.discardable.} =
  ## Register the current node for keyboard focus in deterministic build order.
  if b.stack.len > 0:
    discard b.registerFocusItem(
      b.currentNode.id,
      b.stack[^1],
      (if b.focusScopeStack.len > 0: b.focusScopeStack[^1] else: noneNodeId()),
      flags,
      tabOrder)
  b

proc focusNavigationTarget*(b: var UiBuilder, direction: UiNavigationDirection,
    target: UiNodeId) =
  ## Set an explicit directional edge on the current node's focus declaration.
  for index in countdown(b.frame.focusItems.high, 0):
    if b.frame.focusItems[index].nodeId == b.currentNode.id:
      b.frame.focusItems[index].navigationTargets[direction] = target
      return

proc focusNavigationTarget*(b: var UiBuilder, source: UiNodeId,
    direction: UiNavigationDirection, target: UiNodeId) =
  ## Set an explicit directional edge after both custom-widget IDs are known.
  for index in countdown(b.frame.focusItems.high, 0):
    if b.frame.focusItems[index].nodeId == source:
      b.frame.focusItems[index].navigationTargets[direction] = target
      return

proc shiftFocusNavigationTarget*(b: var UiBuilder, source: UiNodeId,
    direction: UiNavigationDirection, target: UiNodeId) =
  ## Set a Shift-modified directional edge after both focus IDs are known.
  for index in countdown(b.frame.focusItems.high, 0):
    if b.frame.focusItems[index].nodeId == source:
      b.frame.focusItems[index].shiftNavigationTargets[direction] = target
      return

proc requestFocus*(b: var UiBuilder) =
  ## Focus the current node and remember its route through active focus scopes.
  b.focusedNode = b.currentNode.id
  var childId = b.currentNode.id
  for index in countdown(b.focusScopeStack.high, 0):
    let scopeId = b.focusScopeStack[index]
    let storage = b.nodeStorage.mgetOrPut(scopeId.uint64, UiNodeStorage()).addr
    storage.rememberedFocusChild = childId
    storage.lastAccess = b.frameCtx.input.frameIndex
    childId = scopeId

proc requestFocus*(b: var UiBuilder, nodeId: UiNodeId): bool =
  ## Focus a registered item by ID and remember its logical scope route.
  for item in b.frame.focusItems:
    if item.nodeId != nodeId or FocusDisabled in item.flags:
      continue
    b.focusedNode = item.nodeId
    var childId = item.nodeId
    var scopeId = item.scopeId
    while scopeId != noneNodeId():
      let storage = b.nodeStorage.mgetOrPut(scopeId.uint64, UiNodeStorage()).addr
      storage.rememberedFocusChild = childId
      storage.lastAccess = b.frameCtx.input.frameIndex
      childId = scopeId
      var parentScopeId = noneNodeId()
      for scope in b.frame.focusScopes:
        if scope.nodeId == scopeId:
          parentScopeId = scope.parentScopeId
          break
      scopeId = parentScopeId
    return true
  false

proc enqueueSemanticRequest*(b: var UiBuilder, request: UiSemanticRequest) =
  ## UI-thread-only. Requests expire after the next actual build.
  when not defined(nuiNoSemantics):
    if request.target == noneNodeId():
      echo "Nuigi accessibility: rejected empty target"
      return
    b.pendingSemanticRequests.add request

proc semanticActions*(b: var UiBuilder, actions: UiSemanticActions): var UiBuilder {.discardable.} =
  when not defined(nuiNoSemantics):
    let sem = b.ensureNodeSemantics(b.currentNode).addr
    sem.actions.incl actions
  b

proc semanticActionAllowed*(b: UiBuilder, index: int, action: UiSemanticAction): bool =
  when defined(nuiNoSemantics):
    return false
  else:
    if index < 0 or index >= b.frame.nodes.len:
      return false
    if b.frame.duplicateNodeIds.hasKey(uint64(b.frame.nodes[index].id)):
      return false
    var current = index
    while current >= 0:
      if VirtualTree in b.frame.nodes[current].flags:
        return false
      let sem = b.nodeSemantics(current)
      if sem != nil:
        if SemanticDisabled in sem.states or SemanticHideSubtree in sem.states:
          return false
        if action != SemanticFocus and SemanticReadOnly in sem.states:
          return false
      current = int(b.frame.nodes[current].parent)
    for item in b.frame.focusItems:
      if item.nodeIndex == index and FocusDisabled in item.flags:
        return false
    true

proc takeSemanticRequest*(b: var UiBuilder, nodeId: UiNodeId,
    supported: UiSemanticActions, request: var UiSemanticRequest): bool =
  when not defined(nuiNoSemantics):
    let index = b.nodeIndex(nodeId)
    if index < 0:
      return false
    let sem = b.ensureNodeSemantics(b.frame.nodes[index].addr).addr
    sem.actions.incl supported
    for i in 0 ..< b.semanticRequests.len:
      if b.semanticRequestConsumed[i] or b.semanticRequests[i].target != nodeId:
        continue
      if b.semanticRequests[i].action notin supported:
        continue
      b.semanticRequestConsumed[i] = true
      if not b.semanticActionAllowed(index, b.semanticRequests[i].action):
        echo "Nuigi accessibility: rejected unavailable control"
        continue
      request = b.semanticRequests[i]
      return true
  false

proc semanticActivateCount*(b: var UiBuilder, nodeId: UiNodeId): int =
  result = 0
  var request = default(UiSemanticRequest)
  while b.takeSemanticRequest(nodeId, {SemanticActivate}, request):
    inc result
  if result > 0:
    b.anythingAnimating = true

proc applySemanticExpanded*(b: var UiBuilder, nodeId: UiNodeId, expanded: var bool,
    activate = false): bool =
  result = false
  var request = default(UiSemanticRequest)
  let supported = if activate: {SemanticActivate, SemanticExpand, SemanticCollapse}
    else: {SemanticExpand, SemanticCollapse}
  while b.takeSemanticRequest(nodeId, supported, request):
    let newValue = if request.action == SemanticActivate: not expanded
      else: request.action == SemanticExpand
    if expanded != newValue:
      expanded = newValue
      result = true
  when not defined(nuiNoSemantics):
    let index = b.nodeIndex(nodeId)
    if index >= 0:
      let sem = b.ensureNodeSemantics(b.frame.nodes[index].addr).addr
      sem.states.excl {SemanticExpanded, SemanticCollapsed}
      sem.states.incl (if expanded: SemanticExpanded else: SemanticCollapsed)
  if result:
    b.anythingAnimating = true

proc applySemanticNumeric*(b: var UiBuilder, nodeId: UiNodeId,
    value: var float32, minValue, maxValue: float32): bool =
  result = false
  var request = default(UiSemanticRequest)
  while b.takeSemanticRequest(nodeId, {SemanticSetNumericValue}, request):
    if request.numericValue != request.numericValue or
        request.numericValue == Inf or request.numericValue == -Inf:
      echo "Nuigi accessibility: rejected non-finite numeric value"
      continue
    let newValue = clamp(request.numericValue, minValue.float64, maxValue.float64).float32
    if newValue == Inf.float32 or newValue == -Inf.float32:
      echo "Nuigi accessibility: numeric value exceeds float32 range"
      continue
    if newValue != value:
      value = newValue
      result = true
  when not defined(nuiNoSemantics):
    let index = b.nodeIndex(nodeId)
    if index >= 0:
      b.ensureNodeSemantics(b.frame.nodes[index].addr).numericValue = value
  if result:
    b.anythingAnimating = true

proc finishSemanticRequests(b: var UiBuilder) =
  for i in 0 ..< b.semanticRequests.len:
    if not b.semanticRequestConsumed[i] and b.semanticRequests[i].action == SemanticFocus:
      let index = b.nodeIndex(b.semanticRequests[i].target)
      if b.semanticActionAllowed(index, SemanticFocus):
        for itemIndex in 0 ..< b.frame.focusItems.len:
          let item = b.frame.focusItems[itemIndex]
          if item.nodeIndex == index and b.requestFocus(item.nodeId):
            b.semanticRequestConsumed[i] = true
            b.anythingAnimating = true
            break
    if not b.semanticRequestConsumed[i]:
      echo "Nuigi accessibility: expired unsupported or stale request"
  b.semanticRequests.setLen(0)
  b.semanticRequestConsumed.setLen(0)

proc isFocusWithin*(b: UiBuilder, scopeId: UiNodeId): bool =
  ## Whether keyboard focus is on this scope or on its remembered descendant path.
  if scopeId == noneNodeId():
    return false
  var childId = scopeId
  var remaining = b.nodeStorage.len + 1
  while remaining > 0:
    if childId == b.focusedNode:
      return true
    if not b.nodeStorage.hasKey(childId.uint64):
      return false
    childId = b.nodeStorage.getOrQuit(childId.uint64).rememberedFocusChild
    if childId == noneNodeId():
      return false
    dec remaining
  false

proc isFocusWithin*(b: UiBuilder): bool {.inline.} =
  ## Whether keyboard focus is within the current focus scope.
  b.focusScopeStack.len > 0 and b.isFocusWithin(b.focusScopeStack[^1])

proc isFocused*(b: UiBuilder): bool {.inline.} =
  ## Whether the current node owns keyboard focus.
  b.stack.len > 0 and b.focusedNode == b.currentNode.id

proc clearFocus*(b: var UiBuilder) {.inline.} =
  ## Clear keyboard focus.
  b.focusedNode = noneNodeId()

proc enqueueNextFrame*(b: var UiBuilder, action: UiNextFrameAction) =
  ## Run action at the start of the next frame, before pointer and keyboard interaction.
  if action != nil:
    b.nextFrameActions.add action

proc flushNextFrameActions*(b: var UiBuilder) =
  ## Run all queued next-frame actions. Actions enqueued while flushing wait for the next flush.
  let nextFrameActions = b.nextFrameActions
  b.nextFrameActions = @[]
  for action in nextFrameActions:
    action()

proc wasFocusNavigationHandled*(b: UiBuilder): bool {.inline.} =
  ## Whether this frame's directional input followed an explicit focus edge.
  b.focusNavigationHandled

proc wasFocusChangedByKeyboard*(b: UiBuilder): bool {.inline.} =
  ## Whether this frame's keyboard navigation changed the focused node.
  b.focusChangedByKeyboard

proc wasFocusActivated*(b: UiBuilder): bool =
  ## Whether Enter or Space activated the current focused, activatable node.
  if not b.isFocused():
    return false
  for index in countdown(b.frame.focusItems.high, 0):
    let item = b.frame.focusItems[index]
    if item.nodeId == b.currentNode.id:
      return FocusActivatable in item.flags and
        FocusDisabled notin item.flags and
        (KeyEnter in b.frameCtx.input.keysPressed or KeySpace in b.frameCtx.input.keysPressed)
  false

proc restoreFocus*(b: var UiBuilder) =
  ## Restore the leaf remembered by the current focus scope, if one remains alive.
  var childId = b.currentNode.id
  var remaining = b.nodeStorage.len + 1
  while remaining > 0 and b.nodeStorage.hasKey(childId.uint64):
    let remembered = b.nodeStorage.getOrQuit(childId.uint64).rememberedFocusChild
    if remembered == noneNodeId():
      break
    childId = remembered
    dec remaining
  if childId != b.currentNode.id:
    b.focusedNode = childId

proc pickHoveredIndex(b: var UiBuilder, idx: int, ox, oy, mx, my: float32, transformStack: var seq[UiAffine2], inverseStack: var seq[UiAffine2]): int =
  let n = b.frame.nodes[idx].addr
  let absPos = vec2(ox + n.pos.x, oy + n.pos.y)
  let nodeStyle = b.nodeStyle(n)
  let contentOrigin = absPos + vec2(nodeStyle.paddingX, nodeStyle.paddingY)

  if n.transformIndex >= 0:
    let nodeTransform = b.nodeTransform(n)
    let pivot = absPos + vec2(n.size.x * nodeTransform.pivot.x, n.size.y * nodeTransform.pivot.y)
    let nextTransform = applyNodeRenderTransform(
      transformStack[^1],
      pivot,
      nodeTransform.offset,
      nodeTransform.rotation,
      nodeTransform.scale,
    )
    transformStack.add nextTransform
    inverseStack.add nextTransform.inverseAffine2()

  var best = -1
  let localMouse = inverseStack[^1] * vec2(mx, my)
  if localMouse.x >= absPos.x and localMouse.y >= absPos.y and localMouse.x < absPos.x + n.size.x and localMouse.y < absPos.y + n.size.y:
    best = idx

  if best == -1 and MaskChildren in n.flags:
    if n.transformIndex >= 0:
      if transformStack.len > 1:
        discard transformStack.pop()
        discard inverseStack.pop()
    return -1

  if NoHover in n.flags:
    best = -1

  if NoChildHover in n.flags:
    if n.transformIndex >= 0:
      if transformStack.len > 1:
        discard transformStack.pop()
        discard inverseStack.pop()
    return best

  for childIdx in b.children(idx):
    let childHit = b.pickHoveredIndex(childIdx, contentOrigin.x, contentOrigin.y, mx, my, transformStack, inverseStack)
    if childHit >= 0:
      best = childHit

  if n.transformIndex >= 0:
    if transformStack.len > 1:
      discard transformStack.pop()
      discard inverseStack.pop()

  best

proc pickScrolledIndex(b: var UiBuilder, idx: int, ox, oy, mx, my: float32, transformStack: var seq[UiAffine2], inverseStack: var seq[UiAffine2]): int =
  let n = b.frame.nodes[idx].addr
  let absPos = vec2(ox + n.pos.x, oy + n.pos.y)
  let nodeStyle = b.nodeStyle(n)
  let contentOrigin = absPos + vec2(nodeStyle.paddingX, nodeStyle.paddingY)

  if n.transformIndex >= 0:
    let nodeTransform = b.nodeTransform(n)
    let pivot = absPos + vec2(n.size.x * nodeTransform.pivot.x, n.size.y * nodeTransform.pivot.y)
    let nextTransform = applyNodeRenderTransform(
      transformStack[^1],
      pivot,
      nodeTransform.offset,
      nodeTransform.rotation,
      nodeTransform.scale,
    )
    transformStack.add nextTransform
    inverseStack.add nextTransform.inverseAffine2()

  var best = -1
  if Scrollable in n.flags:
    let localMouse = inverseStack[^1] * vec2(mx, my)
    if localMouse.x >= absPos.x and localMouse.y >= absPos.y and localMouse.x < absPos.x + n.size.x and localMouse.y < absPos.y + n.size.y:
      best = idx

    if best == -1 and MaskChildren in n.flags:
      if n.transformIndex >= 0:
        if transformStack.len > 1:
          discard transformStack.pop()
          discard inverseStack.pop()
      return -1

  if NoChildHover in n.flags:
    if n.transformIndex >= 0:
      if transformStack.len > 1:
        discard transformStack.pop()
        discard inverseStack.pop()
    return best

  for childIdx in b.children(idx):
    let childHit = b.pickScrolledIndex(childIdx, contentOrigin.x, contentOrigin.y, mx, my, transformStack, inverseStack)
    if childHit >= 0:
      best = childHit

  if n.transformIndex >= 0:
    if transformStack.len > 1:
      discard transformStack.pop()
      discard inverseStack.pop()

  best

proc computeFrameInteraction(b: var UiBuilder, input: UiInputSnapshot) =
  if b.frame.nodes.len == 0:
    return

  var pickTransformStack: seq[UiAffine2] = @[identityAffine2()]
  var pickInverseStack: seq[UiAffine2] = @[identityAffine2()]
  let hoverIndex = b.pickHoveredIndex(0, 0, 0, input.mouse.x, input.mouse.y, pickTransformStack, pickInverseStack)
  let hover =
    if hoverIndex >= 0 and hoverIndex < b.frame.nodes.len:
      b.frame.nodes[hoverIndex].id
    else:
      noneNodeId()
  pickTransformStack = @[identityAffine2()]
  pickInverseStack = @[identityAffine2()]
  let scrolledIndex = b.pickScrolledIndex(0, 0, 0, input.mouse.x, input.mouse.y, pickTransformStack, pickInverseStack)
  let scrolled =
    if scrolledIndex >= 0 and scrolledIndex < b.frame.nodes.len:
      b.frame.nodes[scrolledIndex].id
    else:
      noneNodeId()

  b.frameOutput.hoveredId = hover
  b.frameOutput.hoveredIndex = hoverIndex

  # Middle-click drag to scroll. When the middle button is pressed while the
  # cursor is over a scrollable node, record the start position; while held, the
  # per-frame offset of the cursor from that start becomes the scroll speed.
  if not b.middleDragActive and MouseMiddle in input.mousePressed and scrolledIndex >= 0:
    b.middleDragActive = true
    b.middleDragScrollStart = input.mouse
    b.middleDragScroll = vec2(0.0'f32, 0.0'f32)
    b.frameOutput.scrolledId = scrolled
    b.frameOutput.scrolledIndex = scrolledIndex

  if b.middleDragActive:
    if MouseMiddle in input.mouseDown:
      let offset = input.mouse - b.middleDragScrollStart
      b.middleDragScroll = offset * 0.5
    elif MouseMiddle in input.mouseReleased:
      b.middleDragActive = false
      b.middleDragScroll = vec2(0.0'f32, 0.0'f32)
    if b.frameOutput.scrolledId == noneNodeId():
      b.frameOutput.scrolledId = b.previousOutput.scrolledId
      b.frameOutput.scrolledIndex = b.currentNodeIndex(b.frameOutput.scrolledId, b.frameOutput.scrolledIndex)
  else:
    b.middleDragScroll = vec2(0.0'f32, 0.0'f32)
    b.frameOutput.scrolledId = scrolled
    b.frameOutput.scrolledIndex = scrolledIndex

  if hover != b.previousOutput.hoveredId:
    if hover != noneNodeId():
      b.frameOutput.hoverBeganId = hover
    else:
      b.frameOutput.hoverBeganId = noneNodeId()

    if b.previousOutput.hoveredId != noneNodeId():
      b.frameOutput.hoverEndedId = b.previousOutput.hoveredId
    else:
      b.frameOutput.hoverEndedId = noneNodeId()
  else:
    b.frameOutput.hoverBeganId = noneNodeId()
    b.frameOutput.hoverEndedId = noneNodeId()

  if MouseLeft in input.mousePressed:
    b.frameOutput.heldId = hover
    b.frameOutput.heldIndex = hoverIndex
    b.frameOutput.pressedId = hover
    b.frameOutput.pressedIndex = hoverIndex
    b.frameOutput.pressedClickCount = input.mouseClickCount
  elif MouseLeft in input.mouseDown:
    b.frameOutput.heldId = b.previousOutput.heldId
    b.frameOutput.heldIndex = b.currentNodeIndex(b.previousOutput.heldId)
    b.frameOutput.pressedClickCount = b.previousOutput.pressedClickCount

  if MouseRight in input.mousePressed:
    b.frameOutput.rightPressedId = hover
    b.frameOutput.rightPressedIndex = hoverIndex
  elif MouseRight in input.mouseDown:
    b.frameOutput.rightPressedId = b.previousOutput.rightPressedId
    b.frameOutput.rightPressedIndex = b.currentNodeIndex(b.previousOutput.rightPressedId)

  # Dragging starts when a node is held down and the mouse moves. The drag id is
  # reported both while the movement happens and on the release frame so callers
  # can distinguish a real drag from a click that happened in the exact same spot.
  if b.frameOutput.heldId != noneNodeId():
    if input.mouseDelta.x != 0.0'f32 or input.mouseDelta.y != 0.0'f32:
      b.frameOutput.draggedId = b.frameOutput.heldId
      b.frameOutput.draggedIndex = b.currentNodeIndex(b.frameOutput.heldId)
    elif b.previousOutput.draggedId != noneNodeId():
      b.frameOutput.draggedId = b.previousOutput.draggedId
      b.frameOutput.draggedIndex = b.currentNodeIndex(b.previousOutput.draggedId)
  elif MouseLeft in input.mouseReleased and b.previousOutput.draggedId != noneNodeId():
    b.frameOutput.draggedId = b.previousOutput.draggedId
    b.frameOutput.draggedIndex = b.currentNodeIndex(b.previousOutput.draggedId)

  let leftReleaseTarget =
    if MouseLeft in input.mousePressed: b.frameOutput.pressedId
    else: b.previousOutput.heldId
  if MouseLeft in input.mouseReleased and
      not (hover == noneNodeId()) and
      hover == leftReleaseTarget:
    b.frameOutput.clickedId = hover
    b.frameOutput.clickedIndex = hoverIndex
    b.frameOutput.clickedClickCount =
      if MouseLeft in input.mousePressed:
        input.mouseClickCount
      else:
        b.previousOutput.pressedClickCount
  else:
    b.frameOutput.clickedId = noneNodeId()
    b.frameOutput.clickedIndex = -1
    b.frameOutput.clickedClickCount = 0

  let rightReleaseTarget =
    if MouseRight in input.mousePressed: b.frameOutput.rightPressedId
    else: b.previousOutput.rightPressedId
  if MouseRight in input.mouseReleased and
      not (hover == noneNodeId()) and
      hover == rightReleaseTarget:
    b.frameOutput.rightClickedId = hover
    b.frameOutput.rightClickedIndex = hoverIndex
  else:
    b.frameOutput.rightClickedId = noneNodeId()
    b.frameOutput.rightClickedIndex = -1

  if MouseLeft in input.mouseReleased and MouseLeft notin input.mouseDown:
    b.frameOutput.heldId = noneNodeId()
    b.frameOutput.heldIndex = -1

proc focusItemAvailable(item: UiFocusItem): bool {.inline.} =
  FocusDisabled notin item.flags

proc focusItemBefore(items: seq[UiFocusItem], left, right: int): bool {.inline.} =
  items[left].tabOrder < items[right].tabOrder or
    (items[left].tabOrder == items[right].tabOrder and left < right)

proc applyFocusedItem(b: var UiBuilder, item: UiFocusItem, frameIndex: uint64) =
  b.focusedNode = item.nodeId
  var childId = item.nodeId
  var scopeId = item.scopeId
  while scopeId != noneNodeId():
    let storage = b.nodeStorage.mgetOrPut(scopeId.uint64, UiNodeStorage()).addr
    storage.rememberedFocusChild = childId
    storage.lastAccess = frameIndex
    childId = scopeId
    var parentScopeId = noneNodeId()
    for scope in b.frame.focusScopes:
      if scope.nodeId == scopeId:
        parentScopeId = scope.parentScopeId
        break
    scopeId = parentScopeId

proc processKeyboardFocus(b: var UiBuilder, input: UiInputSnapshot) =
  if b.frame.focusItems.len == 0:
    return

  var current = -1
  for i in 0 ..< b.frame.focusItems.len:
    if b.frame.focusItems[i].nodeId == b.focusedNode:
      current = i
      break

  if (KeyTab in input.keysPressed or KeyTab in input.keysRepeated) and
      ModControl notin input.modsDown and ModAlt notin input.modsDown and
      ModSuper notin input.modsDown:
    let backwards = ModShift in input.modsDown
    var candidate = -1
    for index, item in b.frame.focusItems:
      if FocusTabStop notin item.flags or not item.focusItemAvailable():
        continue
      let followsCurrent = current < 0 or
        (if backwards: focusItemBefore(b.frame.focusItems, index, current)
        else: focusItemBefore(b.frame.focusItems, current, index))
      if followsCurrent and (candidate < 0 or
          (if backwards: focusItemBefore(b.frame.focusItems, candidate, index)
          else: focusItemBefore(b.frame.focusItems, index, candidate))):
        candidate = index
    if candidate < 0:
      for index, item in b.frame.focusItems:
        if FocusTabStop in item.flags and item.focusItemAvailable() and
            (candidate < 0 or
            (if backwards: focusItemBefore(b.frame.focusItems, candidate, index)
            else: focusItemBefore(b.frame.focusItems, index, candidate))):
          candidate = index
    if candidate >= 0:
      let previousFocusedNode = b.focusedNode
      let focusedItem = b.frame.focusItems[candidate]
      b.applyFocusedItem(focusedItem, input.frameIndex)
      b.focusChangedByKeyboard = b.focusedNode != previousFocusedNode
    return

  if current < 0 or not b.frame.focusItems[current].focusItemAvailable():
    return
  var directionFound = false
  var direction = NavLeft
  for candidateDirection in low(UiNavigationDirection) .. high(UiNavigationDirection):
    if candidateDirection in input.navigationPressed:
      direction = candidateDirection
      directionFound = true
      break
  let itemFlags = b.frame.focusItems[current].flags
  if FocusDirectionalInput in itemFlags:
    return
  if not directionFound and FocusTextInput notin itemFlags:
    if KeyLeft in input.keysPressed or KeyLeft in input.keysRepeated:
      direction = NavLeft; directionFound = true
    elif KeyRight in input.keysPressed or KeyRight in input.keysRepeated:
      direction = NavRight; directionFound = true
    elif KeyUp in input.keysPressed or KeyUp in input.keysRepeated:
      direction = NavUp; directionFound = true
    elif KeyDown in input.keysPressed or KeyDown in input.keysRepeated:
      direction = NavDown; directionFound = true
  if not directionFound:
    return

  var target = noneNodeId()
  if ModShift in input.modsDown:
    target = b.frame.focusItems[current].shiftNavigationTargets[direction]
  if target == noneNodeId():
    target = b.frame.focusItems[current].navigationTargets[direction]
  for focusIndex in 0 ..< b.frame.focusItems.len:
    let item = b.frame.focusItems[focusIndex].addr
    if item.nodeId == target and item[].focusItemAvailable():
      let previousFocusedNode = b.focusedNode
      b.applyFocusedItem(item[], input.frameIndex)
      b.focusNavigationHandled = true
      b.focusChangedByKeyboard = b.focusedNode != previousFocusedNode
      return

proc syncExternalDrag(b: var UiBuilder, input: UiInputSnapshot) =
  ## Mirror an OS drag-and-drop operation into `dragData` so drop targets can
  ## treat it like an in-app drag. In-app drags take precedence.
  if not input.externalDragActive and not input.externalDropped:
    if b.dragData.external:
      b.dragData = DragData(nodeId: noneNodeId())
    return
  if b.dragData.nodeId == noneNodeId():
    b.dragData = DragData(nodeId: externalDragNodeId(), external: true,
      userData: UiExternalDragUserData())
  if not b.dragData.external or not input.externalDropped:
    return
  let userData = b.dragData.userData
  if userData != nil and userData of UiExternalDragUserData:
    let data = UiExternalDragUserData(userData)
    data.files = input.droppedFiles
    data.texts = input.droppedTexts
    data.dropped = true

proc isExternalDrag*(b: UiBuilder): bool =
  ## True while the active drag comes from outside the application.
  b.dragData.nodeId != noneNodeId() and b.dragData.external

proc dragReleased*(b: UiBuilder): bool =
  ## True on the frame the active drag is released (mouse up for in-app drags,
  ## OS drop for external drags).
  if b.dragData.nodeId == noneNodeId():
    return false
  if b.dragData.external:
    return b.frameCtx.input.externalDropped
  return MouseLeft in b.frameCtx.input.mouseReleased

proc eventPath(b: UiBuilder, nodeId: UiNodeId): seq[UiNodeId] =
  ## Target-to-root chain in the (previous) frame; just `[nodeId]` if the node no longer exists.
  result = @[nodeId]
  let index = b.currentNodeIndex(nodeId)
  if index < 0 or index >= b.frame.nodes.len:
    return
  result.setLen(0)
  var cur = index
  var remaining = b.frame.nodes.len
  while cur >= 0 and cur < b.frame.nodes.len and remaining > 0:
    result.add b.frame.nodes[cur].id
    cur = int(b.frame.nodes[cur].parent)
    dec remaining

proc eventBubbles(kind: UiEventKind): bool {.inline.} =
  kind notin {ueHoverBegin, ueHoverEnd}

proc addRoutedEvent(b: var UiBuilder, ev: UiEvent, target: UiNodeId) =
  var routed = ev
  routed.handled = false
  routed.target = target
  routed.path =
    if target == noneNodeId(): @[]
    else: b.eventPath(target)
  b.uiEvents.add routed

proc synthesizedEvents(input: UiInputSnapshot): seq[UiEvent] =
  ## Events for snapshots that only carry aggregate state (hand-built snapshots or
  ## frames without backend events). Order: pointer move/held, button transitions,
  ## key transitions, then text.
  result = @[]
  let heldOnly = input.mouseDown - input.mousePressed
  if input.mouseDelta.x != 0.0'f32 or input.mouseDelta.y != 0.0'f32 or heldOnly != {}:
    result.add UiEvent(kind: ueMouseMove, mouse: input.mouse, delta: input.mouseDelta,
      mods: input.modsDown)
  for button in input.mousePressed:
    result.add UiEvent(kind: ueMouseDown, mouse: input.mouse, button: button,
      clickCount: (if button == MouseLeft: input.mouseClickCount else: 0'u8),
      mods: input.modsDown)
  for button in input.mouseReleased:
    result.add UiEvent(kind: ueMouseUp, mouse: input.mouse, button: button, mods: input.modsDown)
  for key in input.keysPressed:
    result.add UiEvent(kind: ueKeyDown, mouse: input.mouse, key: key, mods: input.modsDown)
  for key in input.keysRepeated:
    result.add UiEvent(kind: ueKeyRepeat, mouse: input.mouse, key: key, mods: input.modsDown)
  for key in input.keysReleased:
    result.add UiEvent(kind: ueKeyUp, mouse: input.mouse, key: key, mods: input.modsDown)
  if input.textInput.len > 0:
    result.add UiEvent(kind: ueText, mouse: input.mouse, text: input.textInput, mods: input.modsDown)

proc resolveEvents(b: var UiBuilder, input: UiInputSnapshot) =
  ## Routes this frame's events against the previous frame's tree, in order:
  ## picks targets and bubbling paths, tracks pointer capture and hover, and
  ## derives click and hover events. Also keeps press/click output correct when
  ## the pointer moved after the click within the same frame.
  b.uiEvents.setLen(0)
  if b.frame.nodes.len == 0:
    return

  var hitX = -1.0e30'f32
  var hitY = -1.0e30'f32
  var hitId = noneNodeId()
  var leftPress, leftClick, rightPress, rightClick = noneNodeId()
  var leftClickCount = 0'u8
  var leftPressCount = 0'u8

  let source = if input.events.len > 0: input.events else: input.synthesizedEvents()
  for src in source:
    case src.kind
    of ueMouseMove, ueMouseDown, ueMouseUp, ueWheel:
      if src.mouse.x != hitX or src.mouse.y != hitY:
        hitX = src.mouse.x
        hitY = src.mouse.y
        var ts = @[identityAffine2()]
        var inv = @[identityAffine2()]
        let idx = b.pickHoveredIndex(0, 0, 0, hitX, hitY, ts, inv)
        hitId = if idx >= 0 and idx < b.frame.nodes.len: b.frame.nodes[idx].id else: noneNodeId()
      if hitId != b.eventHoverId:
        if b.eventHoverId != noneNodeId():
          b.addRoutedEvent(UiEvent(kind: ueHoverEnd, mouse: src.mouse, mods: src.mods), b.eventHoverId)
        if hitId != noneNodeId():
          b.addRoutedEvent(UiEvent(kind: ueHoverBegin, mouse: src.mouse, mods: src.mods), hitId)
        b.eventHoverId = hitId

      case src.kind
      of ueMouseDown:
        b.eventPressedIds[src.button] = hitId
        if src.button == MouseLeft:
          leftPress = hitId
          leftPressCount = src.clickCount
        elif src.button == MouseRight:
          rightPress = hitId
        b.addRoutedEvent(src, hitId)
      of ueMouseUp:
        let pressed = b.eventPressedIds[src.button]
        var release = src
        release.captured = pressed != noneNodeId()
        b.addRoutedEvent(release, if pressed != noneNodeId(): pressed else: hitId)
        if pressed != noneNodeId() and pressed == hitId:
          var click = src
          click.kind = ueClick
          b.addRoutedEvent(click, hitId)
          if src.button == MouseLeft:
            leftClick = hitId
            leftClickCount = if leftPress == hitId: leftPressCount else: src.clickCount
          elif src.button == MouseRight:
            rightClick = hitId
        b.eventPressedIds[src.button] = noneNodeId()
      of ueMouseMove:
        var target = hitId
        var move = src
        for button in UiMouseButton:
          if b.eventPressedIds[button] != noneNodeId():
            target = b.eventPressedIds[button]
            move.captured = true
            break
        b.addRoutedEvent(move, target)
      else:
        b.addRoutedEvent(src, hitId)
    of ueKeyDown, ueKeyRepeat, ueKeyUp, ueText:
      b.addRoutedEvent(src, if b.focusedNode != noneNodeId(): b.focusedNode else: rootNodeId())
    of ueFocusLost:
      for button in UiMouseButton:
        b.eventPressedIds[button] = noneNodeId()
      b.addRoutedEvent(src, if b.focusedNode != noneNodeId(): b.focusedNode else: rootNodeId())
    of ueClick, ueHoverBegin, ueHoverEnd:
      discard # derived kinds are generated above, never taken from the backend

  if leftPress != noneNodeId() and b.frameOutput.pressedId != leftPress:
    b.frameOutput.pressedId = leftPress
    b.frameOutput.pressedIndex = b.currentNodeIndex(leftPress)
    b.frameOutput.pressedClickCount = leftPressCount
  if leftClick != noneNodeId() and b.frameOutput.clickedId != leftClick:
    b.frameOutput.clickedId = leftClick
    b.frameOutput.clickedIndex = b.currentNodeIndex(leftClick)
    b.frameOutput.clickedClickCount = leftClickCount
  if rightPress != noneNodeId() and b.frameOutput.rightPressedId != rightPress:
    b.frameOutput.rightPressedId = rightPress
    b.frameOutput.rightPressedIndex = b.currentNodeIndex(rightPress)
  if rightClick != noneNodeId() and b.frameOutput.rightClickedId != rightClick:
    b.frameOutput.rightClickedId = rightClick
    b.frameOutput.rightClickedIndex = b.currentNodeIndex(rightClick)

proc dispatchEventToNode(b: var UiBuilder, eventIndex: int, nodeId: UiNodeId) =
  if b.uiEvents[eventIndex].handled:
    return
  let entries = b.eventHandlers.getOrDefault(nodeId.uint64, @[])
  for entry in entries:
    if b.uiEvents[eventIndex].kind in entry.kinds and entry.handler != nil:
      if entry.handler(b.uiEvents[eventIndex]):
        b.uiEvents[eventIndex].handled = true
        return

proc dispatchPreBuildEvents(b: var UiBuilder) =
  ## Runs handlers registered during the previous build, bubbling target-to-root.
  if b.eventHandlers.len == 0:
    return
  for i in 0 ..< b.uiEvents.len:
    let count = if b.uiEvents[i].kind.eventBubbles(): b.uiEvents[i].path.len
      else: min(1, b.uiEvents[i].path.len)
    for p in 0 ..< count:
      let nodeId = b.uiEvents[i].path[p]
      b.dispatchEventToNode(i, nodeId)
      if b.uiEvents[i].handled:
        break

proc dispatchEndNodeEvents(b: var UiBuilder, nodeId: UiNodeId) =
  ## `emDuringBuild`: children end before parents, so this yields bubbling order.
  if b.frameCtx.eventMode != emDuringBuild or b.uiEvents.len == 0 or
      not b.eventHandlers.hasKey(nodeId.uint64):
    return
  for i in 0 ..< b.uiEvents.len:
    if b.uiEvents[i].handled or b.uiEvents[i].path.len == 0:
      continue
    var onPath = b.uiEvents[i].path[0] == nodeId
    if not onPath and b.uiEvents[i].kind.eventBubbles():
      onPath = nodeId in b.uiEvents[i].path
    if onPath:
      b.dispatchEventToNode(i, nodeId)

proc onEvent*(b: var UiBuilder, kinds: UiEventKinds, handler: UiEventHandler): var UiBuilder {.discardable.} =
  ## Register an event handler on the current node. Events whose path includes this
  ## node reach it after its descendants (bubbling) unless one of them returned true.
  ## Hover events are not bubbled. Timing depends on `UiFrameContext.eventMode`.
  if handler != nil and b.stack.len > 0:
    b.eventHandlers.mgetOrPut(b.currentNode.id.uint64, @[]).add(
      UiEventHandlerEntry(kinds: kinds, handler: handler))
  b

proc onClick*(b: var UiBuilder, handler: UiEventHandler,
    button: UiMouseButton = MouseLeft): var UiBuilder {.discardable.} =
  ## Handle clicks (press and release on this node or a descendant) of `button`.
  if handler == nil:
    return b
  b.onEvent({ueClick}, proc(ev: var UiEvent): bool {.closure, gcsafe, raises: [].} =
    ev.button == button and handler(ev))

proc onKey*(b: var UiBuilder, key: UiKey, handler: UiEventHandler,
    includeRepeats: bool = false): var UiBuilder {.discardable.} =
  ## Handle key presses while this node, or a descendant of it, has keyboard focus.
  if handler == nil:
    return b
  let kinds = if includeRepeats: {ueKeyDown, ueKeyRepeat} else: {ueKeyDown}
  b.onEvent(kinds, proc(ev: var UiEvent): bool {.closure, gcsafe, raises: [].} =
    ev.key == key and handler(ev))

proc onHover*(b: var UiBuilder, handler: UiEventHandler): var UiBuilder {.discardable.} =
  ## Handle `ueHoverBegin` / `ueHoverEnd` for exactly this node (no bubbling).
  b.onEvent({ueHoverBegin, ueHoverEnd}, handler)

proc onWheel*(b: var UiBuilder, handler: UiEventHandler): var UiBuilder {.discardable.} =
  ## Handle scroll wheel events over this node or a descendant.
  b.onEvent({ueWheel}, handler)

iterator frameEvents*(b: UiBuilder): UiEvent =
  ## All routed events of this frame in order, including handled ones.
  for i in 0 ..< b.uiEvents.len:
    yield b.uiEvents[i]

proc pollEvent*(b: var UiBuilder, kinds: UiEventKinds, ev: var UiEvent): bool =
  ## During the build: take the next unhandled event of `kinds` whose path includes
  ## the current node, mark it handled, and return a copy in `ev`.
  if b.stack.len == 0:
    return false
  let nodeId = b.currentNode.id
  for i in 0 ..< b.uiEvents.len:
    if b.uiEvents[i].handled or b.uiEvents[i].kind notin kinds or b.uiEvents[i].path.len == 0:
      continue
    var onPath = b.uiEvents[i].path[0] == nodeId
    if not onPath and b.uiEvents[i].kind.eventBubbles():
      onPath = nodeId in b.uiEvents[i].path
    if onPath:
      b.uiEvents[i].handled = true
      ev = b.uiEvents[i]
      return true
  false

proc beginUiFrame*(b: var UiBuilder, ctx: UiFrameContext): var UiBuilder {.discardable.} =
  ## Start a new UI frame. Computes interactions from previous frame, resets frame state, and creates the root node.
  prof("beginUiFrame")
  b.flushNextFrameActions()
  b.semanticRequests = move(b.pendingSemanticRequests)
  b.pendingSemanticRequests = @[]
  b.semanticRequestConsumed = newSeq[bool](b.semanticRequests.len)
  b.computeFrameInteraction(ctx.input)
  b.focusNavigationHandled = false
  b.focusChangedByKeyboard = false
  b.textInputRequest = default(UiTextInputRequest)
  b.processKeyboardFocus(ctx.input)
  b.dragData.canDrop = false
  b.externalDropConsumed = false
  b.syncExternalDrag(ctx.input)
  b.resolveEvents(ctx.input)
  if ctx.eventMode == emPreBuild:
    b.dispatchPreBuildEvents()
  b.eventHandlers.clear()

  for i in 0 ..< b.animations.len:
    inc b.animations[i].unchangedFrames

  swap(b.previousOutput, b.frameOutput)
  swap(b.previousFrame, b.frame)

  b.frameCtx = ctx
  b.anyHoverChangeWanted = false
  if b.frameCtx.animationTick < 0.0'f32:
    b.frameCtx.animationTick = 0.0'f32
  b.frameOutput.clearFrameOutput()
  b.frame.arena[].restoreCheckpoint(b.frame.arenaCheckpoint)
  b.eventTraces.clear()
  b.frame.nodes.setLen(0)
  b.frame.nodeIdToIndex.clear()
  b.frame.duplicateNodeIds.clear()
  b.frame.texts.setLen(0)
  b.frame.styles.setLen(0)
  if b.themeStyles.len >= int(UiStyleIndexDefault):
    b.defaultStyle = b.themeStyles[int(UiStyleIndexDefault) - 1]
  for style in b.themeStyles:
    b.frame.styles.add style
  if b.themeTextStyles.len >= int(UiStyleIndexDefaultText):
    b.defaultText = b.themeTextStyles[int(UiStyleIndexDefaultText) - 1]
  for text in b.themeTextStyles:
    b.frame.texts.add text
  b.frame.gaps.setLen(0)
  b.frame.anchors.setLen(0)
  b.frame.transforms.setLen(0)
  b.frame.customCommands.setLen(0)
  b.frame.customLayouts.setLen(0)
  b.frame.semantics.setLen(0)
  b.frame.focusItems.setLen(0)
  b.frame.focusScopes.setLen(0)
  b.deferredNodes.setLen(0)
  b.stack.setLen(0)
  b.nodeIdStack.setLen(0)
  b.idScopeStack.setLen(0)
  b.autoChildCounter.setLen(0)
  b.configuringAnimationStack.setLen(0)
  b.animationTriggerStack.setLen(0)
  b.anythingAnimating = false

  let rootId = rootNodeId()

  # Root is always created at frame start so layout can rely on viewport size immediately.
  b.frame.nodes.add UiNode(
    id: rootId,
    flags: {SizeXKnown, SizeYKnown},
    pos: vec2(0.0'f32, 0.0'f32),
    size: vec2(max(0.0'f32, ctx.viewportSize.x), max(0.0'f32, ctx.viewportSize.y)),
    minSize: vec2(0.0'f32, 0.0'f32),
    maxSize: vec2(1.0e9'f32, 1.0e9'f32),
    cursor: vec2(0.0'f32, 0.0'f32),
    contentExtent: vec2(0.0'f32, 0.0'f32),
    lastChild: -1,
    nextSibling: -1,
    parent: -1,
    renderParent: -1,
    renderChildLast: -1,
    renderSibling: -1,
  )
  b.currentNode = b.frame.nodes[^1].addr
  b.currentParent = nil
  b.autoChildCounter.add 0'u32
  b.configuringAnimationStack.add false
  b.animationTriggerStack.add true
  b.stack.add 0
  b.nodeIdStack.add rootId
  discard b.deferPostProcess()
  b

proc beginUiFrame*(b: var UiBuilder, viewportW, viewportH: float32,
  input: UiInputSnapshot = default(UiInputSnapshot), animationTick = 1.0'f32 / 60.0'f32): var UiBuilder {.discardable.} =
  ## Convenience overload: start a new UI frame with explicit viewport dimensions and input.
  let ctx = UiFrameContext(
    viewportSize: vec2(viewportW, viewportH),
    animationTick: animationTick,
    input: input,
    time: b.frameCtx.time + animationTick,
  )
  discard b.beginUiFrame(ctx)
  b

proc beginNodeWithId*(b: var UiBuilder, nodeId: UiNodeId): var UiBuilder {.discardable.} =
  ## Begin a new node with an explicit ID. Links it as a child of the current node.
  let parentIndex = if b.stack.len > 0: b.stack[^1] else: -1
  let nodeIndex = b.frame.nodes.len
  let inheritedLayoutIndex =
    if parentIndex >= 0 and parentIndex < b.frame.nodes.len:
      b.frame.nodes[parentIndex].layerIndex
    else:
      -1'i32

  if b.frame.nodeIdToIndex.hasKey(nodeIdValue(nodeId)):
    b.frame.duplicateNodeIds.mgetOrPut(nodeIdValue(nodeId), @[]).add [nodeIndex, b.frame.nodeIdToIndex.getOrQuit(nodeIdValue(nodeId))]

  when defined(nuiDebug):
    b.frame.nodeIdToIndex[nodeIdValue(nodeId)] = nodeIndex

  b.frame.nodes.add UiNode(
    id: nodeId,
    maxSize: vec2(1.0e9'f32, 1.0e9'f32),
    lastChild: -1,
    nextSibling: -1,
    renderParent: -1,
    renderChildLast: -1,
    renderSibling: -1,
    parent: parentIndex.int32,
    layerIndex: inheritedLayoutIndex,
  )
  b.currentNode = b.frame.nodes[^1].addr

  if parentIndex >= 0:
    let parent = b.frame.nodes[parentIndex].addr
    b.currentParent = parent
    if parent.lastChild < 0:
      parent.lastChild = nodeIndex.int32
      b.currentNode.nextSibling = nodeIndex.int32
    else:
      let tail = int(parent.lastChild)
      let head = int(b.frame.nodes[tail].nextSibling)
      b.currentNode.nextSibling = head.int32
      b.frame.nodes[tail].nextSibling = nodeIndex.int32
      parent.lastChild = nodeIndex.int32
    b.currentNode.pos = parent.cursor

  b.autoChildCounter.add 0'u32
  b.configuringAnimationStack.add false
  b.animationTriggerStack.add true
  b.stack.add nodeIndex
  b.nodeIdStack.add nodeId
  b.traceEvent(nodeId, "beginNode")
  b

proc beginNodeWithKeyHash(b: var UiBuilder, explicitKeyHash: uint64): var UiBuilder {.discardable.} =
  let parentIndex = if b.stack.len > 0: b.stack[^1] else: -1
  let nodeId = b.computeChildNodeId(parentIndex, explicitKeyHash)
  b.beginNodeWithId(nodeId)

proc beginNode*(b: var UiBuilder): var UiBuilder {.discardable.} =
  ## Begin a new node with an auto-generated ID.
  b.beginNodeWithKeyHash(0'u64)

proc beginNodeId*(b: var UiBuilder, key: uint64): var UiBuilder {.discardable.} =
  ## Begin a new node with a deterministic ID derived from the given uint64 key.
  b.beginNodeWithKeyHash(hashUint64(key))

proc beginNodeId*(b: var UiBuilder, key: string): var UiBuilder {.discardable.} =
  ## Begin a new node with a deterministic ID derived from the given string key.
  discard b.beginNodeWithKeyHash(hashChars(key))
  when defined(nuiDebug):
    b.currentNode.debugName = key
  b

proc debugName*(b: var UiBuilder, key: string) =
  when defined(nuiDebug):
    b.currentNode.debugName = key

proc endNode*(b: var UiBuilder): var UiBuilder {.discardable.} =
  ## End the current node. Finalizes its size, updates parent layout, and pops the stack.
  if b.stack.len > 0:
    b.traceEvent(b.currentNode.id, "endNode")
    let idx = b.stack[^1]
    b.updateNodeFit(b.currentNode)
    b.clampNodeSize(b.currentNode)
    b.updateParentAfterChildEnd(b.currentNode)
    b.traceUiNode("endNode", idx)
    b.dispatchEndNodeEvents(b.currentNode.id)

    if NodeStorageParent in b.currentNode.flags:
      assert b.storageParentStack.len > 0
      assert b.storageParentStack[^1] == b.currentNode.id

      discard b.storageParentStack.pop()

    if NodeFocusScope in b.currentNode.flags:
      assert b.focusScopeStack.len > 0
      assert b.focusScopeStack[^1] == b.currentNode.id
      discard b.focusScopeStack.pop()

    b.lastNode = b.currentNode
    b.lastNodeIndex = idx

    discard b.stack.pop()
    if b.stack.len > 0:
      b.currentNode = b.frame.nodes[b.stack[^1]].addr
      if b.stack.len > 1:
        b.currentParent = b.frame.nodes[b.stack[^2]].addr
      else:
        b.currentParent = nil
    else:
      b.currentNode = cast[ptr UiNode](b.sentinelNode)
      b.currentParent = nil

    discard b.nodeIdStack.pop()
  b

proc flushDeferredNodes*(b: var UiBuilder) =
  ## Execute all deferred build procs. Each proc adds children to its designated parent node.
  prof("flushDeferredNodes")
  # Process deferred node builds; each callback uses the parent stack to add children.
  # New deferred entries added inside callbacks are picked up by the while loop.
  let storageParentStack = b.storageParentStack
  let focusScopeStack = b.focusScopeStack

  var deferredIdx = 0
  while deferredIdx < b.deferredNodes.len:
    let deferred = b.deferredNodes[deferredIdx]
    inc deferredIdx
    if deferred.buildProc != nil and deferred.nodeIdx >= 0 and deferred.nodeIdx < b.frame.nodes.len:
      let prevStackLen = b.stack.len
      let prevNodeIdStackLen = b.nodeIdStack.len
      b.stack.add deferred.nodeIdx
      b.nodeIdStack.add b.frame.nodes[deferred.nodeIdx].id
      b.storageParentStack = deferred.storageParentStack
      b.focusScopeStack = deferred.focusScopeStack
      b.currentNode = b.frame.nodes[deferred.nodeIdx].addr
      if b.currentNode.parent >= 0:
        b.currentParent = b.frame.nodes[b.currentNode.parent].addr
      else:
        b.currentParent = nil
      deferred.buildProc(b, deferred.nodeIdx, deferred.userData)
      while b.stack.len > prevStackLen:
        discard b.stack.pop()
      while b.nodeIdStack.len > prevNodeIdStackLen:
        discard b.nodeIdStack.pop()
      discard b.postProcessChildren(deferred.nodeIdx)

  if b.stack.len > 0:
    b.currentNode = b.frame.nodes[b.stack[^1]].addr
    if b.currentNode.parent >= 0:
      b.currentParent = b.frame.nodes[b.currentNode.parent].addr
    else:
      b.currentParent = nil
  else:
    b.currentNode = cast[ptr UiNode](b.sentinelNode)
    b.currentParent = nil

  b.storageParentStack = storageParentStack
  b.focusScopeStack = focusScopeStack
  b.deferredNodes.setLen(0)

proc addVirtualTree*(b: var UiBuilder, parent: UiNodeId, nodes: seq[UiNode]): var UiBuilder {.discardable.} =
  ## Buffer a subtree (or forest) of `UiNode`s to be inserted under `parent` at `endUiFrame`.
  b.virtualNodes.add UiVirtualTree(parent: parent, nodes: nodes)
  b

proc addVirtualTree*(b: var UiBuilder, parent: UiNodeId, nodes: seq[UiNode], animations: seq[UiFieldAnimation]): var UiBuilder {.discardable.} =
  ## Buffer a subtree (or forest) of `UiNode`s to be inserted under `parent` at
  ## `endUiFrame`, carrying the given per-field `animations`.
  b.virtualNodes.add UiVirtualTree(parent: parent, nodes: nodes, animations: animations)
  b

proc setAnimatedFieldValue(b: var UiBuilder, node: var UiNode, fieldOffset: UiNodeFloatField, value: float32) {.inline.}

proc syncVirtualTreeFromFrame*(b: var UiBuilder, v: var UiVirtualTree, frameNodeIdx: int, baseStyle, baseGap, baseAnchor, baseTransform: int) {.inline.}

proc insertVirtualTrees*(b: var UiBuilder) =
  ## Splice every buffered virtual node into the actual tree under its parent.
  prof("insertVirtualTrees")
  if b.virtualNodes.len == 0:
    return

  var finishedIndices: seq[int] = @[]
  for vi in 0 ..< b.virtualNodes.len:
    if b.virtualNodes[vi].nodes.len == 0:
      continue
    var v = move(b.virtualNodes[vi])

    let parentIdx = b.nodeIndex(v.parent)
    let parentIndex = if parentIdx >= 0: parentIdx else: 0

    # Capture the base indices for each side array, then append this virtual node's
    # sub-data. Node indices are 1-based, so a value `t` maps to frame slot
    # `base + t` (i.e. `base + t - 1` in the 0-based array).
    let baseText = b.frame.texts.len
    let baseStyle = b.frame.styles.len
    let baseGap = b.frame.gaps.len
    let baseAnchor = b.frame.anchors.len
    let baseTransform = b.frame.transforms.len
    let baseCommands = b.frame.customCommands.len
    let baseLayouts = b.frame.customLayouts.len
    let baseSemantics = b.frame.semantics.len

    b.frame.texts.add v.texts
    b.frame.styles.add v.styles
    b.frame.gaps.add v.gaps
    b.frame.anchors.add v.anchors
    b.frame.transforms.add v.transforms
    b.frame.customCommands.add v.customCommands
    b.frame.customLayouts.add v.customLayouts
    b.frame.semantics.add v.semantics

    let offset = b.frame.nodes.len
    let startIdx = offset
    let endIdx = offset + v.nodes.len - 1

    # Append the virtual node list, remapping intra-subtree structural links by the
    # append offset so the subtree's own parent/child/sibling chain stays consistent,
    # and remapping the 1-based side-array indices into the frame's arrays.
    for n in v.nodes:
      var m = n
      if m.parent >= 0:
        m.parent += offset.int32
      if m.lastChild >= 0:
        m.lastChild += offset.int32
      if m.nextSibling >= 0:
        m.nextSibling += offset.int32
      if m.renderParent >= 0:
        m.renderParent += offset.int32
      if m.renderChildLast >= 0:
        m.renderChildLast += offset.int32
      if m.renderSibling >= 0:
        m.renderSibling += offset.int32
      if m.textIndex != 0'u16:
        m.textIndex = uint16(baseText + int(m.textIndex))
      if m.styleIndex != 0'u16:
        m.styleIndex = uint16(baseStyle + int(m.styleIndex))
      if m.gapIndex != 0'u16:
        m.gapIndex = uint16(baseGap + int(m.gapIndex))
      if m.anchorIndex != 0'u16:
        m.anchorIndex = uint16(baseAnchor + int(m.anchorIndex))
      if m.transformIndex != 0'u16:
        m.transformIndex = uint16(baseTransform + int(m.transformIndex))
      if m.commandsIndex != 0'u16:
        m.commandsIndex = uint16(baseCommands + int(m.commandsIndex))
      if m.customLayoutIndex != 0'u16:
        m.customLayoutIndex = uint16(baseLayouts + int(m.customLayoutIndex))
      if m.customChildLayoutIndex != 0'u16:
        m.customChildLayoutIndex = uint16(baseLayouts + int(m.customChildLayoutIndex))
      if m.semanticsIndex != 0'u16:
        m.semanticsIndex = uint16(baseSemantics + int(m.semanticsIndex))
      b.frame.nodes.add m

    # A node whose (remapped) parent falls outside the appended range is a forest
    # root and is linked into the real parent as a new child.
    for i in startIdx .. endIdx:
      let p = b.frame.nodes[i].parent
      if p < startIdx or p > endIdx:
        b.frame.nodes[i].parent = parentIndex.int32
        let parent = b.frame.nodes[parentIndex].addr
        if parent.lastChild < 0:
          parent.lastChild = i.int32
          b.frame.nodes[i].nextSibling = i.int32
        else:
          let tail = int(parent.lastChild)
          let head = int(b.frame.nodes[tail].nextSibling)
          b.frame.nodes[i].nextSibling = head.int32
          b.frame.nodes[tail].nextSibling = i.int32
          parent.lastChild = i.int32

    # Register the new nodes in the id->index table for interaction lookups.
    for i in startIdx .. endIdx:
      let id = b.frame.nodes[i].id
      if id != noneNodeId():
        b.frame.nodeIdToIndex[nodeIdValue(id)] = i

    # Advance and apply any per-field animations on the now-inserted root node, then
    # write the resulting float fields and side-array data back into the stored
    # virtual node so it carries the updated values into the next frame.
    if v.animations.len > 0:
      let animationTick = max(0.0'f32, b.frameCtx.animationTick)
      let animationSpeedScale = max(0.0'f32, b.animationSpeed)
      for a in v.animations.mitems:
        let blend = clamp(a.speed * animationSpeedScale * animationTick, 0.0'f32, 1.0'f32)
        a.currentValue = a.currentValue + (a.targetValue - a.currentValue) * blend
        if abs(a.targetValue - a.currentValue) <= 0.001'f32:
          a.currentValue = a.targetValue
        var animatedNode = b.frame.nodes[startIdx]
        setAnimatedFieldValue(b, animatedNode, a.fieldOffset, a.currentValue)
        b.frame.nodes[startIdx] = animatedNode
      syncVirtualTreeFromFrame(b, v, startIdx, baseStyle, baseGap, baseAnchor, baseTransform)
      var allFinished = true
      for a in v.animations:
        if a.currentValue != a.targetValue:
          allFinished = false
          break
      if allFinished:
        finishedIndices.add(vi)
    b.virtualNodes[vi] = move(v)

  # Drop virtual nodes whose animations have all reached their target; their last
  # inserted frame node remains, but they are no longer re-spliced on future frames.
  # Removal runs afterwards (separate loop), highest index first so earlier indices
  # stay valid, and does not allocate a copy of the whole virtual-node list.
  if finishedIndices.len > 0:
    for di in countdown(finishedIndices.high, 0):
      let idx = finishedIndices[di]
      b.retiredVirtualNodes.add move(b.virtualNodes[idx])
      for k in idx ..< b.virtualNodes.len - 1:
        b.virtualNodes[k] = move(b.virtualNodes[k + 1])
      b.virtualNodes.setLen(b.virtualNodes.len - 1)

proc extractVirtualTree*(frame: var UiFrame, nodeIdx: int): UiVirtualTree =
  ## Inverse of `insertVirtualTrees`: extract the subtree rooted at `nodeIdx` (all
  ## descendants plus their referenced side-array data) from `frame` into a
  ## self-contained `UiVirtualTree`. Structural links are rebased to the local node
  ## list (any link leaving the subtree becomes -1), and `parent` is set to the
  ## original parent's id so re-insertion restores the node's original placement.
  result = UiVirtualTree()
  if nodeIdx < 0 or nodeIdx >= frame.nodes.len:
    return result

  let origParent = frame.nodes[nodeIdx].parent
  if origParent >= 0 and origParent < frame.nodes.len:
    result.parent = frame.nodes[origParent].id

  # Map original frame index -> local index in result.nodes.
  var indexMap = initTable[int, int]()
  var worklist = @[nodeIdx]
  while worklist.len > 0:
    let origIdx = worklist.pop()
    if indexMap.hasKey(origIdx):
      continue
    let localIdx = result.nodes.len
    indexMap[origIdx] = localIdx
    result.nodes.add frame.nodes[origIdx]
    result.nodes[^1].flags.incl VirtualTree
    result.nodes[^1].flags.excl VirtualizeNode
    let n = frame.nodes[origIdx]
    if n.lastChild >= 0:
      var child = int(frame.nodes[int(n.lastChild)].nextSibling)
      let tail = int(n.lastChild)
      while true:
        worklist.add child
        if child == tail:
          break
        child = int(frame.nodes[child].nextSibling)

  # Rebase structural links into the local list; links outside the subtree -> -1.
  for i in 0 ..< result.nodes.len:
    var n = addr result.nodes[i]
    n.parent = indexMap.getOrDefault(int(n.parent), -1).int32
    n.lastChild = indexMap.getOrDefault(int(n.lastChild), -1).int32
    n.nextSibling = indexMap.getOrDefault(int(n.nextSibling), -1).int32
    n.renderParent = indexMap.getOrDefault(int(n.renderParent), -1).int32
    n.renderChildLast = indexMap.getOrDefault(int(n.renderChildLast), -1).int32
    n.renderSibling = indexMap.getOrDefault(int(n.renderSibling), -1).int32

  # Gather referenced side-array data (deduplicated by original slot) and remap the
  # nodes' 1-based indices into the local side arrays.
  var
    textMap = initTable[int, int]()
    styleMap = initTable[int, int]()
    gapMap = initTable[int, int]()
    anchorMap = initTable[int, int]()
    transformMap = initTable[int, int]()
    commandMap = initTable[int, int]()
    layoutMap = initTable[int, int]()
    semanticsMap = initTable[int, int]()
    commandRanges: seq[tuple[start, count: int]] = @[]
  for i in 0 ..< result.nodes.len:
    var n = addr result.nodes[i]
    if n.textIndex != 0'u16:
      let slot = int(n.textIndex) - 1
      if not textMap.hasKey(slot):
        textMap[slot] = result.texts.len
        if slot < frame.texts.len:
          result.texts.add frame.texts[slot]
        else:
          result.texts.add UiNodeText()
      n.textIndex = uint16(textMap.getOrQuit(slot) + 1)
    if n.styleIndex != 0'u16:
      let slot = int(n.styleIndex) - 1
      if not styleMap.hasKey(slot):
        styleMap[slot] = result.styles.len
        if slot < frame.styles.len:
          result.styles.add frame.styles[slot]
        else:
          result.styles.add UiStyle()
      n.styleIndex = uint16(styleMap.getOrQuit(slot) + 1)
    if n.gapIndex != 0'u16:
      let slot = int(n.gapIndex) - 1
      if not gapMap.hasKey(slot):
        gapMap[slot] = result.gaps.len
        if slot < frame.gaps.len:
          result.gaps.add frame.gaps[slot]
        else:
          result.gaps.add 0.0'f32
      n.gapIndex = uint16(gapMap.getOrQuit(slot) + 1)
    if n.anchorIndex != 0'u16:
      let slot = int(n.anchorIndex) - 1
      if not anchorMap.hasKey(slot):
        anchorMap[slot] = result.anchors.len
        if slot < frame.anchors.len:
          result.anchors.add frame.anchors[slot]
        else:
          result.anchors.add UiNodeAnchor()
      n.anchorIndex = uint16(anchorMap.getOrQuit(slot) + 1)
    if n.transformIndex != 0'u16:
      let slot = int(n.transformIndex) - 1
      if not transformMap.hasKey(slot):
        transformMap[slot] = result.transforms.len
        if slot < frame.transforms.len:
          result.transforms.add frame.transforms[slot]
        else:
          result.transforms.add UiNodeTransform(scale: vec2(1.0'f32, 1.0'f32), pivot: vec2(0.5'f32, 0.5'f32))
      n.transformIndex = uint16(transformMap.getOrQuit(slot) + 1)
    if n.commandsIndex != 0'u16:
      let slot = int(n.commandsIndex) - 1
      if not commandMap.hasKey(slot):
        commandMap[slot] = result.customCommands.len
        # Deep-copy the command structs into persistent virtual-node storage. The
        # views and vertex pointers are created after every slot has been copied,
        # because appending to `commandData`/`commandVertices` can reallocate them.
        let cmdStart = result.commandData.len
        if slot < frame.customCommands.len:
          var cmds = frame.customCommands[slot]
          for i in 0 ..< cmds.len:
            result.commandData.add cmds[i]
        commandRanges.add (start: cmdStart, count: result.commandData.len - cmdStart)
        result.customCommands.add default(ArrayView[UiRenderCommand])
      n.commandsIndex = uint16(commandMap.getOrQuit(slot) + 1)
    if n.customLayoutIndex != 0'u16:
      let slot = int(n.customLayoutIndex) - 1
      if not layoutMap.hasKey(slot):
        layoutMap[slot] = result.customLayouts.len
        if slot < frame.customLayouts.len:
          result.customLayouts.add frame.customLayouts[slot]
        else:
          result.customLayouts.add default(UiNodeCustomLayout)
      n.customLayoutIndex = uint16(layoutMap.getOrQuit(slot) + 1)
    if n.customChildLayoutIndex != 0'u16:
      let slot = int(n.customChildLayoutIndex) - 1
      if not layoutMap.hasKey(slot):
        layoutMap[slot] = result.customLayouts.len
        if slot < frame.customLayouts.len:
          result.customLayouts.add frame.customLayouts[slot]
        else:
          result.customLayouts.add default(UiNodeCustomLayout)
      n.customChildLayoutIndex = uint16(layoutMap.getOrQuit(slot) + 1)
    if n.semanticsIndex != 0'u16:
      let slot = int(n.semanticsIndex) - 1
      if not semanticsMap.hasKey(slot):
        semanticsMap[slot] = result.semantics.len
        if slot < frame.semantics.len:
          result.semantics.add frame.semantics[slot]
          # Virtual trees outlive the frame, so borrowed label views must be
          # copied into owned strings.
          result.semantics[^1].label.ensureOwned
          result.semantics[^1].description.ensureOwned
          result.semantics[^1].valueText.ensureOwned
        else:
          result.semantics.add UiSemantics()
      n.semanticsIndex = uint16(semanticsMap.getOrQuit(slot) + 1)

  # Copy the referenced vertex data and only then take pointers, now that neither
  # persistent buffer grows any further; the copies outlive the frame arena.
  var vertexOffsets = newSeq[int](result.commandData.len)
  for i in 0 ..< result.commandData.len:
    vertexOffsets[i] = -1
    let vc = int(result.commandData[i].vertexCount)
    if result.commandData[i].vertexData != nil and vc > 0:
      vertexOffsets[i] = result.commandVertices.len
      for v in 0 ..< vc:
        result.commandVertices.add result.commandData[i].vertexData[v]
  for i in 0 ..< result.commandData.len:
    if vertexOffsets[i] >= 0:
      result.commandData[i].vertexData =
        cast[ptr UncheckedArray[UiVertex]](addr result.commandVertices[vertexOffsets[i]])
  for index, commandRange in commandRanges:
    if commandRange.count > 0:
      result.customCommands[index] = initArrayView(
        cast[ptr UncheckedArray[UiRenderCommand]](addr result.commandData[commandRange.start]),
        commandRange.count)

proc virtualNodeFromNode*(b: var UiBuilder, nodeIdx: int): UiVirtualTree =
  ## Convenience wrapper around `extractVirtualTree` operating on the current frame.
  extractVirtualTree(b.frame, nodeIdx)

proc clearWidgetCaches*(b: var UiBuilder) =
  ## Release textures before host teardown or callback/context replacement.
  for _, cache in b.widgetCaches:
    cache.release(cache.context, cache.image)
  b.widgetCaches.clear()

proc reuseCachedNode*(b: var UiBuilder, dirty = false, opaqueLcd = false): bool =
  ## Request caching of the current node. A hit copies its previous subtree.
  ## Call before children; mark dirty for content/style/layout changes.
  ## `opaqueLcd` asserts that an opaque fill covers the whole subtree behind
  ## all text (and the cache is drawn 1:1, unrotated), allowing LCD subpixel
  ## text inside the cache texture. Changing the assertion repaints the cache.
  let createTexture = b.createCacheTextureFn
  let freeTexture = b.freeCacheTextureFn
  if not b.cachingEnabled or createTexture == nil or freeTexture == nil or
      b.backendType == UiBackendType.Terminal:
    return false
  let root = b.stack[^1]
  assert root > 0 and b.frame.nodes[root].lastChild < 0,
    "reuseCachedNode must be called inside an empty widget root"
  b.frame.nodes[root].flags.incl CacheSubtree
  if opaqueLcd:
    b.frame.nodes[root].flags.incl CacheOpaqueLcd
  else:
    b.frame.nodes[root].flags.excl CacheOpaqueLcd
  let id = b.frame.nodes[root].id.uint64
  if dirty or not b.widgetCaches.hasKey(id):
    if b.widgetCaches.hasKey(id):
      b.widgetCaches.getOrQuit(id).ready = false
    return false
  let cache = b.widgetCaches.getOrQuit(id)
  let previous = b.previousNodeIndex(b.frame.nodes[root].id)
  if previous >= 0 and
      (CacheOpaqueLcd in b.previousFrame.nodes[previous].flags) != opaqueLcd:
    b.widgetCaches.getOrQuit(id).ready = false
    return false
  # Nimony xelim bug: keep the and/or out of the comparison operand.
  var wantsLcdOpaque = false
  if b.textLcdEnabled and opaqueLcd:
    wantsLcdOpaque = true
  if cache.bakedLcdOpaque != wantsLcdOpaque:
    b.widgetCaches.getOrQuit(id).ready = false
    return false
  if not cache.ready or previous < 0 or cache.viewport != b.frameCtx.viewportSize:
    return false
  let freshRoot = b.frame.nodes[root]
  if (SizeXKnown in freshRoot.flags and freshRoot.size.x != b.previousFrame.nodes[previous].size.x) or
      (SizeYKnown in freshRoot.flags and freshRoot.size.y != b.previousFrame.nodes[previous].size.y):
    b.widgetCaches.getOrQuit(id).ready = false
    return false

  var indices = @[previous]
  var remap = initTable[int, int]()
  remap[previous] = root
  var read = 0
  while read < indices.len:
    let old = indices[read]
    inc read
    let tail = int(b.previousFrame.nodes[old].lastChild)
    if tail >= 0:
      var child = int(b.previousFrame.nodes[tail].nextSibling)
      while true:
        remap[child] = b.frame.nodes.len
        indices.add child
        b.frame.nodes.add UiNode()
        b.autoChildCounter.add 0'u32
        b.configuringAnimationStack.add false
        b.animationTriggerStack.add true
        if child == tail: break
        child = int(b.previousFrame.nodes[child].nextSibling)

  for old in indices:
    var node = b.previousFrame.nodes[old]
    let target = remap.getOrQuit(old)
    template copySide(index, destination, source: untyped) =
      if index != 0:
        destination.add source[int(index) - 1]
        index = uint16(destination.len)
    copySide(node.textIndex, b.frame.texts, b.previousFrame.texts)
    if node.textIndex != 0:
      b.frame.texts[int(node.textIndex) - 1].text.ensureOwned()
    copySide(node.styleIndex, b.frame.styles, b.previousFrame.styles)
    copySide(node.gapIndex, b.frame.gaps, b.previousFrame.gaps)
    copySide(node.anchorIndex, b.frame.anchors, b.previousFrame.anchors)
    copySide(node.transformIndex, b.frame.transforms, b.previousFrame.transforms)
    copySide(node.customLayoutIndex, b.frame.customLayouts, b.previousFrame.customLayouts)
    copySide(node.customChildLayoutIndex, b.frame.customLayouts, b.previousFrame.customLayouts)
    copySide(node.semanticsIndex, b.frame.semantics, b.previousFrame.semantics)
    if node.semanticsIndex != 0:
      let semantics = b.frame.semantics[int(node.semanticsIndex) - 1].addr
      semantics.label.ensureOwned()
      semantics.description.ensureOwned()
      semantics.valueText.ensureOwned()
    if node.commandsIndex != 0:
      var source = b.previousFrame.customCommands[int(node.commandsIndex) - 1]
      var commands = b.frame.arena[].allocArray(source.len, UiRenderCommand)
      for i in 0 ..< source.len:
        var command = source[i]
        if command.nodeIndex >= 0:
          command.nodeIndex = remap.getOrDefault(int(command.nodeIndex), target).int32
        if command.textIndex > 0:
          b.frame.texts.add b.previousFrame.texts[int(command.textIndex) - 1]
          b.frame.texts[^1].text.ensureOwned()
          command.textIndex = uint16(b.frame.texts.len)
        if command.vertexData != nil and command.vertexCount > 0:
          var vertices = b.frame.arena[].allocArray(int(command.vertexCount), UiVertex)
          for v in 0 ..< vertices.len:
            vertices[v] = command.vertexData[v]
          command.vertexData = vertices.data
        if command.materialUniform.len > 0:
          var sourceUniform = command.materialUniform
          var uniform = b.frame.arena[].allocArray(sourceUniform.len, uint8)
          for u in 0 ..< uniform.len:
            uniform[u] = sourceUniform[u]
          command.materialUniform = uniform
        commands[i] = command
      b.frame.customCommands.add commands
      node.commandsIndex = uint16(b.frame.customCommands.len)
    node.parent = remap.getOrDefault(int(node.parent), -1).int32
    node.lastChild = remap.getOrDefault(int(node.lastChild), -1).int32
    node.nextSibling = remap.getOrDefault(int(node.nextSibling), -1).int32
    node.renderParent = remap.getOrDefault(int(node.renderParent), -1).int32
    node.renderChildLast = remap.getOrDefault(int(node.renderChildLast), -1).int32
    node.renderSibling = remap.getOrDefault(int(node.renderSibling), -1).int32
    node.flags.incl CopiedFromPreviousFrame
    node.layerIndex = freshRoot.layerIndex
    node.flags.excl UseCachedTexture
    if old == previous:
      let lastChild = node.lastChild
      let oldRoot = b.previousFrame.nodes[previous]
      node = freshRoot
      node.lastChild = lastChild
      node.cursor = oldRoot.cursor
      node.contentExtent = oldRoot.contentExtent
      if SizeXKnown notin node.flags: node.size.x = oldRoot.size.x
      if SizeYKnown notin node.flags: node.size.y = oldRoot.size.y
      node.flags.incl {CacheSubtree, UseCachedTexture, CopiedFromPreviousFrame}
    b.frame.nodes[target] = node
    b.frame.nodeIdToIndex[node.id.uint64] = target
    if b.nodeStorage.hasKey(node.id.uint64):
      b.nodeStorage.getOrQuit(node.id.uint64).lastAccess = b.frameCtx.input.frameIndex
  for item in b.previousFrame.focusItems:
    if item.nodeIndex != previous and remap.hasKey(int(item.nodeIndex)):
      var copied = item
      copied.nodeIndex = remap.getOrQuit(item.nodeIndex)
      b.frame.focusItems.add copied
  for scope in b.previousFrame.focusScopes:
    let oldScope = b.previousNodeIndex(scope.nodeId)
    if oldScope != previous and remap.hasKey(oldScope):
      b.frame.focusScopes.add scope
  b.currentNode = b.frame.nodes[root].addr
  b.currentParent = b.frame.nodes[freshRoot.parent].addr
  true

proc collectGarbage*(b: var UiBuilder) =
  prof("collectGarbage")

  var toRemove: seq[uint64] = @[]
  block:
    prof("mark")
    for nodeId, storage in b.nodeStorage.pairs:
      var parentAlive = false
      for i in countdown(storage.parents.high, 0):
        let parent = storage.parents[i]
        if b.nodeStorage.hasKey(parent.uint64):
          let parentStorage = b.nodeStorage.getOrQuit(parent.uint64).addr
          if parentStorage.clearOldChildren and storage.lastAccess < parentStorage.lastAccess:
            # don't keep alive even though parent is alive.
            break
        if b.frame.nodeIdToIndex.hasKey(nodeIdValue(parent)):
          parentAlive = true
          break
      if parentAlive:
        continue
      if storage.lastAccess < b.frameCtx.input.frameIndex:
        toRemove.add nodeId

  block:
    prof("sweep")
    for id in toRemove:
      b.nodeStorage.del(id)

proc updateVirtualTrees(b: var UiBuilder) =
  # Free subtrees retired two frames ago; neither the current nor the previous
  # frame references their command data anymore.
  b.retiredVirtualNodesPrev = move(b.retiredVirtualNodes)
  b.retiredVirtualNodes = @[]

  # Promote previous-frame nodes flagged VirtualizeNode that did not survive into the
  # current frame into persistent virtual nodes, so they keep being rendered.
  var virtualizedIds = initTable[uint64, int]()
  for v in b.virtualNodes:
    for n in v.nodes:
      virtualizedIds[nodeIdValue(n.id)] = 1
  for prevIdx in 0 ..< b.previousFrame.nodes.len:
    let prevNode = b.previousFrame.nodes[prevIdx]
    if VirtualizeNode in prevNode.flags:
      let id = nodeIdValue(prevNode.id)
      if b.currentNodeIndex(prevNode.id) < 0 and not virtualizedIds.hasKey(id):
        virtualizedIds[id] = 1
        var vn = extractVirtualTree(b.previousFrame, prevIdx)
        if b.virtualNodeAnimations.hasKey(id):
          vn.animations = b.virtualNodeAnimations.getOrQuit(id)
          b.virtualNodeAnimations.del(id)
        b.virtualNodes.add vn

  # Drop any existing virtual nodes whose nodes are present in the current frame; a
  # live node supersedes its virtual copy, and keeping both would render duplicates.
  var liveVirtualIndices: seq[int] = @[]
  for vi, v in b.virtualNodes:
    for n in v.nodes:
      if b.currentNodeIndex(n.id) >= 0:
        liveVirtualIndices.add vi
        break
  if liveVirtualIndices.len > 0:
    for di in countdown(liveVirtualIndices.high, 0):
      let idx = liveVirtualIndices[di]
      b.retiredVirtualNodes.add move(b.virtualNodes[idx])
      for k in idx ..< b.virtualNodes.len - 1:
        b.virtualNodes[k] = move(b.virtualNodes[k + 1])
      b.virtualNodes.setLen(b.virtualNodes.len - 1)

  b.insertVirtualTrees()

proc prepareWidgetCaches(b: var UiBuilder, meshCommands: bool): seq[UiRenderCommand]

proc endUiFrame*(b: var UiBuilder, buildRenderCommands: bool = true, collectGarbage: bool = true, buildMeshRenderCommands: bool = false) =
  ## End the UI frame. Flushes deferred nodes, removes stale animations, and builds render commands.
  prof("endUiFrame")
  if b.frame.nodes.len == 0:
    b.frameOutput.clearFrameOutput()
    b.removeStaleAnimations()
    return

  discard b.endNode()
  b.flushDeferredNodes()
  b.buildDragUi()
  when defined(nuiDebug):
    b.buildDebugHoverTooltip()
  b.removeStaleAnimations()
  b.updateVirtualTrees()
  b.finishSemanticRequests()

  if b.dragData.external:
    if not b.frameCtx.input.externalDragActive:
      b.dragData = DragData(nodeId: noneNodeId())
  elif MouseLeft in b.frameCtx.input.mouseReleased:
    b.dragData = DragData(nodeId: noneNodeId())

  b.frameOutput.clearFrameOutput()
  if buildRenderCommands:
    let cacheCommands = b.prepareWidgetCaches(buildMeshRenderCommands)
    var clipStack = newSeq[UiClipRect]()
    if buildMeshRenderCommands:
      b.buildMeshRenderCommands(0, 0, 0, 0'i32, clipStack)
    else:
      b.buildRenderCommands(0, 0, 0, 0'i32, clipStack, identityAffine2())

    prof("concatRenderCommands")
    var len = 0
    for i in 0 ..< b.frameOutput.commandLayers.len:
      len += b.frameOutput.commandLayers[i].len

    b.frameOutput.commands = newSeqOfCap[UiRenderCommand](len)
    b.frameOutput.commands.add cacheCommands
    for i in 0 ..< b.frameOutput.commandLayers.len:
      b.frameOutput.commands.add(b.frameOutput.commandLayers[i])

    when defined(nuiDebug):
      # Highlight nodes that share a duplicate id by drawing a red outline around
      # each of them on top of the frame's render commands.
      if b.frame.duplicateNodeIds.len > 0:
        let highlightColor = UiColor(r: 1.0'f32, g: 0.15'f32, b: 0.15'f32, a: 1.0'f32)
        for _, indices in b.frame.duplicateNodeIds:
          for i in 0 ..< indices.len:
            let nodeIdx = indices[i]
            if nodeIdx < 0 or nodeIdx >= b.frame.nodes.len:
              continue
            let n = b.frame.nodes[nodeIdx].addr
            let absPos = b.absoluteNodePos(nodeIdx)
            let (vertexData, vertexCount) = buildRectStrokeVertices(
              b.frame.arena, absPos, n.size, highlightColor, 0.0'f32, 3.0'f32,
              b.antialiasMeshWidth)
            if vertexData != nil and vertexCount > 0:
              b.frameOutput.commands.add(UiRenderCommand(
                kind: CmdRawVertices,
                nodeIndex: nodeIdx.int32,
                vertexData: vertexData,
                vertexCount: vertexCount.int32,
              ))

  if collectGarbage:
    b.collectGarbage()
  if not buildRenderCommands:
    for _, cache in b.widgetCaches.mpairs:
      cache.ready = false

proc keepAlive*(b: var UiBuilder, nodeId: UiNodeId) =
  ## Mark a node and all its ancestors as alive, preventing their storage from being garbage-collected.
  if not b.frame.nodeIdToIndex.hasKey(nodeIdValue(nodeId)):
    b.frame.nodeIdToIndex[nodeIdValue(nodeId)] = -1

proc nodeStorageCount*(b: UiBuilder): int =
  ## Return the number of active node storage entries.
  b.nodeStorage.len

proc pushRenderCommand*(b: var UiBuilder, layerIndex: int32, command: sink UiRenderCommand, clipStack: seq[UiClipRect]) {.inline.} =
  ## Add a render command to the appropriate layer in the frame output.
  # todo: this breaks with texts right now
  # case command.kind
  # of CmdRectFill, CmdRectStroke, CmdCircleFill, CmdLine, CmdText, CmdImage:
  #   if not clipStack.intersectsClipRect(command.pos, command.size):
  #     return
  # else:
  #   discard
  let layer = max(0, layerIndex.int)
  if layer >= b.frameOutput.commandLayers.len:
    b.frameOutput.commandLayers.setLen(layer + 1)
    b.frameOutput.commandLayers[layer] = newSeqOfCap[UiRenderCommand](2048)
  b.frameOutput.commandLayers[layer].add(command)

proc resolveCustomRenderCommand(b: var UiBuilder, cmd: UiRenderCommand,
    idx: int, contentOrigin: Vec2, transform, snapTransform: UiAffine2): UiRenderCommand =
  result = cmd
  if result.nodeIndex < 0:
    result.nodeIndex = idx.int32
  result.pos += contentOrigin
  result.pos2 += contentOrigin
  if cmd.kind == CmdImage and SnapCustomVertices in b.frame.nodes[idx].flags and
      abs(snapTransform.m00 - 1.0'f32) <= 1e-5'f32 and
      abs(snapTransform.m11 - 1.0'f32) <= 1e-5'f32 and
      abs(snapTransform.m01) <= 1e-5'f32 and abs(snapTransform.m10) <= 1e-5'f32:
    let origin = snapTransform * result.pos
    result.pos += vec2(round(origin.x), round(origin.y)) - origin
  if cmd.kind == CmdRawVertices and cmd.vertexCoordinatesLocal and
      cmd.vertexData != nil and cmd.vertexCount > 0:
    var snapOffset = vec2(0.0'f32)
    if SnapCustomVertices in b.frame.nodes[idx].flags and
        abs(snapTransform.m00 - 1.0'f32) <= 1e-5'f32 and
        abs(snapTransform.m11 - 1.0'f32) <= 1e-5'f32 and
        abs(snapTransform.m01) <= 1e-5'f32 and abs(snapTransform.m10) <= 1e-5'f32:
      let origin = snapTransform * (cmd.vertexData[0].pos + contentOrigin)
      snapOffset = vec2(round(origin.x), round(origin.y)) - origin
    var vertices = b.frame.arena[].allocArray(int(cmd.vertexCount), UiVertex)
    for i in 0 ..< vertices.len:
      vertices[i] = cmd.vertexData[i]
      let position = transform * (vertices[i].pos + contentOrigin)
      vertices[i].pos = position + snapOffset
    result.vertexData = vertices.data
    result.vertexCoordinatesLocal = false

proc pushMeshRenderCommand(b: var UiBuilder, layerIndex: int32,
    command: sink UiRenderCommand, clipStack: seq[UiClipRect]) =
  if command.kind == CmdRawVertices and command.vertexData != nil and
      command.vertexCount > 0:
    var lower = command.vertexData[0].pos
    var upper = lower
    for i in 1 ..< int(command.vertexCount):
      let pos = command.vertexData[i].pos
      lower = vec2(min(lower.x, pos.x), min(lower.y, pos.y))
      upper = vec2(max(upper.x, pos.x), max(upper.y, pos.y))
    if not clipStack.intersectsClipRect(lower, upper - lower):
      return
  b.pushRenderCommand(layerIndex, command, clipStack)

proc snapRectToPixels(transform: UiAffine2, pos, size: Vec2): tuple[pos, size: Vec2] =
  ## Aligns an untransformed-scale rect to whole screen pixels, like glyphs are.
  const epsilon = 1e-5'f32
  if abs(transform.m00 - 1.0'f32) > epsilon or abs(transform.m11 - 1.0'f32) > epsilon or
      abs(transform.m01) > epsilon or abs(transform.m10) > epsilon:
    return (pos, size)
  let screenPos = vec2(pos.x + transform.tx, pos.y + transform.ty)
  let screenEnd = screenPos + size
  let snappedPos = vec2(round(screenPos.x), round(screenPos.y))
  let snappedEnd = vec2(round(screenEnd.x), round(screenEnd.y))
  return (pos + (snappedPos - screenPos), snappedEnd - snappedPos)

proc buildMeshRenderCommands(b: var UiBuilder, idx: int, ox, oy: float32, inheritedLayoutIndex: int32, clipStack: var seq[UiClipRect], transformStack: var seq[UiAffine2]) =
  prof("buildMeshRenderCommands")
  if clipStack.len > 0 and clipStack[^1].isEmpty:
    return
  let n = b.frame.nodes[idx].addr
  let layerIndex = if n.layerIndex >= 0: n.layerIndex else: inheritedLayoutIndex
  let absPos = vec2(ox + n.pos.x, oy + n.pos.y)
  let absSize = n.size
  let nodeStyle = b.nodeStyle(n)
  let contentOrigin = absPos + vec2(nodeStyle.paddingX, nodeStyle.paddingY)
  let contentSize = vec2(
    max(0.0'f32, absSize.x - nodeStyle.paddingX * 2),
    max(0.0'f32, absSize.y - nodeStyle.paddingY * 2),
  )

  var transform = transformStack[^1]
  if n.transformIndex >= 0:
    let nodeTransform = b.nodeTransform(n)
    transform = applyNodeRenderTransform(
      transform,
      absPos + vec2(n.size.x * nodeTransform.pivot.x, n.size.y * nodeTransform.pivot.y),
      nodeTransform.offset,
      nodeTransform.rotation,
      nodeTransform.scale,
    )
  let masksChildren = MaskChildren in n.flags
  if masksChildren:
    let fringe = max(0.0'f32, b.antialiasMeshWidth) * 0.5'f32
    let bounds = transformedRectAabb(transform, absPos - vec2(fringe),
      absSize + vec2(fringe * 2))
    if not clipStack.intersectsClipRect(bounds.pos, bounds.size):
      return
  if n.transformIndex >= 0:
    transformStack.add transform

  if UseCachedTexture in n.flags:
    let cache = b.widgetCaches.getOrQuit(n.id.uint64)
    var vertices = b.frame.arena[].allocArray(6, UiVertex)
    let points = [absPos, absPos + vec2(cache.size.x, 0), absPos + cache.size,
      absPos + vec2(0, cache.size.y)]
    let uvs = [vec2(0, 0), vec2(1, 0), vec2(1, 1), vec2(0, 1)]
    const corners = [0, 1, 2, 0, 2, 3]
    for i, corner in corners:
      vertices[i] = UiVertex(pos: transform * points[corner], uv: uvs[corner],
        color: rgba(1, 1, 1, 1))
    b.pushMeshRenderCommand(layerIndex, UiRenderCommand(kind: CmdRawVertices,
      nodeIndex: idx.int32, imageId: cache.image, vertexData: vertices.data,
      vertexCount: 6, premultipliedAlpha: true), clipStack)
    if n.transformIndex >= 0 and transformStack.len > 1:
      discard transformStack.pop()
    return

  let savedTextSnap = b.activeTextSnap
  if n.textSnap.x != UiTextSnapMode.Inherit:
    b.activeTextSnap.x = n.textSnap.x
  if n.textSnap.y != UiTextSnapMode.Inherit:
    b.activeTextSnap.y = n.textSnap.y

  if FillBackground in n.flags and nodeStyle.fillColor.a > 0:
    let squareCorners = SnapRect in n.flags and not nodeStyle[].hasPerCornerRadii and
      nodeStyle.cornerRadius <= 0.0'f32
    let (fillPos, fillSize) = if squareCorners: snapRectToPixels(transform, absPos, absSize)
      else: (absPos, absSize)
    let (vertexData, vertexCount) = if nodeStyle[].hasPerCornerRadii:
      buildRectFillVertices(b.frame.arena, fillPos, fillSize, nodeStyle.fillColor,
        nodeStyle.cornerRadii, b.antialiasMeshWidth)
    else:
      buildRectFillVertices(b.frame.arena, fillPos, fillSize, nodeStyle.fillColor,
        nodeStyle.cornerRadius, b.antialiasMeshWidth)
    if not transform.isIdentity():
      for n in 0..<vertexCount:
        vertexData[n].pos = transform * vertexData[n].pos
    if vertexData != nil and vertexCount > 0:
      b.pushMeshRenderCommand(layerIndex, UiRenderCommand(
        kind: CmdRawVertices,
        nodeIndex: idx.int32,
        vertexData: vertexData,
        vertexCount: vertexCount.int32,
      ), clipStack)

  if masksChildren:
    let clipAabb = transformedRectAabb(transform, contentOrigin, contentSize)
    var clipRect = UiClipRect(x: clipAabb.pos.x, y: clipAabb.pos.y, w: clipAabb.size.x, h: clipAabb.size.y)
    if clipStack.len > 0:
      clipRect = intersectClipRect(clipStack[^1], clipRect)
    clipStack.add clipRect
    b.pushMeshRenderCommand(layerIndex, UiRenderCommand(
      kind: CmdClipPush,
      nodeIndex: idx.int32,
      pos: clipAabb.pos,
      size: clipAabb.size,
    ), clipStack)

  if DrawText in n.flags and n.textIndex > 0:
    let nodeText = b.nodeText(idx)
    let maxWidth = if WrapText in n.flags: contentSize.x else: -1.0'f32
    let arrangement = b.getTextArrangement(nodeText, maxWidth)
    if b.buildTextMesh != nil:
      const textTransformEpsilon = 1e-5'f32
      let snapTransformedText =
        abs(transform.m00 - 1.0'f32) <= textTransformEpsilon and
        abs(transform.m01) <= textTransformEpsilon and
        abs(transform.m10) <= textTransformEpsilon and
        abs(transform.m11 - 1.0'f32) <= textTransformEpsilon
      let screenOffset = if snapTransformedText: vec2(transform.tx, transform.ty) else: vec2(0.0'f32)
      # LCD composites per channel against the current destination, so it is
      # only valid for direct draws (or caches asserted opaque behind text)
      # with translation-only placement; everything else falls back to gray.
      var requestedMode = UiTextRenderMode.Gray
      if b.textLcdEnabled and snapTransformedText:
        if b.cacheCaptureDepth > 0:
          if b.cacheCaptureOpaqueLcd:
            requestedMode = UiTextRenderMode.LcdOpaque
        else:
          requestedMode = UiTextRenderMode.Lcd
      let (vertexData, vertexCount, meshMode) = b.buildTextMesh(
        arrangement[], contentOrigin, screenOffset, nodeText.textColor, transform, requestedMode,
        b.activeTextSnap)
      if vertexData != nil and vertexCount > 0:
        b.pushMeshRenderCommand(layerIndex, UiRenderCommand(
          kind: CmdRawVertices,
          nodeIndex: idx.int32,
          vertexData: vertexData,
          vertexCount: vertexCount.int32,
          imageId: 1.UiImageId,
          samplerMode: if meshMode == UiTextRenderMode.Gray: TextureSamplerMode.Linear
            else: TextureSamplerMode.Nearest,
          textRenderMode: meshMode,
          color: if meshMode == UiTextRenderMode.Gray: UiColor() else: nodeText.textColor,
        ), clipStack)
    if nodeText.runs.len > 0:
      for decoration in arrangement.decorations:
        let (vertexData, vertexCount) = buildRectFillVertices(b.frame.arena,
          contentOrigin + vec2(decoration.x0, decoration.y),
          vec2(decoration.x1 - decoration.x0, decoration.thickness),
          if decoration.hasColor: decoration.color else: nodeText.textColor, 0.0'f32)
        if vertexData != nil and vertexCount > 0:
          for vertexIndex in 0 ..< vertexCount:
            vertexData[vertexIndex].pos = transform * vertexData[vertexIndex].pos
          b.pushMeshRenderCommand(layerIndex, UiRenderCommand(
            kind: CmdRawVertices,
            nodeIndex: idx.int32,
            vertexData: vertexData,
            vertexCount: vertexCount.int32,
          ), clipStack)
    elif UiTextFlag.Underline in nodeText.textFlags and arrangement.size.x > 0.0'f32:
      let thickness = max(1.0'f32, round(if nodeText.underlineThickness > 0.0'f32:
        nodeText.underlineThickness else: arrangement.fontSize / 14.0'f32))
      let underlineColor = if nodeText.underlineColor.a > 0.0'f32:
        nodeText.underlineColor else: nodeText.textColor
      let perLine = arrangement.lineEnds.len > 0
      let lineCount = if perLine: arrangement.lineEnds.len else: 1
      let lineHeight = if perLine: arrangement.ascent - arrangement.descent else: arrangement.size.y
      for line in 0 ..< lineCount:
        let x0 = if perLine and line == 0: arrangement.firstLineOffset else: 0.0'f32
        let x1 = if perLine: arrangement.lineEnds[line] else: arrangement.size.x
        if x1 - x0 <= 0.0'f32:
          continue
        let y = line.float32 * lineHeight + min(max(0.0'f32, lineHeight - thickness),
          arrangement.ascent + max(1.0'f32, arrangement.fontSize * 0.05'f32))
        let (vertexData, vertexCount) = buildRectFillVertices(b.frame.arena,
          contentOrigin + vec2(x0, y), vec2(x1 - x0, thickness),
          underlineColor, 0.0'f32)
        if vertexData != nil and vertexCount > 0:
          for vertexIndex in 0 ..< vertexCount:
            vertexData[vertexIndex].pos = transform * vertexData[vertexIndex].pos
          b.pushMeshRenderCommand(layerIndex, UiRenderCommand(
            kind: CmdRawVertices,
            nodeIndex: idx.int32,
            vertexData: vertexData,
            vertexCount: vertexCount.int32,
          ), clipStack)

  for cmd in b.nodeCustomCommands(n)[]:
    let outCmd = b.resolveCustomRenderCommand(cmd, idx, contentOrigin, transform, transform)
    b.pushMeshRenderCommand(layerIndex, outCmd, clipStack)

  for childIdx in b.children(idx):
    if b.frame.nodes[childIdx].renderParent < 0:
      b.buildMeshRenderCommands(childIdx, contentOrigin.x, contentOrigin.y, layerIndex, clipStack, transformStack)

  # Process renderChildLast chain first - these nodes render under this node.
  let renderChildLast = n.renderChildLast
  var rcIdx = renderChildLast
  if rcIdx >= 0:
    rcIdx = b.frame.nodes[rcIdx].renderSibling
    while rcIdx >= 0 and rcIdx < b.frame.nodes.len:
      let rcNode = b.frame.nodes[rcIdx].addr
      let rcAbsPos = b.absoluteNodePos(rcIdx)
      b.buildMeshRenderCommands(rcIdx, rcAbsPos.x - rcNode.pos.x, rcAbsPos.y - rcNode.pos.y, layerIndex, clipStack, transformStack)
      rcIdx = rcNode.renderSibling
      if rcIdx == renderChildLast:
        break

  if masksChildren:
    if clipStack.len > 0:
      discard clipStack.pop()
    b.pushMeshRenderCommand(layerIndex, UiRenderCommand(
      kind: CmdClipPop,
      nodeIndex: idx.int32,
    ), clipStack)

  block:
    let squareCorners = SnapRect in n.flags and not nodeStyle[].hasPerCornerRadii and
      nodeStyle.cornerRadius <= 0.0'f32
    let (strokePos, strokeSize) = if squareCorners: snapRectToPixels(transform, absPos, absSize)
      else: (absPos, absSize)
    let (vertexData, vertexCount) = if nodeStyle[].hasPerCornerRadii or nodeStyle[].hasPerSideBorderWidths or nodeStyle[].hasPerSideBorderColors:
      buildRectStrokeVertices(b.frame.arena, strokePos, strokeSize,
        nodeStyle[].resolvedBorderColors, nodeStyle[].resolvedCornerRadii,
        nodeStyle[].resolvedBorderWidths, b.antialiasMeshWidth)
    else:
      buildRectStrokeVertices(b.frame.arena, strokePos, strokeSize, nodeStyle[].borderColor,
        nodeStyle[].cornerRadius, nodeStyle[].borderWidth, b.antialiasMeshWidth)
    if not transform.isIdentity():
      for n in 0..<vertexCount:
        vertexData[n].pos = transform * vertexData[n].pos
    if vertexData != nil and vertexCount > 0:
      b.pushMeshRenderCommand(layerIndex, UiRenderCommand(
        kind: CmdRawVertices,
        nodeIndex: idx.int32,
        vertexData: vertexData,
        vertexCount: vertexCount.int32,
      ), clipStack)

  b.activeTextSnap = savedTextSnap
  if n.transformIndex >= 0:
    if transformStack.len > 1:
      discard transformStack.pop()

proc buildMeshRenderCommands(b: var UiBuilder, idx: int, ox, oy: float32, inheritedLayoutIndex: int32, clipStack: var seq[UiClipRect]) =
  var transformStack: seq[UiAffine2] = @[identityAffine2()]
  let initialClipDepth = clipStack.len
  if initialClipDepth == 0:
    clipStack.add UiClipRect(w: b.frameCtx.viewportSize.x, h: b.frameCtx.viewportSize.y)
  b.buildMeshRenderCommands(idx, ox, oy, inheritedLayoutIndex, clipStack, transformStack)
  clipStack.setLen(initialClipDepth)

proc buildRenderCommands(b: var UiBuilder, idx: int, ox, oy: float32, inheritedLayoutIndex: int32,
    clipStack: var seq[UiClipRect], parentTransform: UiAffine2) =
  prof("buildRenderCommands")
  let n = b.frame.nodes[idx].addr
  let layerIndex = if n.layerIndex >= 0: n.layerIndex else: inheritedLayoutIndex
  let absPos = vec2(ox + n.pos.x, oy + n.pos.y)
  let absSize = n.size
  let nodeStyle = b.nodeStyle(n)
  let contentOrigin = absPos + vec2(nodeStyle.paddingX, nodeStyle.paddingY)
  let contentSize = vec2(
    max(0.0'f32, absSize.x - nodeStyle.paddingX * 2),
    max(0.0'f32, absSize.y - nodeStyle.paddingY * 2),
  )
  let nodeTransform = b.nodeTransform(n)
  let renderTransform = applyNodeRenderTransform(parentTransform,
    absPos + vec2(n.size.x * nodeTransform.pivot.x, n.size.y * nodeTransform.pivot.y),
    nodeTransform.offset, nodeTransform.rotation, nodeTransform.scale)

  let pushTransform = n.transformIndex > 0 or UseCachedTexture notin n.flags
  if pushTransform:
    b.pushRenderCommand(layerIndex, UiRenderCommand(
      kind: CmdTransformPush,
      nodeIndex: idx.int32,
      transformOrigin: absPos,
      pivot: absPos + vec2(n.size.x * nodeTransform.pivot.x, n.size.y * nodeTransform.pivot.y),
      offset: nodeTransform.offset,
      scale: nodeTransform.scale,
      rotation: nodeTransform.rotation,
    ), clipStack)

  if UseCachedTexture in n.flags:
    let cache = b.widgetCaches.getOrQuit(n.id.uint64)
    b.pushRenderCommand(layerIndex, UiRenderCommand(kind: CmdImage,
      nodeIndex: idx.int32, imageId: cache.image, pos: absPos, size: cache.size,
      uv1: vec2(1, 1), color: rgba(1, 1, 1, 1), premultipliedAlpha: true), clipStack)
    if pushTransform:
      b.pushRenderCommand(layerIndex, UiRenderCommand(kind: CmdTransformPop,
        nodeIndex: idx.int32), clipStack)
    return

  if FillBackground in n.flags and nodeStyle.fillColor.a > 0:
    b.pushRenderCommand(layerIndex, UiRenderCommand(
      kind: CmdRectFill,
      nodeIndex: idx.int32,
      color: nodeStyle.fillColor,
      pos: absPos,
      size: absSize,
      radius: nodeStyle.cornerRadius,
    ), clipStack)

  let masksChildren = MaskChildren in n.flags
  if masksChildren:
    var clipRect = UiClipRect(x: contentOrigin.x, y: contentOrigin.y, w: contentSize.x, h: contentSize.y)
    if clipStack.len > 0:
      clipRect = intersectClipRect(clipStack[^1], clipRect)
    clipStack.add clipRect
    b.pushRenderCommand(layerIndex, UiRenderCommand(
      kind: CmdClipPush,
      nodeIndex: idx.int32,
      pos: contentOrigin,
      size: contentSize,
    ), clipStack)

  if DrawText in n.flags and n.textIndex > 0:
    let nodeText = b.nodeText(idx)
    let maxWidth = if WrapText in n.flags: contentSize.x else: -1.0'f32
    let arrangement = b.getTextArrangement(nodeText, maxWidth)
    b.pushRenderCommand(layerIndex, UiRenderCommand(
      kind: CmdText,
      nodeIndex: idx.int32,
      textIndex: n.textIndex,
      pos: contentOrigin,
      size: contentSize,
    ), clipStack)
    if nodeText.runs.len > 0:
      for decoration in arrangement.decorations:
        b.pushRenderCommand(layerIndex, UiRenderCommand(
          kind: CmdRectFill,
          nodeIndex: idx.int32,
          color: if decoration.hasColor: decoration.color else: nodeText.textColor,
          pos: contentOrigin + vec2(decoration.x0, decoration.y),
          size: vec2(decoration.x1 - decoration.x0, decoration.thickness),
        ), clipStack)
    elif UiTextFlag.Underline in nodeText.textFlags and arrangement.size.x > 0.0'f32:
      let thickness = max(1.0'f32, round(if nodeText.underlineThickness > 0.0'f32:
        nodeText.underlineThickness else: arrangement.fontSize / 14.0'f32))
      let underlineColor = if nodeText.underlineColor.a > 0.0'f32:
        nodeText.underlineColor else: nodeText.textColor
      let perLine = arrangement.lineEnds.len > 0
      let lineCount = if perLine: arrangement.lineEnds.len else: 1
      let lineHeight = if perLine: arrangement.ascent - arrangement.descent else: arrangement.size.y
      for line in 0 ..< lineCount:
        let x0 = if perLine and line == 0: arrangement.firstLineOffset else: 0.0'f32
        let x1 = if perLine: arrangement.lineEnds[line] else: arrangement.size.x
        if x1 - x0 <= 0.0'f32:
          continue
        let y = line.float32 * lineHeight + min(max(0.0'f32, lineHeight - thickness),
          arrangement.ascent + max(1.0'f32, arrangement.fontSize * 0.05'f32))
        b.pushRenderCommand(layerIndex, UiRenderCommand(
          kind: CmdRectFill,
          nodeIndex: idx.int32,
          color: underlineColor,
          pos: contentOrigin + vec2(x0, y),
          size: vec2(x1 - x0, thickness),
        ), clipStack)
  for cmd in b.nodeCustomCommands(n)[]:
    let outCmd = b.resolveCustomRenderCommand(cmd, idx, contentOrigin, identityAffine2(), renderTransform)
    b.pushRenderCommand(layerIndex, outCmd, clipStack)

  for childIdx in b.children(idx):
    if b.frame.nodes[childIdx].renderParent < 0:
      b.buildRenderCommands(childIdx, contentOrigin.x, contentOrigin.y, layerIndex, clipStack, renderTransform)

  # Process renderChildLast chain first - these nodes render under this node.
  let renderChildLast = n.renderChildLast
  var rcIdx = renderChildLast
  if rcIdx >= 0:
    rcIdx = b.frame.nodes[rcIdx].renderSibling
    while rcIdx >= 0 and rcIdx < b.frame.nodes.len:
      let rcNode = b.frame.nodes[rcIdx].addr
      let rcAbsPos = b.absoluteNodePos(rcIdx)
      b.buildRenderCommands(rcIdx, rcAbsPos.x - rcNode.pos.x, rcAbsPos.y - rcNode.pos.y,
        layerIndex, clipStack, renderTransform)
      rcIdx = rcNode.renderSibling
      if rcIdx == renderChildLast:
        break

  if masksChildren:
    if clipStack.len > 0:
      discard clipStack.pop()
    b.pushRenderCommand(layerIndex, UiRenderCommand(
      kind: CmdClipPop,
      nodeIndex: idx.int32,
    ), clipStack)

  if nodeStyle.borderWidth > 0 and nodeStyle.borderColor.a > 0:
    b.pushRenderCommand(layerIndex, UiRenderCommand(
      kind: CmdRectStroke,
      nodeIndex: idx.int32,
      color: nodeStyle.borderColor,
      pos: absPos,
      size: absSize,
      radius: nodeStyle.cornerRadius,
      thickness: nodeStyle.borderWidth,
    ), clipStack)

  if n.transformIndex >= 0:
    b.pushRenderCommand(layerIndex, UiRenderCommand(
      kind: CmdTransformPop,
      nodeIndex: idx.int32,
    ), clipStack)

proc prepareWidgetCaches(b: var UiBuilder, meshCommands: bool): seq[UiRenderCommand] =
  result = @[]
  let createTexture = b.createCacheTextureFn
  let freeTexture = b.freeCacheTextureFn
  if not b.cachingEnabled or createTexture == nil or freeTexture == nil or
      b.backendType == UiBackendType.Terminal:
    b.clearWidgetCaches()
    for i in 0 ..< b.frame.nodes.len:
      b.frame.nodes[i].flags.excl UseCachedTexture
    return
  var live = initTable[uint64, bool]()
  for idx in countdown(b.frame.nodes.high, 1):
    let node = b.frame.nodes[idx]
    if CacheSubtree notin node.flags: continue
    let id = node.id.uint64
    live[id] = true
    var ancestor = int(node.parent)
    var coveredByHit = false
    while ancestor >= 0:
      if {CopiedFromPreviousFrame, UseCachedTexture} <= b.frame.nodes[ancestor].flags:
        let ancestorNode = b.frame.nodes[ancestor]
        let ancestorCache = b.widgetCaches.getOrDefault(ancestorNode.id.uint64)
        if ancestorCache.ready and ancestorCache.size ==
            vec2(ceil(ancestorNode.size.x), ceil(ancestorNode.size.y)):
          coveredByHit = true
          break
      ancestor = int(b.frame.nodes[ancestor].parent)
    if coveredByHit: continue
    let pixels = vec2(ceil(node.size.x), ceil(node.size.y))
    var eligible = pixels.x > 0 and pixels.y > 0
    var subtree = @[idx]
    var cursor = 0
    while cursor < subtree.len:
      let childIdx = subtree[cursor]
      inc cursor
      let child = b.frame.nodes[childIdx]
      if child.layerIndex != node.layerIndex or child.renderParent >= 0 or child.renderChildLast >= 0 or
          VirtualTree in child.flags or VirtualizeNode in child.flags:
        eligible = false
      for animation in b.animations:
        if animation.nodeId == child.id:
          eligible = false
      for child in b.children(childIdx):
        subtree.add child
    if not eligible:
      b.frame.nodes[idx].flags.excl UseCachedTexture
      if b.widgetCaches.hasKey(id):
        let oldCache = b.widgetCaches.getOrQuit(id)
        oldCache.release(oldCache.context, oldCache.image)
        b.widgetCaches.del(id)
      continue
    var cache = b.widgetCaches.getOrDefault(id)
    if cache.image.uint64 != 0 and cache.size != pixels:
      cache.release(cache.context, cache.image)
      cache = UiWidgetCache()
    let lcdOpaque = b.textLcdEnabled and CacheOpaqueLcd in node.flags
    if cache.bakedLcdOpaque != lcdOpaque:
      cache.ready = false
    if UseCachedTexture in node.flags and cache.ready and cache.size == pixels:
      continue
    if cache.image.uint64 == 0:
      cache.image = createTexture(b.cacheTextureUserData, int(pixels.x), int(pixels.y))
      if cache.image.uint64 == 0: quit "Widget cache texture allocation failed"
      cache.release = freeTexture
      cache.context = b.cacheTextureUserData
    cache.size = pixels
    cache.viewport = b.frameCtx.viewportSize
    cache.ready = true
    cache.bakedLcdOpaque = lcdOpaque
    b.widgetCaches[id] = cache
    b.frame.nodes[idx].flags.excl UseCachedTexture
    # Capture in local coordinates without the root transform or ancestor clips.
    let transformIndex = b.frame.nodes[idx].transformIndex
    b.frame.nodes[idx].transformIndex = 0
    var clips: seq[UiClipRect] = @[UiClipRect(w: pixels.x, h: pixels.y)]
    let prevCaptureDepth = b.cacheCaptureDepth
    let prevCaptureOpaqueLcd = b.cacheCaptureOpaqueLcd
    inc b.cacheCaptureDepth
    b.cacheCaptureOpaqueLcd = CacheOpaqueLcd in node.flags
    if meshCommands:
      b.buildMeshRenderCommands(idx, -node.pos.x, -node.pos.y, node.layerIndex, clips)
    else:
      b.buildRenderCommands(idx, -node.pos.x, -node.pos.y, node.layerIndex, clips, identityAffine2())
    b.cacheCaptureDepth = prevCaptureDepth
    b.cacheCaptureOpaqueLcd = prevCaptureOpaqueLcd
    b.frame.nodes[idx].transformIndex = transformIndex
    result.add UiRenderCommand(kind: CmdRenderTarget, imageId: cache.image,
      size: pixels, nodeIndex: idx.int32, opaqueLcd: CacheOpaqueLcd in node.flags)
    for layer in b.frameOutput.commandLayers:
      result.add layer
    result.add UiRenderCommand(kind: CmdRenderTarget)
    b.frameOutput.commandLayers.setLen(0)
    b.frame.nodes[idx].flags.incl UseCachedTexture
  var expired: seq[uint64] = @[]
  for id, cache in b.widgetCaches:
    if not live.hasKey(id):
      cache.release(cache.context, cache.image)
      expired.add id
  for id in expired:
    b.widgetCaches.del(id)

proc removeStaleAnimations(b: var UiBuilder) =
  var writeIdx = 0
  for readIdx in 0 ..< b.animations.len:
    if b.animations[readIdx].unchangedFrames < 2:
      if writeIdx != readIdx:
        b.animations[writeIdx] = move b.animations[readIdx]
      inc writeIdx
  b.animations.setLen(writeIdx)

proc clampNodeSize*(b: var UiBuilder, n: ptr UiNode) {.inline.} =
  ## Clamp the node's size between its minSize and maxSize constraints.
  let minV = vec2(max(0.0'f32, n.minSize.x), max(0.0'f32, n.minSize.y))
  let maxV = vec2(max(minV.x, n.maxSize.x), max(minV.y, n.maxSize.y))
  n.size = clamp(n.size, minV, maxV)

proc getAnimatedFieldValue(frame: UiFrame, node: UiNode, fieldOffset: UiNodeFloatField): float32 {.inline.} =
  proc layoutPtr(frame: UiFrame, node: UiNode): ptr UiStyle {.inline.} =
    if node.styleIndex > 0: addr(frame.styles[node.styleIndex - 1]) else: nil

  proc textPtr(frame: UiFrame, node: UiNode): ptr UiNodeText {.inline.} =
    if node.textIndex > 0: addr(frame.texts[node.textIndex - 1]) else: nil

  proc gapPtr(frame: UiFrame, node: UiNode): ptr float32 {.inline.} =
    if node.gapIndex > 0: addr(frame.gaps[node.gapIndex - 1]) else: nil

  proc anchorPtr(frame: UiFrame, node: UiNode): ptr UiNodeAnchor {.inline.} =
    if node.anchorIndex > 0: addr(frame.anchors[node.anchorIndex - 1]) else: nil

  proc transformPtr(frame: UiFrame, node: UiNode): ptr UiNodeTransform {.inline.} =
    if node.transformIndex > 0: addr(frame.transforms[node.transformIndex - 1]) else: nil

  case fieldOffset
  of UiNodeFieldPosX: node.pos.x
  of UiNodeFieldPosY: node.pos.y
  of UiNodeFieldSizeX: node.size.x
  of UiNodeFieldSizeY: node.size.y
  of UiNodeFieldMinSizeX: node.minSize.x
  of UiNodeFieldMinSizeY: node.minSize.y
  of UiNodeFieldMaxSizeX: node.maxSize.x
  of UiNodeFieldMaxSizeY: node.maxSize.y
  of UiNodeFieldCursorX: node.cursor.x
  of UiNodeFieldCursorY: node.cursor.y
  of UiNodeFieldContentExtentX: node.contentExtent.x
  of UiNodeFieldContentExtentY: node.contentExtent.y
  of UiNodeFieldStylePaddingX:
    let s = layoutPtr(frame, node); if s != nil: s.paddingX else: 0.0'f32
  of UiNodeFieldStylePaddingY:
    let s = layoutPtr(frame, node); if s != nil: s.paddingY else: 0.0'f32
  of UiNodeFieldStyleBorderWidth:
    let s = layoutPtr(frame, node); if s != nil: s.borderWidth else: 0.0'f32
  of UiNodeFieldStyleCornerRadius:
    let s = layoutPtr(frame, node); if s != nil: s.cornerRadius else: 0.0'f32
  of UiNodeFieldStyleFillColorR:
    let s = layoutPtr(frame, node); if s != nil: s.fillColor.r else: 0.0'f32
  of UiNodeFieldStyleFillColorG:
    let s = layoutPtr(frame, node); if s != nil: s.fillColor.g else: 0.0'f32
  of UiNodeFieldStyleFillColorB:
    let s = layoutPtr(frame, node); if s != nil: s.fillColor.b else: 0.0'f32
  of UiNodeFieldStyleFillColorA:
    let s = layoutPtr(frame, node); if s != nil: s.fillColor.a else: 0.0'f32
  of UiNodeFieldStyleBorderColorR:
    let s = layoutPtr(frame, node); if s != nil: s.borderColor.r else: 0.0'f32
  of UiNodeFieldStyleBorderColorG:
    let s = layoutPtr(frame, node); if s != nil: s.borderColor.g else: 0.0'f32
  of UiNodeFieldStyleBorderColorB:
    let s = layoutPtr(frame, node); if s != nil: s.borderColor.b else: 0.0'f32
  of UiNodeFieldStyleBorderColorA:
    let s = layoutPtr(frame, node); if s != nil: s.borderColor.a else: 0.0'f32
  of UiNodeFieldStyleTextColorR:
    let s = textPtr(frame, node); if s != nil: s.textColor.r else: 0.0'f32
  of UiNodeFieldStyleTextColorG:
    let s = textPtr(frame, node); if s != nil: s.textColor.g else: 0.0'f32
  of UiNodeFieldStyleTextColorB:
    let s = textPtr(frame, node); if s != nil: s.textColor.b else: 0.0'f32
  of UiNodeFieldStyleTextColorA:
    let s = textPtr(frame, node); if s != nil: s.textColor.a else: 0.0'f32
  of UiNodeFieldGap:
    let g = gapPtr(frame, node); if g != nil: g[] else: 0.0'f32
  of UiNodeFieldAnchorTopLeftX:
    let a = anchorPtr(frame, node); if a != nil: a.topLeft.x else: 0.0'f32
  of UiNodeFieldAnchorTopLeftY:
    let a = anchorPtr(frame, node); if a != nil: a.topLeft.y else: 0.0'f32
  of UiNodeFieldAnchorBottomRightX:
    let a = anchorPtr(frame, node); if a != nil: a.bottomRight.x else: 0.0'f32
  of UiNodeFieldAnchorBottomRightY:
    let a = anchorPtr(frame, node); if a != nil: a.bottomRight.y else: 0.0'f32
  of UiNodeFieldAnchorTopLeftOffsetX:
    let a = anchorPtr(frame, node); if a != nil: a.topLeftOffset.x else: 0.0'f32
  of UiNodeFieldAnchorTopLeftOffsetY:
    let a = anchorPtr(frame, node); if a != nil: a.topLeftOffset.y else: 0.0'f32
  of UiNodeFieldAnchorBottomRightOffsetX:
    let a = anchorPtr(frame, node); if a != nil: a.bottomRightOffset.x else: 0.0'f32
  of UiNodeFieldAnchorBottomRightOffsetY:
    let a = anchorPtr(frame, node); if a != nil: a.bottomRightOffset.y else: 0.0'f32
  of UiNodeFieldAnchorPivotX:
    let a = anchorPtr(frame, node); if a != nil: a.pivot.x else: 0.0'f32
  of UiNodeFieldAnchorPivotY:
    let a = anchorPtr(frame, node); if a != nil: a.pivot.y else: 0.0'f32
  of UiNodeFieldAnchoredOffsetX:
    let a = anchorPtr(frame, node); if a != nil: a.offset.x else: 0.0'f32
  of UiNodeFieldAnchoredOffsetY:
    let a = anchorPtr(frame, node); if a != nil: a.offset.y else: 0.0'f32
  of UiNodeFieldTransformOffsetX:
    let t = transformPtr(frame, node); if t != nil: t.offset.x else: 0.0'f32
  of UiNodeFieldTransformOffsetY:
    let t = transformPtr(frame, node); if t != nil: t.offset.y else: 0.0'f32
  of UiNodeFieldTransformRotation:
    let t = transformPtr(frame, node); if t != nil: t.rotation else: 0.0'f32
  of UiNodeFieldTransformScaleX:
    let t = transformPtr(frame, node); if t != nil: t.scale.x else: 1.0'f32
  of UiNodeFieldTransformScaleY:
    let t = transformPtr(frame, node); if t != nil: t.scale.y else: 1.0'f32
  of UiNodeFieldTransformPivotX:
    let t = transformPtr(frame, node); if t != nil: t.pivot.x else: 0.5'f32
  of UiNodeFieldTransformPivotY:
    let t = transformPtr(frame, node); if t != nil: t.pivot.y else: 0.5'f32

proc setAnimatedFieldValue(b: var UiBuilder, node: var UiNode, fieldOffset: UiNodeFloatField, value: float32) {.inline.} =
  case fieldOffset
  of UiNodeFieldPosX: node.pos.x = value
  of UiNodeFieldPosY: node.pos.y = value
  of UiNodeFieldSizeX: node.size.x = value
  of UiNodeFieldSizeY: node.size.y = value
  of UiNodeFieldMinSizeX: node.minSize.x = value
  of UiNodeFieldMinSizeY: node.minSize.y = value
  of UiNodeFieldMaxSizeX: node.maxSize.x = value
  of UiNodeFieldMaxSizeY: node.maxSize.y = value
  of UiNodeFieldCursorX: node.cursor.x = value
  of UiNodeFieldCursorY: node.cursor.y = value
  of UiNodeFieldContentExtentX: node.contentExtent.x = value
  of UiNodeFieldContentExtentY: node.contentExtent.y = value
  of UiNodeFieldStylePaddingX: b.ensureNodeStyle(node.addr).paddingX = value
  of UiNodeFieldStylePaddingY: b.ensureNodeStyle(node.addr).paddingY = value
  of UiNodeFieldStyleBorderWidth: b.ensureNodeStyle(node.addr).borderWidth = value
  of UiNodeFieldStyleCornerRadius: b.ensureNodeStyle(node.addr).cornerRadius = value
  of UiNodeFieldStyleFillColorR: b.ensureNodeStyle(node.addr).fillColor.r = value
  of UiNodeFieldStyleFillColorG: b.ensureNodeStyle(node.addr).fillColor.g = value
  of UiNodeFieldStyleFillColorB: b.ensureNodeStyle(node.addr).fillColor.b = value
  of UiNodeFieldStyleFillColorA: b.ensureNodeStyle(node.addr).fillColor.a = value
  of UiNodeFieldStyleBorderColorR: b.ensureNodeStyle(node.addr).borderColor.r = value
  of UiNodeFieldStyleBorderColorG: b.ensureNodeStyle(node.addr).borderColor.g = value
  of UiNodeFieldStyleBorderColorB: b.ensureNodeStyle(node.addr).borderColor.b = value
  of UiNodeFieldStyleBorderColorA: b.ensureNodeStyle(node.addr).borderColor.a = value
  of UiNodeFieldStyleTextColorR: b.ensureNodeText(node.addr).textColor.r = value
  of UiNodeFieldStyleTextColorG: b.ensureNodeText(node.addr).textColor.g = value
  of UiNodeFieldStyleTextColorB: b.ensureNodeText(node.addr).textColor.b = value
  of UiNodeFieldStyleTextColorA: b.ensureNodeText(node.addr).textColor.a = value
  of UiNodeFieldGap: b.ensureNodeGap(node.addr) = value
  of UiNodeFieldAnchorTopLeftX: b.ensureNodeAnchor(node.addr).topLeft.x = value
  of UiNodeFieldAnchorTopLeftY: b.ensureNodeAnchor(node.addr).topLeft.y = value
  of UiNodeFieldAnchorBottomRightX: b.ensureNodeAnchor(node.addr).bottomRight.x = value
  of UiNodeFieldAnchorBottomRightY: b.ensureNodeAnchor(node.addr).bottomRight.y = value
  of UiNodeFieldAnchorTopLeftOffsetX: b.ensureNodeAnchor(node.addr).topLeftOffset.x = value
  of UiNodeFieldAnchorTopLeftOffsetY: b.ensureNodeAnchor(node.addr).topLeftOffset.y = value
  of UiNodeFieldAnchorBottomRightOffsetX: b.ensureNodeAnchor(node.addr).bottomRightOffset.x = value
  of UiNodeFieldAnchorBottomRightOffsetY: b.ensureNodeAnchor(node.addr).bottomRightOffset.y = value
  of UiNodeFieldAnchorPivotX: b.ensureNodeAnchor(node.addr).pivot.x = value
  of UiNodeFieldAnchorPivotY: b.ensureNodeAnchor(node.addr).pivot.y = value
  of UiNodeFieldAnchoredOffsetX: b.ensureNodeAnchor(node.addr).offset.x = value
  of UiNodeFieldAnchoredOffsetY: b.ensureNodeAnchor(node.addr).offset.y = value
  of UiNodeFieldTransformOffsetX: b.ensureNodeTransform(node.addr).offset.x = value
  of UiNodeFieldTransformOffsetY: b.ensureNodeTransform(node.addr).offset.y = value
  of UiNodeFieldTransformRotation: b.ensureNodeTransform(node.addr).rotation = value
  of UiNodeFieldTransformScaleX: b.ensureNodeTransform(node.addr).scale.x = value
  of UiNodeFieldTransformScaleY: b.ensureNodeTransform(node.addr).scale.y = value
  of UiNodeFieldTransformPivotX: b.ensureNodeTransform(node.addr).pivot.x = value
  of UiNodeFieldTransformPivotY: b.ensureNodeTransform(node.addr).pivot.y = value

proc syncVirtualTreeFromFrame*(b: var UiBuilder, v: var UiVirtualTree, frameNodeIdx: int, baseStyle, baseGap, baseAnchor, baseTransform: int) {.inline.} =
  ## Copy the animated float fields and side-array data of the inserted frame node
  ## back into the stored virtual node so it carries the updated values next frame.
  if frameNodeIdx < 0 or frameNodeIdx >= b.frame.nodes.len:
    return
  let fn = b.frame.nodes[frameNodeIdx].addr
  v.nodes[0].pos = fn.pos
  v.nodes[0].size = fn.size
  v.nodes[0].minSize = fn.minSize
  v.nodes[0].maxSize = fn.maxSize
  v.nodes[0].cursor = fn.cursor
  v.nodes[0].contentExtent = fn.contentExtent
  if fn.styleIndex != 0'u16:
    let local = int(fn.styleIndex) - baseStyle
    let slot = int(fn.styleIndex) - 1
    if local >= 1:
      if v.styles.len < local: v.styles.setLen(local)
      v.styles[local - 1] = b.frame.styles[slot]
      v.nodes[0].styleIndex = uint16(local)
  if fn.gapIndex != 0'u16:
    let local = int(fn.gapIndex) - baseGap
    let slot = int(fn.gapIndex) - 1
    if local >= 1:
      if v.gaps.len < local: v.gaps.setLen(local)
      v.gaps[local - 1] = b.frame.gaps[slot]
      v.nodes[0].gapIndex = uint16(local)
  if fn.anchorIndex != 0'u16:
    let local = int(fn.anchorIndex) - baseAnchor
    let slot = int(fn.anchorIndex) - 1
    if local >= 1:
      if v.anchors.len < local: v.anchors.setLen(local)
      v.anchors[local - 1] = b.frame.anchors[slot]
      v.nodes[0].anchorIndex = uint16(local)
  if fn.transformIndex != 0'u16:
    let local = int(fn.transformIndex) - baseTransform
    let slot = int(fn.transformIndex) - 1
    if local >= 1:
      if v.transforms.len < local: v.transforms.setLen(local)
      v.transforms[local - 1] = b.frame.transforms[slot]
      v.nodes[0].transformIndex = uint16(local)

proc findAnimationIndex(b: UiBuilder, nodeId: UiNodeId): int {.inline.} =
  for i in 0 ..< b.animations.len:
    if b.animations[i].nodeId == nodeId:
      return i
  -1

proc resolveAnimationIndex(
    b: var UiBuilder,
    nodeId: UiNodeId,
    allowCreate: bool,
): int =
  let idx = b.findAnimationIndex(nodeId)
  if idx >= 0:
    return idx

  if not allowCreate:
    return -1

  b.animations.add UiAnimation(
    nodeId: nodeId,
    fields: @[],
    unchangedFrames: 0,
  )
  b.animations.high

proc nextFloatFieldOffset(baseFieldOffset: UiNodeFloatField, componentIndex: int): UiNodeFloatField {.inline.} =
  baseFieldOffset.succ(componentIndex)

proc findAnimationFieldIndex(anim: UiAnimation, fieldOffset: UiNodeFloatField): int {.inline.} =
  for i in 0 ..< anim.fields.len:
    if anim.fields[i].fieldOffset == fieldOffset:
      return i
  -1

proc animationCurrentValue(frame: UiFrame, anim: UiAnimation, node: UiNode, fieldOffset: UiNodeFloatField): float32 {.inline.} =
  let fieldIdx = findAnimationFieldIndex(anim, fieldOffset)
  if fieldIdx >= 0:
    return anim.fields[fieldIdx].currentValue
  getAnimatedFieldValue(frame, node, fieldOffset)

proc previousAnimationFieldStartValue(
    frame: UiFrame,
    anim: UiAnimation,
    nodeId: UiNodeId,
    fieldOffset: UiNodeFloatField,
): tuple[hasValue: bool, value: float32] {.inline.} =
  let prevIdx = findNodeIndexById(frame.nodes, nodeId)
  if prevIdx < 0:
    return (false, 0.0'f32)

  let _ = anim
  (true, getAnimatedFieldValue(frame, frame.nodes[prevIdx], fieldOffset))

proc applyAnimatedFieldTarget(
    anim: var UiAnimation,
    node: UiNode,
    fieldOffset: UiNodeFloatField,
    targetValue: float32,
    speed: float32,
    touchedFrame: uint64,
    initializeCurrentValue = false,
    initialCurrentValue = 0.0'f32,
): float32 =
  var fieldIdx = findAnimationFieldIndex(anim, fieldOffset)

  if fieldIdx < 0:
    let startValue = if initializeCurrentValue: initialCurrentValue else: targetValue
    anim.fields.add UiFieldAnimation(
      # First observation should not introduce a one-frame lag.
      currentValue: startValue,
      targetValue: targetValue,
      speed: max(0.0'f32, speed),
      fieldOffset: fieldOffset,
      touchedFrame: touchedFrame,
    )
    fieldIdx = anim.fields.high

  let field = anim.fields[fieldIdx].addr
  field.targetValue = targetValue
  field.speed = max(0.0'f32, speed)
  field.touchedFrame = touchedFrame

  if field.speed <= 0.0'f32:
    field.currentValue = targetValue

  field.currentValue

proc animateDelayed*(b: var UiBuilder, nodeIdx: int): var UiBuilder {.discardable.} =
  ## Schedule animation application for the node at nodeIdx to run during flushDeferredNodes.
  if nodeIdx < 0 or nodeIdx >= b.frame.nodes.len:
    return b

  b.nodes[nodeIdx].flags.incl AnimateDelayed

  b.deferredNodes.add UiDeferredNode(
    nodeIdx: nodeIdx,
    buildProc: deferredAnimationBuildProc,
    userData: 0,
  )
  b

proc animateDelayed*(b: var UiBuilder): var UiBuilder {.discardable.} =
  ## Schedule animation application for the current node to run during flushDeferredNodes.
  if b.stack.len <= 0:
    return b
  b.animateDelayed(b.stack[^1])

proc absoluteNodePos*(b: UiBuilder, idx: int): Vec2 =
  ## Returns the absolute position of the node at idx in the current frame.
  result = vec2(0.0'f32, 0.0'f32)
  var current = idx
  while current >= 0 and current < b.frame.nodes.len:
    let n = b.frame.nodes[current].addr
    result += n.pos
    let parentIdx = int(n.parent)
    if parentIdx >= 0 and parentIdx < b.frame.nodes.len:
      let parentNode = b.frame.nodes[parentIdx].addr
      if parentNode.styleIndex > 0:
        let si = int(parentNode.styleIndex) - 1
        if si < b.frame.styles.len:
          result += vec2(b.frame.styles[si].paddingX, b.frame.styles[si].paddingY)
    current = parentIdx

proc absoluteNodePosPrev*(b: var UiBuilder, nodeId: UiNodeId, indexHint: int = -1): Vec2 =
  ## Returns the absolute position of the node in the previous frame
  result = vec2(0.0'f32, 0.0'f32)
  var current = b.previousNodeIndex(nodeId, indexHint)
  while current >= 0 and current < b.previousFrame.nodes.len:
    let n = b.previousFrame.nodes[current].addr
    result += n.pos
    let parentIdx = int(n.parent)
    if parentIdx >= 0 and parentIdx < b.previousFrame.nodes.len:
      let parentNode = b.previousFrame.nodes[parentIdx].addr
      if parentNode.styleIndex > 0:
        let si = int(parentNode.styleIndex) - 1
        if si < b.previousFrame.styles.len:
          result += vec2(b.previousFrame.styles[si].paddingX, b.previousFrame.styles[si].paddingY)
    current = parentIdx

proc applyDeferredAnimationTracks(b: var UiBuilder, nodeIdx: int, sizeOnly: bool = false) =
  prof("applyDeferredAnimationTracks")
  if nodeIdx < 0 or nodeIdx >= b.frame.nodes.len:
    return

  var node = b.frame.nodes[nodeIdx].addr
  b.traceEvent(node.id, "applyDeferredAnimationTracks ")
  let oldSize = node.size
  let animIdx = b.findAnimationIndex(node.id)
  if animIdx < 0:
    return

  let anim = b.animations[animIdx].addr

  let prevIdx = b.previousNodeIndex(node.id, nodeIdx)
  if prevIdx < 0:
    return

  # Detect parent change and compute recalculation for position fields.
  var parentChanged = false
  var newParentLocalOffset = vec2(0.0'f32, 0.0'f32)
  if not sizeOnly:
    let prevParentIdx = int(b.previousFrame.nodes[prevIdx].parent)
    if node.parent >= 0 and prevParentIdx >= 0 and
        node.parent < b.frame.nodes.len and prevParentIdx < b.previousFrame.nodes.len:
      let curParentId = b.frame.nodes[node.parent].id
      let prevParentId = b.previousFrame.nodes[prevParentIdx].id
      if curParentId != prevParentId:
        parentChanged = true
        # Compute absolute position of node in previous frame.
        let nodeAbsPrev = b.absoluteNodePosPrev(node.id, nodeIdx)
        # Find new parent in the previous frame to compute its absolute position.
        let newParentPrevIdx = b.previousNodeIndex(curParentId)
        if newParentPrevIdx >= 0:
          let newParentAbsPrev = b.absoluteNodePosPrev(curParentId, newParentPrevIdx)
          # local = absolute(node) - absolute(newParent) - newParent.padding
          let newParentPrevNode = b.previousFrame.nodes[newParentPrevIdx].addr
          var newParentPadX = 0.0'f32
          var newParentPadY = 0.0'f32
          if newParentPrevNode.styleIndex > 0:
            let si = int(newParentPrevNode.styleIndex) - 1
            if si < b.previousFrame.styles.len:
              newParentPadX = b.previousFrame.styles[si].paddingX
              newParentPadY = b.previousFrame.styles[si].paddingY
          newParentLocalOffset = vec2(
            nodeAbsPrev.x - newParentAbsPrev.x - newParentPadX,
            nodeAbsPrev.y - newParentAbsPrev.y - newParentPadY,
          )
        else:
          # New parent didn't exist in previous frame; skip animation for pos fields.
          parentChanged = false

  var hasActiveField = false
  let animationTick = max(0.0'f32, b.frameCtx.animationTick)
  let animationSpeedScale = max(0.0'f32, b.animationSpeed)
  let currentFrame = b.frameCtx.input.frameIndex
  for i in 0 ..< anim.fields.len:
    let field = anim.fields[i].addr
    if sizeOnly and field.fieldOffset != UiNodeFieldSizeX and field.fieldOffset != UiNodeFieldSizeY:
      continue
    let nodeValue = getAnimatedFieldValue(b.frame, node[], field.fieldOffset)
    if field.touchedFrame != currentFrame:
      field.currentValue = nodeValue
      field.targetValue = nodeValue
      continue

    var previousStart = getAnimatedFieldValue(b.previousFrame, b.previousFrame.nodes[prevIdx], field.fieldOffset)
    if parentChanged:
      case field.fieldOffset
      of UiNodeFieldPosX:
        previousStart = newParentLocalOffset.x
      of UiNodeFieldPosY:
        previousStart = newParentLocalOffset.y
      else:
        discard
    let blend = clamp(field.speed * animationSpeedScale * animationTick, 0.0'f32, 1.0'f32)
    field.currentValue = previousStart + (nodeValue - previousStart) * blend
    field.targetValue = nodeValue
    if abs(nodeValue - field.currentValue) <= 0.001'f32:
      field.currentValue = nodeValue
    else:
      hasActiveField = true
    setAnimatedFieldValue(b, node[], field.fieldOffset, field.currentValue)

  if hasActiveField:
    anim[].unchangedFrames = 0
  b.clampNodeSize(node)
  if not sizeOnly and oldSize != node.size:
    discard b.postProcessChildren(nodeIdx)

proc deferredAnimationBuildProc(b: var UiBuilder, nodeIdx: int, userData: int) {.nimcall.} =
  let _ = userData
  if AnimateDelayed in b.nodes[nodeIdx].flags:
    b.applyDeferredAnimationTracks(nodeIdx)

proc deferredPostProcessBuildProc(b: var UiBuilder, nodeIdx: int, userData: int) {.nimcall.} =
  let _ = userData
  discard b.postProcessChildren(nodeIdx)

proc setAnimatedField(b: var UiBuilder, nodeIdx: int, fieldOffset: UiNodeFloatField, targetValue: float32, speed = DefaultAnimationSpeed): float32 =
  if nodeIdx < 0 or nodeIdx >= b.frame.nodes.len:
    return targetValue

  let node = b.frame.nodes[nodeIdx].addr
  if not b.configuringAnimationStack[nodeIdx]:
    return targetValue

  let animIdx = b.resolveAnimationIndex(node.id, b.animationTriggerStack[nodeIdx])
  if animIdx >= 0:
    let anim = b.animations[animIdx].addr
    let nodeValueBefore = animationCurrentValue(b.frame, anim[], node[], fieldOffset)
    var initializeCurrentValue = false
    var initialCurrentValue = nodeValueBefore
    if findAnimationFieldIndex(anim[], fieldOffset) < 0:
      let previousStart = previousAnimationFieldStartValue(b.previousFrame, anim[], node.id, fieldOffset)
      if previousStart.hasValue:
        initializeCurrentValue = true
        initialCurrentValue = previousStart.value
    let animatedValue = anim[].applyAnimatedFieldTarget(
      node[],
      fieldOffset,
      targetValue,
      speed,
      b.frameCtx.input.frameIndex,
      initializeCurrentValue,
      initialCurrentValue,
    )
    when defined(debugLogUiAnimation):
      let logLine = "ui.anim.set" &
        " node='" & nodeDebugName(node[]) & "'" &
        " id=" & $nodeIdValue(node.id) &
        " field=" & $fieldOffset &
        " nodeBefore=" & fmt2(nodeValueBefore) &
        " target=" & fmt2(targetValue) &
        " current=" & fmt2(animatedValue) &
        " speed=" & fmt2(max(0.0'f32, speed))
      debugLog(logLine)
    return animatedValue

  else:
    when defined(debugLogUiAnimation):
      let logLine = "ui.anim.set.skip" &
        " node='" & nodeDebugName(node[]) & "'" &
        " id=" & $nodeIdValue(node.id) &
        " field=" & $fieldOffset &
        " reason=no-animation-state" &
        " target=" & fmt2(targetValue)
      debugLog(logLine)
    return targetValue

proc setAnimatedField[T](
    b: var UiBuilder,
    nodeIdx: int,
    firstFieldOffset: UiNodeFloatField,
    targetValue: T,
    speed = DefaultAnimationSpeed,
): T =
  if nodeIdx < 0 or nodeIdx >= b.frame.nodes.len:
    return targetValue

  let node = b.frame.nodes[nodeIdx].addr
  if not b.configuringAnimationStack[nodeIdx]:
    return targetValue

  let animIdx = b.resolveAnimationIndex(node.id, b.animationTriggerStack[nodeIdx])
  if animIdx < 0:
    return targetValue
  let anim = b.animations[animIdx].addr

  when T is Vec2:
    let target = cast[Vec2](targetValue)
    let xOffset = nextFloatFieldOffset(firstFieldOffset, 0)
    let yOffset = nextFloatFieldOffset(firstFieldOffset, 1)
    let xCurrentBefore = animationCurrentValue(b.frame, anim[], node[], xOffset)
    let yCurrentBefore = animationCurrentValue(b.frame, anim[], node[], yOffset)
    var initX = false
    var initY = false
    var prevX = xCurrentBefore
    var prevY = yCurrentBefore
    if findAnimationFieldIndex(anim[], xOffset) < 0:
      let previousX = previousAnimationFieldStartValue(b.previousFrame, anim[], node.id, xOffset)
      if previousX.hasValue:
        initX = true
        prevX = previousX.value
    if findAnimationFieldIndex(anim[], yOffset) < 0:
      let previousY = previousAnimationFieldStartValue(b.previousFrame, anim[], node.id, yOffset)
      if previousY.hasValue:
        initY = true
        prevY = previousY.value
    result = vec2(
      anim[].applyAnimatedFieldTarget(node[], xOffset, target.x, speed, b.frameCtx.input.frameIndex, initX, prevX),
      anim[].applyAnimatedFieldTarget(node[], yOffset, target.y, speed, b.frameCtx.input.frameIndex, initY, prevY),
    )
  elif T is UiColor:
    let target = cast[UiColor](targetValue)
    let rOffset = nextFloatFieldOffset(firstFieldOffset, 0)
    let gOffset = nextFloatFieldOffset(firstFieldOffset, 1)
    let bOffset = nextFloatFieldOffset(firstFieldOffset, 2)
    let aOffset = nextFloatFieldOffset(firstFieldOffset, 3)
    let rCurrentBefore = animationCurrentValue(b.frame, anim[], node[], rOffset)
    let gCurrentBefore = animationCurrentValue(b.frame, anim[], node[], gOffset)
    let bCurrentBefore = animationCurrentValue(b.frame, anim[], node[], bOffset)
    let aCurrentBefore = animationCurrentValue(b.frame, anim[], node[], aOffset)
    var initR = false
    var initG = false
    var initB = false
    var initA = false
    var prevR = rCurrentBefore
    var prevG = gCurrentBefore
    var prevB = bCurrentBefore
    var prevA = aCurrentBefore
    if findAnimationFieldIndex(anim[], rOffset) < 0:
      let previousR = previousAnimationFieldStartValue(b.previousFrame, anim[], node.id, rOffset)
      if previousR.hasValue:
        initR = true
        prevR = previousR.value
    if findAnimationFieldIndex(anim[], gOffset) < 0:
      let previousG = previousAnimationFieldStartValue(b.previousFrame, anim[], node.id, gOffset)
      if previousG.hasValue:
        initG = true
        prevG = previousG.value
    if findAnimationFieldIndex(anim[], bOffset) < 0:
      let previousB = previousAnimationFieldStartValue(b.previousFrame, anim[], node.id, bOffset)
      if previousB.hasValue:
        initB = true
        prevB = previousB.value
    if findAnimationFieldIndex(anim[], aOffset) < 0:
      let previousA = previousAnimationFieldStartValue(b.previousFrame, anim[], node.id, aOffset)
      if previousA.hasValue:
        initA = true
        prevA = previousA.value
    result = UiColor(
      r: anim[].applyAnimatedFieldTarget(node[], rOffset, target.r, speed, b.frameCtx.input.frameIndex, initR, prevR),
      g: anim[].applyAnimatedFieldTarget(node[], gOffset, target.g, speed, b.frameCtx.input.frameIndex, initG, prevG),
      b: anim[].applyAnimatedFieldTarget(node[], bOffset, target.b, speed, b.frameCtx.input.frameIndex, initB, prevB),
      a: anim[].applyAnimatedFieldTarget(node[], aOffset, target.a, speed, b.frameCtx.input.frameIndex, initA, prevA),
    )
  else:
    {.error: "Unsupported animated composite type".}

template assignAnimatedField(b: var UiBuilder, destination: untyped,
    nodeIdx, fieldOffset, value: untyped) =
  block:
    let animatedValue = b.setAnimatedField(nodeIdx, fieldOffset, value)
    destination = animatedValue

proc beginAnimation*(b: var UiBuilder, trigger = true) =
  ## Begin an animation block. When trigger is true, new animation tracks are created on first use.
  let idx = b.stack[^1]
  b.configuringAnimationStack[idx] = true
  b.animationTriggerStack[idx] = trigger

proc endAnimation*(b: var UiBuilder) =
  ## End an animation block. Steps all animation tracks toward their targets using the blend factor.
  let idx = b.stack[^1]
  let node = b.frame.nodes[idx].addr
  let animIdx = b.findAnimationIndex(node.id)
  if animIdx >= 0:
    let anim = b.animations[animIdx].addr
    var hasActiveField = false
    when defined(debugLogUiAnimation):
      let logLine = "ui.anim.end.begin" &
        " node='" & nodeDebugName(node[]) & "'" &
        " id=" & $nodeIdValue(node.id) &
        " fields=" & $anim.fields.len
      debugLog(logLine)
    let animationTick = max(0.0'f32, b.frameCtx.animationTick)
    let animationSpeedScale = max(0.0'f32, b.animationSpeed)
    for i in 0 ..< anim.fields.len:
      let field = anim.fields[i].addr
      let nodeValue = getAnimatedFieldValue(b.frame, node[], field.fieldOffset)
      let currentBefore = field.currentValue
      let targetBefore {.used.} = field.targetValue
      # If a non-animating field was changed externally this frame (layout/fill),
      # keep that value instead of restoring a stale target.
      if abs(nodeValue - field.currentValue) > 0.0001'f32:
        field.currentValue = nodeValue
        field.targetValue = nodeValue
        if abs(field.currentValue - currentBefore) > 0.0001'f32:
          hasActiveField = true
        when defined(debugLogUiAnimation):
          let logLine = "ui.anim.end.sync" &
            " node='" & nodeDebugName(node[]) & "'" &
            " id=" & $nodeIdValue(node.id) &
            " field=" & $field.fieldOffset &
            " nodeValue=" & fmt2(nodeValue) &
            " currentBefore=" & fmt2(currentBefore) &
            " targetBefore=" & fmt2(targetBefore) &
            " currentAfter=" & fmt2(field.currentValue)
          debugLog(logLine)
        continue

      let blend = clamp(field.speed * animationSpeedScale * animationTick, 0.0'f32, 1.0'f32)
      field.currentValue = field.currentValue + (field.targetValue - field.currentValue) * blend
      if abs(field.targetValue - field.currentValue) <= 0.001'f32:
        field.currentValue = field.targetValue
      else:
        hasActiveField = true
      setAnimatedFieldValue(b, node[], field.fieldOffset, field.currentValue)
      when defined(debugLogUiAnimation):
        let logLine = "ui.anim.end.step" &
          " node='" & nodeDebugName(node[]) & "'" &
          " id=" & $nodeIdValue(node.id) &
          " field=" & $field.fieldOffset &
          " nodeBefore=" & fmt2(nodeValue) &
          " currentBefore=" & fmt2(currentBefore) &
          " target=" & fmt2(targetBefore) &
          " blend=" & fmt2(blend) &
          " currentAfter=" & fmt2(field.currentValue)
        debugLog(logLine)
    if hasActiveField:
      anim[].unchangedFrames = 0
    b.clampNodeSize(node)

  b.configuringAnimationStack[idx] = false
  b.animationTriggerStack[idx] = true

template animate*(b: var UiBuilder, body: untyped): untyped =
  ## Shorthand for beginAnimation(true), body, endAnimation(). Animations are triggered.
  b.beginAnimation(true)
  body
  b.endAnimation()

template animate*(b: var UiBuilder, trigger: bool, body: untyped): untyped =
  ## Shorthand for beginAnimation(trigger), body, endAnimation().
  b.beginAnimation(trigger)
  body
  b.endAnimation()

proc applyAnchoredLayoutToChildX(b: var UiBuilder, parentIdx, childIdx: int) =
  if parentIdx < 0 or parentIdx >= b.frame.nodes.len:
    return
  if childIdx < 0 or childIdx >= b.frame.nodes.len:
    return

  let parent = b.frame.nodes[parentIdx].addr
  let child = b.frame.nodes[childIdx].addr
  if not isAnchoredLayoutX(child[]):
    return

  let nodeAnchor = b.nodeAnchor(child)
  let contentW = max(0.0'f32, parent.size.x - b.nodeStyle(parent).paddingX * 2)
  let anchorTopLeft = clamp(nodeAnchor.topLeft, vec2(0.0'f32, 0.0'f32), vec2(1.0'f32, 1.0'f32))
  let anchorBottomRight = clamp(nodeAnchor.bottomRight, vec2(0.0'f32, 0.0'f32), vec2(1.0'f32, 1.0'f32))
  let anchorMinPx = contentW * anchorTopLeft.x + nodeAnchor.topLeftOffset.x
  let anchorMaxPx = contentW * anchorBottomRight.x + nodeAnchor.bottomRightOffset.x
  let pivot = clamp(nodeAnchor.pivot, vec2(0.0'f32, 0.0'f32), vec2(1.0'f32, 1.0'f32))

  let anchorSpanX = max(0.0'f32, anchorMaxPx - anchorMinPx)
  if anchorSpanX != 0:
    child.size.x = anchorSpanX
    if SizeXKnown in parent.flags:
      child.flags.incl SizeXKnown
    b.clampNodeSize(child)
  child.pos.x = anchorMinPx - child.size.x * pivot.x

proc applyAnchoredLayoutToChildY(b: var UiBuilder, parentIdx, childIdx: int) =
  if parentIdx < 0 or parentIdx >= b.frame.nodes.len:
    return
  if childIdx < 0 or childIdx >= b.frame.nodes.len:
    return

  let parent = b.frame.nodes[parentIdx].addr
  let child = b.frame.nodes[childIdx].addr
  if not isAnchoredLayoutY(child[]):
    return

  let nodeAnchor = b.nodeAnchor(child)
  let contentH = max(0.0'f32, parent.size.y - b.nodeStyle(parent).paddingY * 2)
  let anchorTopLeft = clamp(nodeAnchor.topLeft, vec2(0.0'f32, 0.0'f32), vec2(1.0'f32, 1.0'f32))
  let anchorBottomRight = clamp(nodeAnchor.bottomRight, vec2(0.0'f32, 0.0'f32), vec2(1.0'f32, 1.0'f32))
  let anchorMinPx = contentH * anchorTopLeft.y + nodeAnchor.topLeftOffset.y
  let anchorMaxPx = contentH * anchorBottomRight.y + nodeAnchor.bottomRightOffset.y
  let pivot = clamp(nodeAnchor.pivot, vec2(0.0'f32, 0.0'f32), vec2(1.0'f32, 1.0'f32))

  let anchorSpanY = max(0.0'f32, anchorMaxPx - anchorMinPx)
  if anchorSpanY != 0:
    child.size.y = anchorSpanY
    if SizeYKnown in parent.flags:
      child.flags.incl SizeYKnown
    b.clampNodeSize(child)
  child.pos.y = anchorMinPx - child.size.y * pivot.y

proc applyImmediateFillFromParent(b: var UiBuilder, idx: int) =
  if idx < 0 or idx >= b.frame.nodes.len:
    return

  let parentIdx = b.frame.nodes[idx].parent
  if parentIdx < 0:
    return

  let p = b.frame.nodes[parentIdx].addr
  let n = b.frame.nodes[idx].addr
  let nodeStyle = b.nodeStyle(p)
  let contentW = max(0.0'f32, p.size.x - nodeStyle.paddingX * 2)
  let contentH = max(0.0'f32, p.size.y - nodeStyle.paddingY * 2)
  let reverseX = isReverseLayout(p.flags) and isHorizontalLayout(p.flags)
  let reverseY = isReverseLayout(p.flags) and isVerticalLayout(p.flags)
  let remainingW =
    if reverseX:
      max(0.0'f32, n.pos.x)
    else:
      max(0.0'f32, contentW - n.pos.x)
  let remainingH =
    if reverseY:
      max(0.0'f32, n.pos.y)
    else:
      max(0.0'f32, contentH - n.pos.y)

  if SizeXKnown in p.flags:
    if FillX in n.flags:
      n.size.x = remainingW
      n.flags.incl SizeXKnown
  if SizeYKnown in p.flags:
    if FillY in n.flags:
      n.size.y = remainingH
      n.flags.incl SizeYKnown

  b.clampNodeSize(n)

proc contentSize*(b: var UiBuilder, n: ptr UiNode): Vec2 {.raises: [].} =
  ## Compute the total content size of a node including text, padding, and child content extent.
  let textSize = b.cachedMeasuredTextSize(n)
  result = vec2()

  let nodeStyle = b.nodeStyle(n)
  result.x = max(textSize.x + nodeStyle.paddingX * 2, n.contentExtent.x + nodeStyle.paddingX * 2)
  result.y = max(textSize.y + nodeStyle.paddingY * 2, n.contentExtent.y + nodeStyle.paddingY * 2)

proc updateNodeFit*(b: var UiBuilder, n: ptr UiNode) =
  ## Resize the node to fit its text and child content if FitX/Y flags are set.
  if FitX in n.flags or FitY in n.flags:
    let textSize = b.cachedMeasuredTextSize(n)

    if FitX in n.flags:
      let nodeStyle = b.nodeStyle(n)
      n.size.x = max(textSize.x + nodeStyle.paddingX * 2, n.contentExtent.x + nodeStyle.paddingX * 2)

    if FitY in n.flags:
      let nodeStyle = b.nodeStyle(n)
      n.size.y = max(textSize.y + nodeStyle.paddingY * 2, n.contentExtent.y + nodeStyle.paddingY * 2)

  b.clampNodeSize(n)

proc updateNodeFit*(b: var UiBuilder, idx: int) =
  ## Resize the node at idx to fit its content if FitX/Y flags are set.
  b.updateNodeFit(b.frame.nodes[idx].addr)

proc updateParentAfterChildEnd(b: var UiBuilder, child: ptr UiNode) =
  let parentIdx = child.parent
  if parentIdx < 0:
    return

  let parent = b.frame.nodes[parentIdx].addr
  let parentFitXEnabled = FitX in parent.flags
  let parentFitYEnabled = FitY in parent.flags

  if AlignCenter in child.flags:
    parent.flags.incl PostProcessChildren
  if parentFitXEnabled and (FillX in child.flags or AlignCenter in child.flags or isAnchoredLayoutX(child[])):
    parent.flags.incl PostProcessChildren
  if parentFitYEnabled and (FillY in child.flags or AlignCenter in child.flags or isAnchoredLayoutY(child[])):
    parent.flags.incl PostProcessChildren

  if isReverseLayout(parent.flags):
    if isHorizontalLayout(parent.flags) and parentFitXEnabled and not (FillX in child.flags):
      parent.flags.incl PostProcessChildren
    if isVerticalLayout(parent.flags) and parentFitYEnabled and not (FillY in child.flags):
      parent.flags.incl PostProcessChildren
    if isHorizontalLayout(parent.flags) and FillX in child.flags:
      parent.flags.incl PostProcessChildren
    if isVerticalLayout(parent.flags) and FillY in child.flags:
      parent.flags.incl PostProcessChildren

  if isReverseLayout(parent.flags):
    if isVerticalLayout(parent.flags):
      let newCursor = max(0.0'f32, parent.cursor.y - child.size.y)
      child.pos.y = newCursor
      parent.cursor.y = max(0.0'f32, newCursor - b.nodeGap(parent))
    elif isHorizontalLayout(parent.flags):
      let newCursor = max(0.0'f32, parent.cursor.x - child.size.x)
      child.pos.x = newCursor
      parent.cursor.x = max(0.0'f32, newCursor - b.nodeGap(parent))
    else:
      discard

  let childEndX = child.pos.x + child.size.x
  let childEndY = child.pos.y + child.size.y
  if IgnoreInContentExtent notin child.flags:
    if isReverseLayout(parent.flags) and isHorizontalLayout(parent.flags) and parentFitXEnabled:
      if parent.contentExtent.x > 0:
        parent.contentExtent.x += b.nodeGap(parent)
      parent.contentExtent.x += child.size.x
    else:
      parent.contentExtent.x = max(parent.contentExtent.x, childEndX)

    if isReverseLayout(parent.flags) and isVerticalLayout(parent.flags) and parentFitYEnabled:
      if parent.contentExtent.y > 0:
        parent.contentExtent.y += b.nodeGap(parent)
      parent.contentExtent.y += child.size.y
    else:
      parent.contentExtent.y = max(parent.contentExtent.y, childEndY)

  if not isReverseLayout(parent.flags):
    if isVerticalLayout(parent.flags):
      parent.cursor.y = max(parent.cursor.y, childEndY + b.nodeGap(parent))
    elif isHorizontalLayout(parent.flags):
      parent.cursor.x = max(parent.cursor.x, childEndX + b.nodeGap(parent))
    else:
      discard

  b.updateNodeFit(parent)

  if PostProcessChildren in b.currentNode.flags:
    parent.flags.incl PostProcessChildren

proc postProcessChildren*(b: var UiBuilder, idx: int): var UiBuilder {.discardable.} =
  ## Run layout post-processing on the node at idx: applies fill, align, anchored layout, and reverse layout.
  if idx < 0 or idx >= b.frame.nodes.len:
    return b

  let n = b.frame.nodes[idx].addr
  profd("layout")
  n.flags.incl IsPostProcessing
  n.flags.incl PostProcessChildren
  for i in 0..1:
    if PostProcessChildren notin n.flags:
      break
    n.flags.excl PostProcessChildren

    when defined(nuiDebug):
      inc n.postProcessCounter

    let nodeStyle = b.nodeStyle(n)
    let customLayoutParent = n.customLayoutIndex > 0
    var hasAnchoredChildren = false

    if customLayoutParent:
      let cl = b.frame.customLayouts[n.customLayoutIndex - 1]
      assert cl.layoutProc != nil,
        "Node has a custom layout slot without a layoutProc. " &
        "Flex/grid setters (alignItems, justifyContent, gaps, ...) require flexLayout()/gridLayout() on the node first."
      cl.layoutProc(b, idx, cl.userData)
    else:
      let contentW = max(0.0'f32, n.size.x - nodeStyle.paddingX * 2)
      let contentH = max(0.0'f32, n.size.y - nodeStyle.paddingY * 2)
      var remainingW = contentW
      var remainingH = contentH

      prof("builtinLayouts")
      for childIdx in b.children(idx):
        let child = b.frame.nodes[childIdx].addr
        let oldSize = child.size
        let anchoredX = isAnchoredLayoutX(child[])
        let anchoredY = isAnchoredLayoutY(child[])
        if anchoredX:
          hasAnchoredChildren = true
          b.applyAnchoredLayoutToChildX(idx, childIdx)
        if anchoredY:
          hasAnchoredChildren = true
          b.applyAnchoredLayoutToChildY(idx, childIdx)

        var changedSize = false

        if FillX in child.flags and not anchoredX:
          if FitX in child.flags:
            child.size.x = max(remainingW, b.contentSize(child).x)
          else:
            child.size.x = remainingW
          if SizeXKnown in n.flags:
            child.flags.incl SizeXKnown
          changedSize = true
        if FillY in child.flags and not anchoredY:
          if FitY in child.flags:
            child.size.y = max(remainingH, b.contentSize(child).y)
          else:
            child.size.y = remainingH
          if SizeYKnown in n.flags:
            child.flags.incl SizeYKnown
          changedSize = true

        if changedSize:
          b.clampNodeSize(child)

        if AlignCenter in child.flags:
          if isVerticalLayout(n.flags):
            if not anchoredX:
              child.pos.x = max(0.0'f32, (contentW - child.size.x) * 0.5'f32)
          elif isHorizontalLayout(n.flags):
            if not anchoredY:
              child.pos.y = max(0.0'f32, (contentH - child.size.y) * 0.5'f32)
          elif not hasLayout(n.flags):
            if not anchoredX:
              child.pos.x = max(0.0'f32, (contentW - child.size.x) * 0.5'f32)
            if not anchoredY:
              child.pos.y = max(0.0'f32, (contentH - child.size.y) * 0.5'f32)
          else:
            discard

        if oldSize != child.size:
          child.flags.incl SizeDirty

        if isHorizontalLayout(n.flags):
          remainingW -= child.size.x + b.nodeGap(n)
        if isVerticalLayout(n.flags):
          remainingH -= child.size.y + b.nodeGap(n)

      if isReverseLayout(n.flags):
        if isVerticalLayout(n.flags):
          var cursor = contentH
          for childIdx in b.children(idx):
            let child = b.frame.nodes[childIdx].addr
            if isAnchoredLayoutY(child[]):
              continue
            cursor = max(0.0'f32, cursor - child.size.y)
            let old = child.pos.y
            child.pos.y = cursor
            if child.pos.y != old and FillY in child.flags:
              n.flags.incl PostProcessChildren
            cursor = max(0.0'f32, cursor - b.nodeGap(n))
            if IgnoreInContentExtent notin child.flags:
              n.contentExtent.x = max(n.contentExtent.x, child.pos.x + child.size.x)
              n.contentExtent.y = max(n.contentExtent.y, child.pos.y + child.size.y)
        elif isHorizontalLayout(n.flags):
          var cursor = contentW
          for childIdx in b.children(idx):
            let child = b.frame.nodes[childIdx].addr
            if isAnchoredLayoutX(child[]):
              continue
            cursor = max(0.0'f32, cursor - child.size.x)
            let old = child.pos.x
            child.pos.x = cursor
            if child.pos.x != old and FillX in child.flags:
              n.flags.incl PostProcessChildren
            cursor = max(0.0'f32, cursor - b.nodeGap(n))
            if IgnoreInContentExtent notin child.flags:
              n.contentExtent.x = max(n.contentExtent.x, child.pos.x + child.size.x)
              n.contentExtent.y = max(n.contentExtent.y, child.pos.y + child.size.y)
        else:
          discard
      else:
        if isVerticalLayout(n.flags):
          var cursor = 0.0'f32
          for childIdx in b.children(idx):
            let child = b.frame.nodes[childIdx].addr
            if isAnchoredLayoutY(child[]):
              continue
            let old = child.pos.y
            child.pos.y = cursor
            if child.pos.y != old and FillY in child.flags:
              n.flags.incl PostProcessChildren
            cursor = max(0.0'f32, child.pos.y + child.size.y + b.nodeGap(n))
        elif isHorizontalLayout(n.flags):
          var cursor = 0.0'f32
          for childIdx in b.children(idx):
            let child = b.frame.nodes[childIdx].addr
            if isAnchoredLayoutX(child[]):
              continue
            let old = child.pos.x
            child.pos.x = cursor
            if child.pos.x != old and FillX in child.flags:
              n.flags.incl PostProcessChildren
            cursor = max(0.0'f32, child.pos.x + child.size.x + b.nodeGap(n))
        else:
          discard

    let oldContentSize = n.contentExtent
    n.contentExtent = vec2(0.0'f32, 0.0'f32)
    var childSizeChanged = false
    for childIdx in b.children(idx):
      let child = b.frame.nodes[childIdx].addr
      if SizeDirty in child.flags or PostProcessChildren in child.flags:
        child.flags.excl SizeDirty
        let oldSize = child.size
        discard b.postProcessChildren(childIdx)
        if oldSize != child.size:
          childSizeChanged = true
      if IgnoreInContentExtent notin child.flags:
        n.contentExtent.x = max(n.contentExtent.x, child.pos.x + child.size.x)
        n.contentExtent.y = max(n.contentExtent.y, child.pos.y + child.size.y)

    if childSizeChanged:
      n.flags.incl PostProcessChildren

    if oldContentSize != n.contentExtent or (WrapText in n.flags and SizeXKnown in n.flags):
      let oldSize = n.size
      b.updateNodeFit(n)
      if FitX in n.flags and FillX notin n.flags:
        n.flags.incl SizeXKnown
      if FitY in n.flags and FillY notin n.flags:
        n.flags.incl SizeYKnown
      if oldSize != n.size:
        let parentIdx = n.parent
        if parentIdx >= 0:
          let parent = b.frame.nodes[parentIdx].addr
          if IsPostProcessing in parent.flags:
            parent.flags.incl PostProcessChildren

  var flagsBits = 0'u64
  for flag in low(UiFlag) .. high(UiFlag):
    if flag in n.flags:
      flagsBits = flagsBits or (1'u64 shl ord(flag))
  # b.traceEvent(n.id, "postProcessChildren " & $flagsBits)
  if {AnimateDelayed, SizeXKnown, SizeYKnown} * n.flags == {AnimateDelayed, SizeXKnown, SizeYKnown}:
    b.traceEvent(n.id, "postProcessChildren animate")
    try:
      let oldSize = n.size
      b.applyDeferredAnimationTracks(idx, sizeOnly = true)
      n.flags.excl AnimateDelayed
      if oldSize != n.size:
        let parentIdx = n.parent
        if parentIdx >= 0:
          let parent = b.frame.nodes[parentIdx].addr
          if IsPostProcessing in parent.flags:
            parent.flags.incl PostProcessChildren
    except:
      discard

  n.flags.excl IsPostProcessing
  b

proc initCursorForLayout*(frame: UiFrame, n: ptr UiNode) =
  ## Initialize the layout cursor to the content origin (or end for reverse layouts).
  if isReverseLayout(n.flags):
    let paddingX = if n.styleIndex > 0: frame.styles[n.styleIndex - 1].paddingX else: 0.0'f32
    let paddingY = if n.styleIndex > 0: frame.styles[n.styleIndex - 1].paddingY else: 0.0'f32
    let contentW = max(0.0'f32, n.size.x - paddingX * 2)
    let contentH = max(0.0'f32, n.size.y - paddingY * 2)
    if isHorizontalLayout(n.flags):
      n.cursor = vec2(contentW, 0.0'f32)
    elif isVerticalLayout(n.flags):
      n.cursor = vec2(0.0'f32, contentH)
    elif not hasLayout(n.flags):
      n.cursor = vec2(contentW, contentH)
    else:
      discard

proc markParentForPostProcess(b: var UiBuilder) =
  if b.stack.len <= 0:
    return
  let parentIdx = b.currentNode.parent
  if parentIdx >= 0:
    b.frame.nodes[parentIdx].flags.incl PostProcessChildren

proc markForPostProcess*(b: var UiBuilder) =
  b.currentNode.flags.incl PostProcessChildren

proc alignCenter*(b: var UiBuilder): var UiBuilder {.discardable.} =
  ## Center the current node within its parent's content area. Marks parent for post-processing.
  b.currentNode.flags.incl AlignCenter
  b.markParentForPostProcess()
  b

proc noHover*(b: var UiBuilder): var UiBuilder {.discardable.} =
  ## Disable hover detection for the current node.
  b.currentNode.flags.incl NoHover
  b

proc noChildHover*(b: var UiBuilder): var UiBuilder {.discardable.} =
  ## Disable hover detection for the current nodes children.
  b.currentNode.flags.incl NoChildHover
  b

proc wantsHover*(b: var UiBuilder): var UiBuilder {.discardable.} =
  ## Opt in to a re-render on every mouse move over the current node or its descendants (e.g.
  ## when reading `input.mouse` directly). Without this, `wasHovered` (which sets
  ## `WantsHoverChanged` automatically) only re-renders when the hovered node changes.
  b.currentNode.flags.incl WantsHover
  b

proc wantsHover*(b: var UiBuilder, idx: int): var UiBuilder {.discardable.} =
  ## Like `wantsHover` for the node at `idx` in the current frame.
  b.frame.nodes[idx].flags.incl WantsHover
  b

proc wantsHoverChanged*(b: var UiBuilder): var UiBuilder {.discardable.} =
  ## Re-render when the hovered node changes to/from the current node or its descendants.
  ## `wasHovered` already does this automatically.
  b.currentNode.flags.incl WantsHoverChanged
  b

proc wantsAnyHoverChange*(b: var UiBuilder) =
  ## Re-render whenever the hovered node changes anywhere, for this frame (e.g. inspectors that
  ## reflect the hovered node). Must be called every frame it is needed.
  b.anyHoverChangeWanted = true

proc wantsHoverChanged*(b: var UiBuilder, idx: int): var UiBuilder {.discardable.} =
  ## Like `wantsHoverChanged` for the node at `idx` in the current frame.
  b.frame.nodes[idx].flags.incl WantsHoverChanged
  b

proc ignoreInContentExtent*(b: var UiBuilder): var UiBuilder {.discardable.} =
  ## Exclude the current node from its parent's accumulated content extent.
  b.currentNode.flags.incl IgnoreInContentExtent
  b

proc fill*(b: var UiBuilder, value = true): var UiBuilder {.discardable.} =
  ## Make the current node fill its parent on both axes.
  let idx = b.stack[^1]
  if value:
    b.currentNode.flags.incl FillX
    b.currentNode.flags.incl FillY
    b.applyImmediateFillFromParent(idx)
  else:
    b.currentNode.flags.excl FillX
    b.currentNode.flags.excl FillY
  b

proc fillX*(b: var UiBuilder, value = true): var UiBuilder {.discardable.} =
  ## Make the current node fill its parent on the X axis.
  let idx = b.stack[^1]
  if value:
    b.currentNode.flags.incl FillX
    b.applyImmediateFillFromParent(idx)
  else:
    b.currentNode.flags.excl FillX
  b

proc fillY*(b: var UiBuilder, value = true): var UiBuilder {.discardable.} =
  ## Make the current node fill its parent on the Y axis.
  let idx = b.stack[^1]
  if value:
    b.currentNode.flags.incl FillY
    b.applyImmediateFillFromParent(idx)
  else:
    b.currentNode.flags.excl FillY
  b

proc fitX*(b: var UiBuilder, value = true): var UiBuilder {.discardable.} =
  ## Make the current node's width automatically size to its text and child content.
  if value:
    b.currentNode.flags.incl FitX
    b.updateNodeFit(b.currentNode)
  else:
    b.currentNode.flags.excl FitX
  b

proc fitY*(b: var UiBuilder, value = true): var UiBuilder {.discardable.} =
  ## Make the current node's height automatically size to its text and child content.
  if value:
    b.currentNode.flags.incl FitY
    b.updateNodeFit(b.currentNode)
  else:
    b.currentNode.flags.excl FitY
  b

proc fit*(b: var UiBuilder, x = true, y = true): var UiBuilder {.discardable.} =
  ## Make the current node automatically size to its content on the specified axes.
  if x:
    b.currentNode.flags.incl FitX
  else:
    b.currentNode.flags.excl FitX
  if y:
    b.currentNode.flags.incl FitY
  else:
    b.currentNode.flags.excl FitY
  b.updateNodeFit(b.currentNode)
  b

proc updateFit*(b: var UiBuilder, value = 1.0'f32): var UiBuilder {.discardable.} =
  ## Re-run size-to-content calculation on the current node.
  b.updateNodeFit(b.currentNode)
  b

proc sizeToParentX*(b: var UiBuilder): var UiBuilder {.discardable.} =
  ## Size the current node's width to match its parent's content area.
  let idx = b.stack[^1]
  let parentIdx = b.frame.nodes[idx].parent
  if parentIdx < 0:
      return b

  let parent = b.frame.nodes[parentIdx].addr
  let nodeStyle = b.nodeStyle(parent)
  b.currentNode.minSize.x = parent.minSize.x - nodeStyle.paddingX * 2
  b.currentNode.maxSize.x = parent.maxSize.x - nodeStyle.paddingX * 2
  let parentHasFillX = FillX in parent.flags
  let parentHasFitX = FitX in parent.flags
  if parentHasFillX:
    discard b.fillX()
  if parentHasFitX:
    discard b.fitX()
  if not parentHasFillX and not parentHasFitX:
    discard b.fillX()
    if SizeXKnown in parent.flags:
      b.currentNode.flags.incl SizeXKnown
  b

proc sizeToParentXAnim*(b: var UiBuilder): var UiBuilder {.discardable.} =
  ## Animated version of sizeToParentX. Smoothly transitions the node's width to match its parent.
  let idx = b.stack[^1]
  let parentIdx = b.frame.nodes[idx].parent
  if parentIdx < 0:
    return b

  let parent = b.frame.nodes[parentIdx].addr
  let nodeStyle = b.nodeStyle(parent)
  assignAnimatedField(b, b.currentNode.minSize.x, idx, UiNodeFieldMinSizeX, parent.minSize.x - nodeStyle.paddingX * 2)
  assignAnimatedField(b, b.currentNode.maxSize.x, idx, UiNodeFieldMaxSizeX, parent.maxSize.x - nodeStyle.paddingX * 2)
  let parentHasFillX = FillX in parent.flags
  let parentHasFitX = FitX in parent.flags
  if parentHasFillX:
    discard b.fillX()
  if parentHasFitX:
    discard b.fitX()
  if not parentHasFillX and not parentHasFitX:
    assignAnimatedField(b, b.currentNode.size.x, idx, UiNodeFieldSizeX, parent.size.x - nodeStyle.paddingX * 2)
  b

proc sizeToParentY*(b: var UiBuilder): var UiBuilder {.discardable.} =
  ## Size the current node's height to match its parent's content area.
  let idx = b.stack[^1]
  let parentIdx = b.frame.nodes[idx].parent
  if parentIdx < 0:
    return b

  let parent = b.frame.nodes[parentIdx].addr
  let nodeStyle = b.nodeStyle(parent)
  b.currentNode.minSize.y = parent.minSize.y - nodeStyle.paddingY * 2
  b.currentNode.maxSize.y = parent.maxSize.y - nodeStyle.paddingY * 2
  let parentHasFillY = FillY in parent.flags
  let parentHasFitY = FitY in parent.flags
  if parentHasFillY:
    discard b.fillY()
  if parentHasFitY:
    discard b.fitY()
  if not parentHasFillY and not parentHasFitY:
    discard b.fillY()
    if SizeYKnown in parent.flags:
      b.currentNode.flags.incl SizeYKnown
  b

proc sizeToParentYAnim*(b: var UiBuilder): var UiBuilder {.discardable.} =
  ## Animated version of sizeToParentY. Smoothly transitions the node's height to match its parent.
  let idx = b.stack[^1]
  let parentIdx = b.frame.nodes[idx].parent
  if parentIdx < 0:
    return b

  let parent = b.frame.nodes[parentIdx].addr
  let nodeStyle = b.nodeStyle(parent)
  assignAnimatedField(b, b.currentNode.minSize.y, idx, UiNodeFieldMinSizeY, parent.minSize.y - nodeStyle.paddingY * 2)
  assignAnimatedField(b, b.currentNode.maxSize.y, idx, UiNodeFieldMaxSizeY, parent.maxSize.y - nodeStyle.paddingY * 2)
  let parentHasFillY = FillY in parent.flags
  let parentHasFitY = FitY in parent.flags
  if parentHasFillY:
    discard b.fillY()
  if parentHasFitY:
    discard b.fitY()
  if not parentHasFillY and not parentHasFitY:
    assignAnimatedField(b, b.currentNode.size.y, idx, UiNodeFieldSizeY, parent.size.y - nodeStyle.paddingY * 2)
  b

proc sizeToParent*(b: var UiBuilder): var UiBuilder {.discardable.} =
  ## Size the current node to match its parent's content area on both axes.
  let idx = b.stack[^1]
  let parentIdx = b.frame.nodes[idx].parent
  if parentIdx < 0:
    return b

  let parent = b.frame.nodes[parentIdx].addr
  let nodeStyle = b.nodeStyle(parent)
  b.currentNode.minSize.x = parent.minSize.x - nodeStyle.paddingX * 2
  b.currentNode.maxSize.x = parent.maxSize.x - nodeStyle.paddingX * 2
  b.currentNode.minSize.y = parent.minSize.y - nodeStyle.paddingY * 2
  b.currentNode.maxSize.y = parent.maxSize.y - nodeStyle.paddingY * 2
  let parentHasFillX = FillX in parent.flags
  let parentHasFillY = FillY in parent.flags
  let parentHasFitX = FitX in parent.flags
  let parentHasFitY = FitY in parent.flags
  if parentHasFillX:
    discard b.fillX()
  if parentHasFillY:
    discard b.fillY()
  if parentHasFitX:
    discard b.fitX()
  if parentHasFitY:
    discard b.fitY()
  if not parentHasFillX and not parentHasFitX:
    b.currentNode.size.x = parent.size.x - nodeStyle.paddingX * 2
    if SizeXKnown in parent.flags:
      b.currentNode.flags.incl SizeXKnown
  if not parentHasFillY and not parentHasFitY:
    b.currentNode.size.y = parent.size.y - nodeStyle.paddingY * 2
    if SizeYKnown in parent.flags:
      b.currentNode.flags.incl SizeYKnown
  b

proc sizeToParentAnim*(b: var UiBuilder): var UiBuilder {.discardable.} =
  ## Animated version of sizeToParent. Smoothly transitions the node's size to match its parent.
  let idx = b.stack[^1]
  let parentIdx = b.frame.nodes[idx].parent
  if parentIdx < 0:
    return b

  let parent = b.frame.nodes[parentIdx].addr
  let nodeStyle = b.nodeStyle(parent)
  assignAnimatedField(b, b.currentNode.minSize.x, idx, UiNodeFieldMinSizeX, parent.minSize.x - nodeStyle.paddingX * 2)
  assignAnimatedField(b, b.currentNode.maxSize.x, idx, UiNodeFieldMaxSizeX, parent.maxSize.x - nodeStyle.paddingX * 2)
  assignAnimatedField(b, b.currentNode.minSize.y, idx, UiNodeFieldMinSizeY, parent.minSize.y - nodeStyle.paddingY * 2)
  assignAnimatedField(b, b.currentNode.maxSize.y, idx, UiNodeFieldMaxSizeY, parent.maxSize.y - nodeStyle.paddingY * 2)
  let parentHasFillX = FillX in parent.flags
  let parentHasFillY = FillY in parent.flags
  let parentHasFitX = FitX in parent.flags
  let parentHasFitY = FitY in parent.flags
  if parentHasFillX:
    discard b.fillX()
  if parentHasFillY:
    discard b.fillY()
  if parentHasFitX:
    discard b.fitX()
  if parentHasFitY:
    discard b.fitY()
  if not parentHasFillX and not parentHasFitX:
    assignAnimatedField(b, b.currentNode.size.x, idx, UiNodeFieldSizeX, parent.size.x - nodeStyle.paddingX * 2)
  if not parentHasFillY and not parentHasFitY:
    assignAnimatedField(b, b.currentNode.size.y, idx, UiNodeFieldSizeY, parent.size.y - nodeStyle.paddingY * 2)
  b

proc fillBackground*(b: var UiBuilder): var UiBuilder {.discardable.} =
  ## Enable background fill rendering for the current node using its fillColor.
  b.currentNode.flags.incl FillBackground
  b

proc maskChildren*(b: var UiBuilder): var UiBuilder {.discardable.} =
  ## Clip all children to the current node's content area.
  b.currentNode.flags.incl MaskChildren
  b

proc scrollable*(b: var UiBuilder): var UiBuilder {.discardable.} =
  ## Current node should react to scroll events.
  b.currentNode.flags.incl Scrollable
  b

proc textSnap*(b: var UiBuilder, x: UiTextSnapMode, y: UiTextSnapMode,
    xSteps: uint8 = 0, ySteps: uint8 = 0): var UiBuilder {.discardable.} =
  ## Set per-axis text snapping for the current node and its descendants. `Inherit` axes keep the
  ## enclosing value, falling back to the renderer's global font flags. `xSteps`/`ySteps` set the
  ## phases per pixel for `Subpixel` axes (0 = default: 4 for x, 1 for y). Scrolling lists use `Subpixel` on y while
  ## moving and `Pixel` once they stop.
  b.currentNode.textSnap = UiTextSnap(x: x, y: y, xSteps: xSteps, ySteps: ySteps)
  b

proc snapRect*(b: var UiBuilder, value = true): var UiBuilder {.discardable.} =
  ## Snap the current node's background and border to whole screen pixels, like text glyphs.
  ## Only applies to square corners and translation-only transforms.
  if value:
    b.currentNode.flags.incl SnapRect
  else:
    b.currentNode.flags.excl SnapRect
  b

proc customRenderCommands*(b: var UiBuilder, commands: ArrayView[UiRenderCommand]): var UiBuilder {.discardable.} =
  ## Attach custom render commands to the current node (from an ArrayView).
  b.ensureNodeCustomCommands(b.currentNode) = commands
  b

proc customRenderCommands*(b: var UiBuilder, commands: openArray[UiRenderCommand]): var UiBuilder {.discardable.} =
  ## Attach custom render commands to the current node (from an openArray).
  b.ensureNodeCustomCommands(b.currentNode) = initArrayView(commands)
  b

proc backgroundColor*(b: var UiBuilder, value: UiColor): var UiBuilder {.discardable.} =
  ## Set the current node's fill color and enable background rendering.
  b.currentNode.flags.incl FillBackground
  b.ensureNodeStyle(b.currentNode).fillColor = value
  b

proc backgroundColorAnim*(b: var UiBuilder, value: UiColor): var UiBuilder {.discardable.} =
  ## Animated version of backgroundColor. Smoothly transitions the fill color.
  let idx = b.stack[^1]
  b.currentNode.flags.incl FillBackground
  assignAnimatedField(b, b.ensureNodeStyle(b.currentNode).fillColor, idx, UiNodeFieldStyleFillColorR, value)
  b

proc textColor*(b: var UiBuilder, value: UiColor): var UiBuilder {.discardable.} =
  ## Set the current node's text color.
  b.ensureNodeText(b.currentNode).textColor = value
  b

proc underlineColor*(b: var UiBuilder, value: UiColor): var UiBuilder {.discardable.} =
  ## Set the current node's underline color.
  b.ensureNodeText(b.currentNode).underlineColor = value
  b

proc underlineThickness*(b: var UiBuilder, value: float32): var UiBuilder {.discardable.} =
  b.ensureNodeText(b.currentNode).underlineThickness = max(0.0'f32, value)
  b

proc textColorAnim*(b: var UiBuilder, value: UiColor): var UiBuilder {.discardable.} =
  ## Animated version of textColor. Smoothly transitions the text color.
  let idx = b.stack[^1]
  assignAnimatedField(b, b.ensureNodeText(b.currentNode).textColor, idx, UiNodeFieldStyleTextColorR, value)
  b

proc borderColor*(b: var UiBuilder, value: UiColor): var UiBuilder {.discardable.} =
  ## Set the current node's border color.
  let style = b.ensureNodeStyle(b.currentNode).addr
  style.borderColor = value
  style.borderColors = default(UiBorderColors)
  b

proc borderColorAnim*(b: var UiBuilder, value: UiColor): var UiBuilder {.discardable.} =
  ## Animated version of borderColor. Smoothly transitions the border color.
  let idx = b.stack[^1]
  let style = b.ensureNodeStyle(b.currentNode).addr
  assignAnimatedField(b, style.borderColor, idx, UiNodeFieldStyleBorderColorR, value)
  style.borderColors = default(UiBorderColors)
  b

proc borderColors*(b: var UiBuilder, left, top, right, bottom: UiColor): var UiBuilder {.discardable.} =
  ## Set independent colors for the left, top, right, and bottom borders.
  b.ensureNodeStyle(b.currentNode).borderColors = UiBorderColors(
    left: left, top: top, right: right, bottom: bottom)
  b

proc borderWidth*(b: var UiBuilder, value: float32): var UiBuilder {.discardable.} =
  ## Set the current node's border width. Negative values are clamped to 0.
  let style = b.ensureNodeStyle(b.currentNode).addr
  style.borderWidth = max(0.0'f32, value)
  style.borderWidths = default(UiBorderWidths)
  b

proc applyFocusHighlight*(b: var UiBuilder, width = 2.0'f32): var UiBuilder {.discardable.} =
  ## Draw a backend-appropriate accent when the current node is keyboard-focused.
  if b.currentNode.styleIndex > 0 and b.currentNode.styleIndex.int < b.themeStyles.len:
    discard b.copyStyleIndex(b.currentNode.styleIndex)
  let accentColor = b.themeStyle(UiStyleIndexAccent)[].borderColor
  case b.backendType
  of UiBackendType.Graphical:
    discard b.borderWidth(width)
    discard b.borderColor(accentColor)
  of UiBackendType.Terminal:
    discard b.backgroundColor(accentVariation(accentColor, 0.0'f32, 0.5'f32))
  b

proc focusHighlight*(b: var UiBuilder, width = 2.0'f32): var UiBuilder {.discardable.} =
  ## Draw a backend-appropriate accent when the current node is keyboard-focused.
  if b.isFocused():
    discard b.applyFocusHighlight(width)
  b

proc deferredFocusHighlightProc(b: var UiBuilder, nodeIdx: int, userData: int) {.nimcall, gcsafe, raises: [].} =
  if b.focusedNode == cast[ptr UiNodeId](userData)[]:
    discard b.applyFocusHighlight()

proc focusHighlightDelayed*(b: var UiBuilder, node: UiNodeId, width = 2.0'f32): var UiBuilder {.discardable.} =
  ## Draw an accent if `node` is focused when deferred builds are flushed.
  if b.stack.len == 0:
    return b
  var nodeId = b.frame.arena[].allocArray(1, UiNodeId)
  nodeId[0] = node
  b.deferBuild(deferredFocusHighlightProc, cast[int](nodeId.data))

proc borderWidthAnim*(b: var UiBuilder, value: float32): var UiBuilder {.discardable.} =
  ## Animated version of borderWidth. Smoothly transitions the border width.
  let idx = b.stack[^1]
  let style = b.ensureNodeStyle(b.currentNode).addr
  assignAnimatedField(b, style.borderWidth, idx, UiNodeFieldStyleBorderWidth, max(0.0'f32, value))
  style.borderWidths = default(UiBorderWidths)
  b

proc borderWidths*(b: var UiBuilder, left, top, right, bottom: float32): var UiBuilder {.discardable.} =
  ## Set independent widths for the left, top, right, and bottom borders.
  b.ensureNodeStyle(b.currentNode).borderWidths = UiBorderWidths(
    left: max(0.0'f32, left),
    top: max(0.0'f32, top),
    right: max(0.0'f32, right),
    bottom: max(0.0'f32, bottom),
  )
  b

proc cornerRadius*(b: var UiBuilder, value: float32): var UiBuilder {.discardable.} =
  ## Set the current node's corner radius. Negative values are clamped to 0.
  let style = b.ensureNodeStyle(b.currentNode).addr
  style.cornerRadius = max(0.0'f32, value)
  style.cornerRadii = default(UiCornerRadii)
  b

proc cornerRadiusAnim*(b: var UiBuilder, value: float32): var UiBuilder {.discardable.} =
  ## Animated version of cornerRadius. Smoothly transitions the corner radius.
  let idx = b.stack[^1]
  let style = b.ensureNodeStyle(b.currentNode).addr
  assignAnimatedField(b, style.cornerRadius, idx, UiNodeFieldStyleCornerRadius, max(0.0'f32, value))
  style.cornerRadii = default(UiCornerRadii)
  b

proc cornerRadii*(b: var UiBuilder, topLeft, topRight, bottomRight, bottomLeft: float32): var UiBuilder {.discardable.} =
  ## Set independent radii for the four corners, clockwise from top-left.
  b.ensureNodeStyle(b.currentNode).cornerRadii = UiCornerRadii(
    topLeft: max(0.0'f32, topLeft),
    topRight: max(0.0'f32, topRight),
    bottomRight: max(0.0'f32, bottomRight),
    bottomLeft: max(0.0'f32, bottomLeft),
  )
  b

proc text*(b: var UiBuilder, value: string): var UiBuilder {.discardable.} =
  ## Set the current node's text content (owned copy). Enables DrawText and
  ## triggers size-to-content recalculation. Comparison is allocation-free;
  ## only a changed value hashes and keeps a ref.
  b.currentNode.flags.incl DrawText
  var t = addr(b.ensureNodeText(b.currentNode))
  if not t.text.contentEquals(value):
    t.text = value.uiString
    t.measuredTextDirty = true
  b.updateNodeFit(b.currentNode)
  b

proc text*(b: var UiBuilder, value: openArray[char]): var UiBuilder {.discardable.} =
  ## Set the current node's text content as a borrowed view without copying
  ## or allocating. The caller must keep the backing storage alive until the
  ## end of the frame (measurement/rendering). Comparison and shaping are
  ## allocation-free; only arrangement-cache inserts copy.
  b.currentNode.flags.incl DrawText
  var t = addr(b.ensureNodeText(b.currentNode))
  if not t.text.contentEquals(value):
    t.text = value.uiString
    t.measuredTextDirty = true
  b.updateNodeFit(b.currentNode)
  b

proc wrapText*(b: var UiBuilder, value = true): var UiBuilder {.discardable.} =
  ## Enable or disable wrapping text to the current node's content width.
  if value:
    b.currentNode.flags.incl WrapText
  else:
    b.currentNode.flags.excl WrapText
  if b.currentNode.textIndex > 0:
    b.nodeText(b.currentNode).measuredTextDirty = true
    b.updateNodeFit(b.currentNode)
  b

proc fontSize*(b: var UiBuilder, size: float32): var UiBuilder {.discardable.} =
  ## Set the current node's font size. Triggers text measurement and size-to-content recalculation.
  b.currentNode.flags.incl DrawText
  var t = addr(b.ensureNodeText(b.currentNode))
  if t.fontSize != size:
    t.fontSize = size
    t.measuredTextDirty = true
    b.updateNodeFit(b.currentNode)
  b

proc fontId*(b: var UiBuilder, fontId: UiFontId): var UiBuilder {.discardable.} =
  ## Set the current node's font. Triggers text measurement and size-to-content recalculation.
  var t = addr(b.ensureNodeText(b.currentNode))
  if t.fontId != fontId:
    t.fontId = fontId
    t.measuredTextDirty = true
    b.updateNodeFit(b.currentNode)
  b

proc textLayout*(b: var UiBuilder, layout: UiTextLayoutOptions): var UiBuilder {.discardable.} =
  ## Set line layout overrides for the current node's text: `firstLineOffset` starts the first line
  ## at that x (shrinking its available width), `lineHeight`/`baseline` override the font's line
  ## metrics. Together with `UiTextArrangement.lastLineWidth` and `numLines` this lets consecutive
  ## text nodes continue each other. Call after `textStyleIndex`, which resets the text slot.
  ## Needs `UiBuilder.measureTextLayout`.
  b.currentNode.flags.incl DrawText
  var t = addr(b.ensureNodeText(b.currentNode))
  if t.layout != layout:
    t.layout = layout
    t.measuredTextDirty = true
    b.updateNodeFit(b.currentNode)
  b

proc allocTextRuns*(b: var UiBuilder, count: int): ArrayView[UiTextStyleRun] =
  ## Allocates `count` default-initialized style runs on the frame arena; they stay valid until
  ## the end of the frame. Fill them and pass the view to `textRuns`.
  result = b.frame.arena[].allocArray(max(0, count), UiTextStyleRun)
  for i in 0 ..< result.len:
    result[i] = UiTextStyleRun()

proc textRuns*(b: var UiBuilder, runs: ArrayView[UiTextStyleRun]): var UiBuilder {.discardable.} =
  ## Set style runs (byte ranges overriding font, size, color and flags) for the current node's
  ## text. The view is borrowed and must outlive the frame, e.g. from `allocTextRuns`. The node's
  ## own text properties apply wherever no run overrides them; later runs win over earlier ones.
  ## The whole text, including all runs, is arranged and cached as one arrangement and drawn as
  ## one mesh. Call after the other text properties. Needs `UiBuilder.measureStyledText`.
  b.currentNode.flags.incl DrawText
  var t = addr(b.ensureNodeText(b.currentNode))
  t.runs = runs
  t.measuredTextDirty = true
  b.updateNodeFit(b.currentNode)
  b

proc textRuns*(b: var UiBuilder, runs: openArray[UiTextStyleRun]): var UiBuilder {.discardable.} =
  ## Like `textRuns` with an array view, copying `runs` onto the frame arena.
  var view = b.allocTextRuns(runs.len)
  for i in 0 ..< runs.len:
    view[i] = runs[i]
  b.textRuns(view)

proc textFlags*(b: var UiBuilder, flags: UiTextFlags): var UiBuilder {.discardable.} =
  ## Set the current node's text style flags (bold, italic, underline,
  ## strikethrough). Triggers text measurement and size-to-content recalculation.
  b.currentNode.flags.incl DrawText
  var t = addr(b.ensureNodeText(b.currentNode))
  if t.textFlags != flags:
    t.textFlags = flags
    t.measuredTextDirty = true
    b.updateNodeFit(b.currentNode)
  b

# Semantic accessibility metadata (see docs/accessibility.md). These setters
# only touch the `UiFrame.semantics` side array; nothing in layout or
# rendering reads it. With -d:nuiNoSemantics they compile to no-ops.

proc semanticRole*(b: var UiBuilder, role: UiSemanticRole): var UiBuilder {.discardable.} =
  ## Set the current node's semantic role.
  when not defined(nuiNoSemantics):
    b.ensureNodeSemantics(b.currentNode).role = role
  b

proc semanticLabel*(b: var UiBuilder, value: string): var UiBuilder {.discardable.} =
  ## Set the current node's explicit accessible name (owned copy). Overrides
  ## names derived from text or `semanticLabelledBy`.
  when not defined(nuiNoSemantics):
    let label = value.uiString
    b.ensureNodeSemantics(b.currentNode).label = label
  b

proc semanticLabel*(b: var UiBuilder, value: openArray[char]): var UiBuilder {.discardable.} =
  ## Set the current node's explicit accessible name as a borrowed view. The
  ## caller must keep the backing storage alive until the end of the frame.
  when not defined(nuiNoSemantics):
    let label = value.uiString
    b.ensureNodeSemantics(b.currentNode).label = label
  b

proc semanticDescription*(b: var UiBuilder, value: string): var UiBuilder {.discardable.} =
  ## Set the current node's accessible description (owned copy).
  when not defined(nuiNoSemantics):
    let description = value.uiString
    b.ensureNodeSemantics(b.currentNode).description = description
  b

proc semanticValueText*(b: var UiBuilder, value: string): var UiBuilder {.discardable.} =
  ## Set the current node's textual value (owned copy), e.g. the content of a
  ## text input or the selected entry of a combo box.
  when not defined(nuiNoSemantics):
    let valueText = value.uiString
    b.ensureNodeSemantics(b.currentNode).valueText = valueText
  b

proc semanticValueText*(b: var UiBuilder, value: openArray[char]): var UiBuilder {.discardable.} =
  ## Set the current node's textual value as a borrowed view. The caller must
  ## keep the backing storage alive until the end of the frame.
  when not defined(nuiNoSemantics):
    let valueText = value.uiString
    b.ensureNodeSemantics(b.currentNode).valueText = valueText
  b

proc semanticLabelledBy*(b: var UiBuilder, nodeId: UiNodeId): var UiBuilder {.discardable.} =
  ## Declare that the node with `nodeId` provides the accessible name of the
  ## current node (e.g. the text label next to a checkbox).
  when not defined(nuiNoSemantics):
    b.ensureNodeSemantics(b.currentNode).labelledBy = nodeId
  b

proc semanticState*(b: var UiBuilder, states: UiSemanticStates): var UiBuilder {.discardable.} =
  ## Add semantic states (checked, expanded, disabled, ...) to the current
  ## node for this frame.
  when not defined(nuiNoSemantics):
    let semantics = b.ensureNodeSemantics(b.currentNode).addr
    semantics.states.incl states
  b

proc semanticValue*(b: var UiBuilder, value: float32, minValue = 0.0'f32,
    maxValue = 0.0'f32, step = 0.0'f32): var UiBuilder {.discardable.} =
  ## Set the current node's numeric value and optional range/step (sliders,
  ## progress indicators, spin buttons).
  when not defined(nuiNoSemantics):
    let semantics = b.ensureNodeSemantics(b.currentNode).addr
    semantics.numericValue = value
    semantics.numericMin = minValue
    semantics.numericMax = maxValue
    semantics.numericStep = step
    semantics.hasNumericValue = true
  b

proc semanticHidden*(b: var UiBuilder): var UiBuilder {.discardable.} =
  ## Exclude the current node and all of its descendants from accessibility
  ## (decorative subtrees such as focus highlights).
  when not defined(nuiNoSemantics):
    let semantics = b.ensureNodeSemantics(b.currentNode).addr
    semantics.states.incl SemanticHideSubtree
  b

proc minSize*(b: var UiBuilder, w, h: float32): var UiBuilder {.discardable.} =
  ## Set the minimum size constraint for the current node. Clamps the current size immediately.
  let target = vec2(max(0.0'f32, w), max(0.0'f32, h))
  b.currentNode.minSize = target
  if b.currentNode.maxSize.x < b.currentNode.minSize.x:
    b.currentNode.maxSize.x = b.currentNode.minSize.x
  if b.currentNode.maxSize.y < b.currentNode.minSize.y:
    b.currentNode.maxSize.y = b.currentNode.minSize.y
  b.clampNodeSize(b.currentNode)
  b

proc minSizeAnim*(b: var UiBuilder, w, h: float32): var UiBuilder {.discardable.} =
  ## Animated version of minSize. Smoothly transitions the minimum size constraint.
  let idx = b.stack[^1]
  let target = vec2(max(0.0'f32, w), max(0.0'f32, h))
  assignAnimatedField(b, b.currentNode.minSize, idx, UiNodeFieldMinSizeX, target)
  if b.currentNode.maxSize.x < b.currentNode.minSize.x:
    b.currentNode.maxSize.x = b.currentNode.minSize.x
  if b.currentNode.maxSize.y < b.currentNode.minSize.y:
    b.currentNode.maxSize.y = b.currentNode.minSize.y
  b.clampNodeSize(b.currentNode)
  b

proc maxSize*(b: var UiBuilder, w, h: float32): var UiBuilder {.discardable.} =
  ## Set the maximum size constraint for the current node. Clamps the current size immediately.
  let target = vec2(max(0.0'f32, w), max(0.0'f32, h))
  b.currentNode.maxSize = target
  if b.currentNode.maxSize.x < b.currentNode.minSize.x:
    b.currentNode.maxSize.x = b.currentNode.minSize.x
  if b.currentNode.maxSize.y < b.currentNode.minSize.y:
    b.currentNode.maxSize.y = b.currentNode.minSize.y
  b.clampNodeSize(b.currentNode)
  b

proc maxSizeAnim*(b: var UiBuilder, w, h: float32): var UiBuilder {.discardable.} =
  ## Animated version of maxSize. Smoothly transitions the maximum size constraint.
  let idx = b.stack[^1]
  let target = vec2(max(0.0'f32, w), max(0.0'f32, h))
  assignAnimatedField(b, b.currentNode.maxSize, idx, UiNodeFieldMaxSizeX, target)
  if b.currentNode.maxSize.x < b.currentNode.minSize.x:
    b.currentNode.maxSize.x = b.currentNode.minSize.x
  if b.currentNode.maxSize.y < b.currentNode.minSize.y:
    b.currentNode.maxSize.y = b.currentNode.minSize.y
  b.clampNodeSize(b.currentNode)
  b

proc minWidth*(b: var UiBuilder, value: float32): var UiBuilder {.discardable.} =
  ## Set the minimum width constraint for the current node.
  discard b.minSize(value, b.currentNode.minSize.y)
  b

proc minWidthAnim*(b: var UiBuilder, value: float32): var UiBuilder {.discardable.} =
  ## Animated version of minWidth.
  discard b.minSizeAnim(value, b.currentNode.minSize.y)
  b

proc minHeight*(b: var UiBuilder, value: float32): var UiBuilder {.discardable.} =
  ## Set the minimum height constraint for the current node.
  discard b.minSize(b.currentNode.minSize.x, value)
  b

proc minHeightAnim*(b: var UiBuilder, value: float32): var UiBuilder {.discardable.} =
  ## Animated version of minHeight.
  discard b.minSizeAnim(b.currentNode.minSize.x, value)
  b

proc maxWidth*(b: var UiBuilder, value: float32): var UiBuilder {.discardable.} =
  ## Set the maximum width constraint for the current node.
  discard b.maxSize(value, b.currentNode.maxSize.y)
  b

proc maxWidthAnim*(b: var UiBuilder, value: float32): var UiBuilder {.discardable.} =
  ## Animated version of maxWidth.
  discard b.maxSizeAnim(value, b.currentNode.maxSize.y)
  b

proc maxHeight*(b: var UiBuilder, value: float32): var UiBuilder {.discardable.} =
  ## Set the maximum height constraint for the current node.
  discard b.maxSize(b.currentNode.maxSize.x, value)
  b

proc maxHeightAnim*(b: var UiBuilder, value: float32): var UiBuilder {.discardable.} =
  ## Animated version of maxHeight.
  discard b.maxSizeAnim(b.currentNode.maxSize.x, value)
  b

proc anchorBlend*(b: var UiBuilder, blend = true): var UiBuilder {.discardable.} =
  ## Enable or disable anchored layout on both axes for the current node.
  ## Call `finishAnchors` after configuring anchor properties for them to take effect.
  if blend:
    b.currentNode.flags.incl AnchorX
    b.currentNode.flags.incl AnchorY
  else:
    b.currentNode.flags.excl AnchorX
    b.currentNode.flags.excl AnchorY
  b.markParentForPostProcess()
  b

proc anchorBlendX*(b: var UiBuilder, blend = true): var UiBuilder {.discardable.} =
  ## Enable or disable anchored layout on the X axis for the current node.
  ## Call `finishAnchors` after configuring anchor properties for them to take effect.
  if blend:
    b.currentNode.flags.incl AnchorX
  else:
    b.currentNode.flags.excl AnchorX
  b.markParentForPostProcess()
  b

proc anchorBlendY*(b: var UiBuilder, blend = true): var UiBuilder {.discardable.} =
  ## Enable or disable anchored layout on the Y axis for the current node.
  ## Call `finishAnchors` after configuring anchor properties for them to take effect.
  if blend:
    b.currentNode.flags.incl AnchorY
  else:
    b.currentNode.flags.excl AnchorY
  b.markParentForPostProcess()
  b

proc anchors*(b: var UiBuilder, topLeft, bottomRight: Vec2): var UiBuilder {.discardable.} =
  ## Set anchor positions (0-1 range) for both axes. Enables anchored layout.
  ## Call `finishAnchors` after configuring anchor properties for them to take effect.
  b.currentNode.flags.incl AnchorX
  b.currentNode.flags.incl AnchorY
  let nodeAnchor = b.ensureNodeAnchor(b.currentNode).addr
  nodeAnchor.topLeft = topLeft
  nodeAnchor.bottomRight = bottomRight
  b.markParentForPostProcess()
  b

proc anchorsAnim*(b: var UiBuilder, topLeft, bottomRight: Vec2): var UiBuilder {.discardable.} =
  ## Animated version of anchors. Smoothly transitions anchor positions.
  ## Call `finishAnchors` after configuring anchor properties for them to take effect.
  let idx = b.stack[^1]
  b.currentNode.flags.incl AnchorX
  b.currentNode.flags.incl AnchorY
  let nodeAnchor = b.ensureNodeAnchor(b.currentNode).addr
  assignAnimatedField(b, nodeAnchor.topLeft, idx, UiNodeFieldAnchorTopLeftX, topLeft)
  assignAnimatedField(b, nodeAnchor.bottomRight, idx, UiNodeFieldAnchorBottomRightX, bottomRight)
  b.markParentForPostProcess()
  b

proc anchorsX*(b: var UiBuilder, topLeftX, bottomRightX: float32): var UiBuilder {.discardable.} =
  ## Set X-axis anchor positions. Enables anchored layout on X.
  ## Call `finishAnchors` after configuring anchor properties for them to take effect.
  b.currentNode.flags.incl AnchorX
  let nodeAnchor = b.ensureNodeAnchor(b.currentNode).addr
  nodeAnchor.topLeft.x = topLeftX
  nodeAnchor.bottomRight.x = bottomRightX
  b.markParentForPostProcess()
  b

proc anchorsXAnim*(b: var UiBuilder, topLeftX, bottomRightX: float32): var UiBuilder {.discardable.} =
  ## Animated version of anchorsX. Smoothly transitions X-axis anchor positions.
  ## Call `finishAnchors` after configuring anchor properties for them to take effect.
  let idx = b.stack[^1]
  b.currentNode.flags.incl AnchorX
  let nodeAnchor = b.ensureNodeAnchor(b.currentNode).addr
  assignAnimatedField(b, nodeAnchor.topLeft.x, idx, UiNodeFieldAnchorTopLeftX, topLeftX)
  assignAnimatedField(b, nodeAnchor.bottomRight.x, idx, UiNodeFieldAnchorBottomRightX, bottomRightX)
  b.markParentForPostProcess()
  b

proc anchorsY*(b: var UiBuilder, topLeftY, bottomRightY: float32): var UiBuilder {.discardable.} =
  ## Set Y-axis anchor positions. Enables anchored layout on Y.
  ## Call `finishAnchors` after configuring anchor properties for them to take effect.
  b.currentNode.flags.incl AnchorY
  let nodeAnchor = b.ensureNodeAnchor(b.currentNode).addr
  nodeAnchor.topLeft.y = topLeftY
  nodeAnchor.bottomRight.y = bottomRightY
  b.markParentForPostProcess()
  b

proc anchorsYAnim*(b: var UiBuilder, topLeftY, bottomRightY: float32): var UiBuilder {.discardable.} =
  ## Animated version of anchorsY. Smoothly transitions Y-axis anchor positions.
  ## Call `finishAnchors` after configuring anchor properties for them to take effect.
  let idx = b.stack[^1]
  b.currentNode.flags.incl AnchorY
  let nodeAnchor = b.ensureNodeAnchor(b.currentNode).addr
  assignAnimatedField(b, nodeAnchor.topLeft.y, idx, UiNodeFieldAnchorTopLeftY, topLeftY)
  assignAnimatedField(b, nodeAnchor.bottomRight.y, idx, UiNodeFieldAnchorBottomRightY, bottomRightY)
  b.markParentForPostProcess()
  b

proc anchors*(b: var UiBuilder, topLeftX, topLeftY, bottomRightX, bottomRightY: float32): var UiBuilder {.discardable.} =
  ## Set anchor positions for both axes from individual floats.
  ## Call `finishAnchors` after configuring anchor properties for them to take effect.
  discard b.anchors(vec2(topLeftX, topLeftY), vec2(bottomRightX, bottomRightY))
  b

proc anchorsAnim*(b: var UiBuilder, topLeftX, topLeftY, bottomRightX, bottomRightY: float32): var UiBuilder {.discardable.} =
  ## Animated version of anchors (float overload). Smoothly transitions anchor positions.
  ## Call `finishAnchors` after configuring anchor properties for them to take effect.
  discard b.anchorsAnim(vec2(topLeftX, topLeftY), vec2(bottomRightX, bottomRightY))
  b

proc finishAnchors*(b: var UiBuilder): var UiBuilder {.discardable.} =
  ## Apply anchored layout to the current node relative to its parent.
  ## Must be called after configuring anchor properties (anchors, offsets, pivot) for them to take effect.
  let childIdx = b.stack[^1]
  let parentIdx = b.frame.nodes[childIdx].parent
  if parentIdx < 0:
    return b
  b.applyAnchoredLayoutToChildX(parentIdx, childIdx)
  b.applyAnchoredLayoutToChildY(parentIdx, childIdx)
  b

proc offsets*(b: var UiBuilder, topLeft, bottomRight: Vec2): var UiBuilder {.discardable.} =
  ## Set pixel offsets for anchored layout. Enables anchored layout on both axes.
  ## Call `finishAnchors` after configuring anchor properties for them to take effect.
  b.currentNode.flags.incl AnchorX
  b.currentNode.flags.incl AnchorY
  let nodeAnchor = b.ensureNodeAnchor(b.currentNode).addr
  nodeAnchor.topLeftOffset = topLeft
  nodeAnchor.bottomRightOffset = bottomRight
  b.markParentForPostProcess()
  b

proc offsetsAnim*(b: var UiBuilder, topLeft, bottomRight: Vec2): var UiBuilder {.discardable.} =
  ## Animated version of offsets. Smoothly transitions pixel offsets.
  ## Call `finishAnchors` after configuring anchor properties for them to take effect.
  let idx = b.stack[^1]
  b.currentNode.flags.incl AnchorX
  b.currentNode.flags.incl AnchorY
  let nodeAnchor = b.ensureNodeAnchor(b.currentNode).addr
  assignAnimatedField(b, nodeAnchor.topLeftOffset, idx, UiNodeFieldAnchorTopLeftOffsetX, topLeft)
  assignAnimatedField(b, nodeAnchor.bottomRightOffset, idx, UiNodeFieldAnchorBottomRightOffsetX, bottomRight)
  b.markParentForPostProcess()
  b

proc offsetsX*(b: var UiBuilder, left, right: float32): var UiBuilder {.discardable.} =
  ## Set X-axis pixel offsets for anchored layout.
  ## Call `finishAnchors` after configuring anchor properties for them to take effect.
  b.currentNode.flags.incl AnchorX
  let nodeAnchor = b.ensureNodeAnchor(b.currentNode).addr
  nodeAnchor.topLeftOffset.x = left
  nodeAnchor.bottomRightOffset.x = right
  b.markParentForPostProcess()
  b

proc offsetsXAnim*(b: var UiBuilder, left, right: float32): var UiBuilder {.discardable.} =
  ## Animated version of offsetsX. Smoothly transitions X-axis pixel offsets.
  ## Call `finishAnchors` after configuring anchor properties for them to take effect.
  let idx = b.stack[^1]
  b.currentNode.flags.incl AnchorX
  let nodeAnchor = b.ensureNodeAnchor(b.currentNode).addr
  assignAnimatedField(b, nodeAnchor.topLeftOffset.x, idx, UiNodeFieldAnchorTopLeftOffsetX, left)
  assignAnimatedField(b, nodeAnchor.bottomRightOffset.x, idx, UiNodeFieldAnchorBottomRightOffsetX, right)
  b.markParentForPostProcess()
  b

proc offsetsY*(b: var UiBuilder, top, bottom: float32): var UiBuilder {.discardable.} =
  ## Set Y-axis pixel offsets for anchored layout.
  ## Call `finishAnchors` after configuring anchor properties for them to take effect.
  b.currentNode.flags.incl AnchorY
  let nodeAnchor = b.ensureNodeAnchor(b.currentNode).addr
  nodeAnchor.topLeftOffset.y = top
  nodeAnchor.bottomRightOffset.y = bottom
  b.markParentForPostProcess()
  b

proc offsetsYAnim*(b: var UiBuilder, top, bottom: float32): var UiBuilder {.discardable.} =
  ## Animated version of offsetsY. Smoothly transitions Y-axis pixel offsets.
  ## Call `finishAnchors` after configuring anchor properties for them to take effect.
  let idx = b.stack[^1]
  b.currentNode.flags.incl AnchorY
  let nodeAnchor = b.ensureNodeAnchor(b.currentNode).addr
  assignAnimatedField(b, nodeAnchor.topLeftOffset.y, idx, UiNodeFieldAnchorTopLeftOffsetY, top)
  assignAnimatedField(b, nodeAnchor.bottomRightOffset.y, idx, UiNodeFieldAnchorBottomRightOffsetY, bottom)
  b.markParentForPostProcess()
  b

proc offsets*(b: var UiBuilder, left, top, right, bottom: float32): var UiBuilder {.discardable.} =
  ## Set pixel offsets for anchored layout from individual floats.
  ## Call `finishAnchors` after configuring anchor properties for them to take effect.
  discard b.offsets(vec2(left, top), vec2(right, bottom))
  b

proc offsetsAnim*(b: var UiBuilder, left, top, right, bottom: float32): var UiBuilder {.discardable.} =
  ## Animated version of offsets (float overload). Smoothly transitions pixel offsets.
  ## Call `finishAnchors` after configuring anchor properties for them to take effect.
  discard b.offsetsAnim(vec2(left, top), vec2(right, bottom))
  b

proc pivot*(b: var UiBuilder, value: Vec2): var UiBuilder {.discardable.} =
  ## Set the anchor pivot point (0-1 range). Enables anchored layout.
  ## Call `finishAnchors` after configuring anchor properties for them to take effect.
  b.currentNode.flags.incl AnchorX
  b.currentNode.flags.incl AnchorY
  b.ensureNodeAnchor(b.currentNode).pivot = value
  b.markParentForPostProcess()
  b

proc pivotAnim*(b: var UiBuilder, value: Vec2): var UiBuilder {.discardable.} =
  ## Animated version of pivot. Smoothly transitions the anchor pivot point.
  ## Call `finishAnchors` after configuring anchor properties for them to take effect.
  let idx = b.stack[^1]
  b.currentNode.flags.incl AnchorX
  b.currentNode.flags.incl AnchorY
  assignAnimatedField(b, b.ensureNodeAnchor(b.currentNode).pivot, idx, UiNodeFieldAnchorPivotX, value)
  b.markParentForPostProcess()
  b

proc pivotX*(b: var UiBuilder, x: float32): var UiBuilder {.discardable.} =
  ## Set the X component of the anchor pivot point.
  ## Call `finishAnchors` after configuring anchor properties for them to take effect.
  b.currentNode.flags.incl AnchorX
  b.ensureNodeAnchor(b.currentNode).pivot.x = x
  b.markParentForPostProcess()
  b

proc pivotXAnim*(b: var UiBuilder, x: float32): var UiBuilder {.discardable.} =
  ## Animated version of pivotX.
  ## Call `finishAnchors` after configuring anchor properties for them to take effect.
  let idx = b.stack[^1]
  b.currentNode.flags.incl AnchorX
  assignAnimatedField(b, b.ensureNodeAnchor(b.currentNode).pivot.x, idx, UiNodeFieldAnchorPivotX, x)
  b.markParentForPostProcess()
  b

proc pivotY*(b: var UiBuilder, y: float32): var UiBuilder {.discardable.} =
  ## Set the Y component of the anchor pivot point.
  ## Call `finishAnchors` after configuring anchor properties for them to take effect.
  b.currentNode.flags.incl AnchorY
  b.ensureNodeAnchor(b.currentNode).pivot.y = y
  b.markParentForPostProcess()
  b

proc pivotYAnim*(b: var UiBuilder, y: float32): var UiBuilder {.discardable.} =
  ## Animated version of pivotY.
  ## Call `finishAnchors` after configuring anchor properties for them to take effect.
  let idx = b.stack[^1]
  b.currentNode.flags.incl AnchorY
  assignAnimatedField(b, b.ensureNodeAnchor(b.currentNode).pivot.y, idx, UiNodeFieldAnchorPivotY, y)
  b.markParentForPostProcess()
  b

proc pivot*(b: var UiBuilder, x, y: float32): var UiBuilder {.discardable.} =
  ## Set the anchor pivot point from individual floats.
  discard b.pivot(vec2(x, y))
  b

proc pivotAnim*(b: var UiBuilder, x, y: float32): var UiBuilder {.discardable.} =
  ## Animated version of pivot (float overload).
  discard b.pivotAnim(vec2(x, y))
  b

proc position*(b: var UiBuilder, x, y: float32): var UiBuilder {.discardable.} =
  ## Set the position of the current node, relative to its parent's content origin.
  b.currentNode.pos = vec2(x, y)
  b

proc positionAnim*(b: var UiBuilder, x, y: float32): var UiBuilder {.discardable.} =
  ## Animated version of position. Position is relative to parent. Smoothly transitions the node's position.
  let idx = b.stack[^1]
  assignAnimatedField(b, b.currentNode.pos, idx, UiNodeFieldPosX, vec2(x, y))
  b

proc animatePos*(b: var UiBuilder, speed = DefaultAnimationSpeed): var UiBuilder {.discardable.} =
  ## Enable animation for the current node's position (relative to parent) using its previously set value as the start.
  let previousX = previousAnimationFieldStartValue(b.previousFrame, UiAnimation(), b.currentNode.id, UiNodeFieldPosX)
  let previousY = previousAnimationFieldStartValue(b.previousFrame, UiAnimation(), b.currentNode.id, UiNodeFieldPosY)
  if previousX.hasValue and previousY.hasValue:
    let animIdx = b.resolveAnimationIndex(b.currentNode.id, true)
    let anim = b.animations[animIdx].addr
    let initializeX = findAnimationFieldIndex(anim[], UiNodeFieldPosX) < 0 and previousX.hasValue
    let initializeY = findAnimationFieldIndex(anim[], UiNodeFieldPosY) < 0 and previousY.hasValue
    discard anim[].applyAnimatedFieldTarget(b.currentNode[], UiNodeFieldPosX, b.currentNode.pos.x, speed, b.frameCtx.input.frameIndex, initializeX, previousX.value)
    discard anim[].applyAnimatedFieldTarget(b.currentNode[], UiNodeFieldPosY, b.currentNode.pos.y, speed, b.frameCtx.input.frameIndex, initializeY, previousY.value)
  b

proc position*(b: var UiBuilder, pos: Vec2): var UiBuilder {.discardable.} =
  ## Set the position of the current node, relative to its parent's content origin (Vec2 overload).
  discard b.position(pos.x, pos.y)
  b

proc positionAnim*(b: var UiBuilder, pos: Vec2): var UiBuilder {.discardable.} =
  ## Animated version of position (Vec2 overload). Position is relative to parent.
  discard b.positionAnim(pos.x, pos.y)
  b

proc transformOffset*(b: var UiBuilder, value: Vec2): var UiBuilder {.discardable.} =
  ## Set the transform offset applied to the current node after layout.
  b.ensureNodeTransform(b.currentNode).offset = value
  b

proc transformOffsetAnim*(b: var UiBuilder, value: Vec2): var UiBuilder {.discardable.} =
  ## Animated version of transformOffset. Smoothly transitions the offset.
  let idx = b.stack[^1]
  assignAnimatedField(b, b.ensureNodeTransform(b.currentNode).offset, idx, UiNodeFieldTransformOffsetX, value)
  b

proc transformOffset*(b: var UiBuilder, x, y: float32): var UiBuilder {.discardable.} =
  ## Set the transform offset from individual floats.
  discard b.transformOffset(vec2(x, y))
  b

proc transformOffsetAnim*(b: var UiBuilder, x, y: float32): var UiBuilder {.discardable.} =
  ## Animated version of transformOffset (float overload).
  discard b.transformOffsetAnim(vec2(x, y))
  b

proc transformRotation*(b: var UiBuilder, value: float32): var UiBuilder {.discardable.} =
  ## Set the rotation (in radians) of the current node's transform.
  b.ensureNodeTransform(b.currentNode).rotation = value
  b

proc transformRotationAnim*(b: var UiBuilder, value: float32): var UiBuilder {.discardable.} =
  ## Animated version of transformRotation. Smoothly transitions the rotation.
  let idx = b.stack[^1]
  assignAnimatedField(b, b.ensureNodeTransform(b.currentNode).rotation, idx, UiNodeFieldTransformRotation, value)
  b

proc transformScale*(b: var UiBuilder, value: Vec2): var UiBuilder {.discardable.} =
  ## Set the scale of the current node's transform.
  b.ensureNodeTransform(b.currentNode).scale = value
  b

proc transformScaleAnim*(b: var UiBuilder, value: Vec2): var UiBuilder {.discardable.} =
  ## Animated version of transformScale. Smoothly transitions the scale.
  let idx = b.stack[^1]
  assignAnimatedField(b, b.ensureNodeTransform(b.currentNode).scale, idx, UiNodeFieldTransformScaleX, value)
  b

proc transformScale*(b: var UiBuilder, x, y: float32): var UiBuilder {.discardable.} =
  ## Set the scale from individual floats.
  discard b.transformScale(vec2(x, y))
  b

proc transformScaleAnim*(b: var UiBuilder, x, y: float32): var UiBuilder {.discardable.} =
  ## Animated version of transformScale (float overload).
  discard b.transformScaleAnim(vec2(x, y))
  b

proc transformScale*(b: var UiBuilder, uniform: float32): var UiBuilder {.discardable.} =
  ## Set a uniform scale on both axes.
  discard b.transformScale(vec2(uniform, uniform))
  b

proc transformScaleAnim*(b: var UiBuilder, uniform: float32): var UiBuilder {.discardable.} =
  ## Animated version of transformScale (uniform overload).
  discard b.transformScaleAnim(vec2(uniform, uniform))
  b

proc transformPivot*(b: var UiBuilder, value: Vec2): var UiBuilder {.discardable.} =
  ## Set the pivot point for the transform (0-1 range, default 0.5,0.5).
  b.ensureNodeTransform(b.currentNode).pivot = value
  b

proc transformPivotAnim*(b: var UiBuilder, value: Vec2): var UiBuilder {.discardable.} =
  ## Animated version of transformPivot. Smoothly transitions the pivot point.
  let idx = b.stack[^1]
  assignAnimatedField(b, b.ensureNodeTransform(b.currentNode).pivot, idx, UiNodeFieldTransformPivotX, value)
  b

proc transformPivot*(b: var UiBuilder, x, y: float32): var UiBuilder {.discardable.} =
  ## Set the transform pivot point from individual floats.
  discard b.transformPivot(vec2(x, y))
  b

proc transformPivotAnim*(b: var UiBuilder, x, y: float32): var UiBuilder {.discardable.} =
  ## Animated version of transformPivot (float overload).
  discard b.transformPivotAnim(vec2(x, y))
  b

proc width*(b: var UiBuilder, w: float32): var UiBuilder {.discardable.} =
  ## Set the width of the current node. Clamps to min/max size constraints.
  b.currentNode.size.x = w
  b.currentNode.flags.incl SizeXKnown
  b.clampNodeSize(b.currentNode)
  b

proc widthAnim*(b: var UiBuilder, w: float32): var UiBuilder {.discardable.} =
  ## Animated version of width. Smoothly transitions the node's width.
  let idx = b.stack[^1]
  assignAnimatedField(b, b.currentNode.size.x, idx, UiNodeFieldSizeX, w)
  b.currentNode.flags.incl SizeXKnown
  b.clampNodeSize(b.currentNode)
  b

proc height*(b: var UiBuilder, h: float32): var UiBuilder {.discardable.} =
  ## Set the height of the current node. Clamps to min/max size constraints.
  b.currentNode.size.y = h
  b.currentNode.flags.incl SizeYKnown
  b.clampNodeSize(b.currentNode)
  b

proc heightAnim*(b: var UiBuilder, h: float32): var UiBuilder {.discardable.} =
  ## Animated version of height. Smoothly transitions the node's height.
  let idx = b.stack[^1]
  assignAnimatedField(b, b.currentNode.size.y, idx, UiNodeFieldSizeY, h)
  b.currentNode.flags.incl SizeYKnown
  b.clampNodeSize(b.currentNode)
  b

proc size*(b: var UiBuilder, w, h: float32): var UiBuilder {.discardable.} =
  ## Set the size of the current node. Clamps to min/max size constraints.
  b.currentNode.size = vec2(w, h)
  b.currentNode.flags.incl SizeXKnown
  b.currentNode.flags.incl SizeYKnown
  b.clampNodeSize(b.currentNode)
  b

proc svg*(b: var UiBuilder, source: string, width, height: float32,
    tint: UiColor = rgba(1, 1, 1, 1), pixelSnap = false): bool =
  ## Size the current node and draw SVG source through the optional provider.
  ## Returns false without modifying the node when unsupported or on a reported error.
  ## Replaces custom commands; call on a dedicated node. White artwork can be tinted.
  ## `pixelSnap` aligns the rendered origin after layout and translation, without resizing.
  if b.rasterizeSvgFn == nil or b.backendType == UiBackendType.Terminal:
    return false
  if not (width > 0 and height > 0 and width < high(int32).float32 and
      height < high(int32).float32):
    echo "Failed to render SVG: dimensions must be finite and positive"
    return false
  let image = b.rasterizeSvgFn(b.svgUserData, source, int(ceil(width)), int(ceil(height)))
  if image.error.len > 0 or image.imageId.uint64 == 0:
    echo "Failed to render SVG: ", (if image.error.len > 0: image.error else: "provider returned no texture")
    return false
  discard b.size(width, height)
  if pixelSnap:
    b.currentNode.flags.incl SnapCustomVertices
  else:
    b.currentNode.flags.excl SnapCustomVertices
  let points = [vec2(0, 0), vec2(width, 0), vec2(width, height), vec2(0, height)]
  let uvs = [image.uv0, vec2(image.uv1.x, image.uv0.y), image.uv1,
    vec2(image.uv0.x, image.uv1.y)]
  const corners = [0, 1, 2, 0, 2, 3]
  var vertices = b.frame.arena[].allocArray(6, UiVertex)
  let color = rgba(tint.r * tint.a, tint.g * tint.a, tint.b * tint.a, tint.a)
  for i, corner in corners:
    vertices[i] = UiVertex(pos: points[corner], uv: uvs[corner], color: color)
  var commands = b.frame.arena[].allocArray(1, UiRenderCommand)
  commands[0] = UiRenderCommand(kind: CmdRawVertices, nodeIndex: -1,
    imageId: image.imageId, vertexData: vertices.data, vertexCount: 6,
    vertexCoordinatesLocal: true, premultipliedAlpha: true,
    samplerMode: TextureSamplerMode.Linear)
  discard b.customRenderCommands(commands)
  true

proc sizeAnim*(b: var UiBuilder, w, h: float32): var UiBuilder {.discardable.} =
  ## Animated version of size. Smoothly transitions the node's size.
  let idx = b.stack[^1]
  assignAnimatedField(b, b.currentNode.size, idx, UiNodeFieldSizeX, vec2(w, h))
  b.currentNode.flags.incl SizeXKnown
  b.currentNode.flags.incl SizeYKnown
  b.clampNodeSize(b.currentNode)
  b

proc animateSize*(b: var UiBuilder, speed = DefaultAnimationSpeed): var UiBuilder {.discardable.} =
  ## Enable animation for the current node's size using its previously set value as the start.
  let previousX = previousAnimationFieldStartValue(b.previousFrame, UiAnimation(), b.currentNode.id, UiNodeFieldSizeX)
  let previousY = previousAnimationFieldStartValue(b.previousFrame, UiAnimation(), b.currentNode.id, UiNodeFieldSizeY)
  if previousX.hasValue and previousY.hasValue:
    let animIdx = b.resolveAnimationIndex(b.currentNode.id, true)
    let anim = b.animations[animIdx].addr
    let initializeX = findAnimationFieldIndex(anim[], UiNodeFieldSizeX) < 0 and previousX.hasValue
    let initializeY = findAnimationFieldIndex(anim[], UiNodeFieldSizeY) < 0 and previousY.hasValue
    discard anim[].applyAnimatedFieldTarget(b.currentNode[], UiNodeFieldSizeX, b.currentNode.size.x, speed, b.frameCtx.input.frameIndex, initializeX, previousX.value)
    discard anim[].applyAnimatedFieldTarget(b.currentNode[], UiNodeFieldSizeY, b.currentNode.size.y, speed, b.frameCtx.input.frameIndex, initializeY, previousY.value)
  b

proc animateWidth*(b: var UiBuilder, speed = DefaultAnimationSpeed): var UiBuilder {.discardable.} =
  ## Enable animation for the current node's width using its previously set value as the start.
  let previousX = previousAnimationFieldStartValue(b.previousFrame, UiAnimation(), b.currentNode.id, UiNodeFieldSizeX)
  if previousX.hasValue:
    let animIdx = b.resolveAnimationIndex(b.currentNode.id, true)
    let anim = b.animations[animIdx].addr
    let initializeX = findAnimationFieldIndex(anim[], UiNodeFieldSizeX) < 0 and previousX.hasValue
    discard anim[].applyAnimatedFieldTarget(b.currentNode[], UiNodeFieldSizeX, b.currentNode.size.x, speed, b.frameCtx.input.frameIndex, initializeX, previousX.value)
  b

proc animateHeight*(b: var UiBuilder, speed = DefaultAnimationSpeed): var UiBuilder {.discardable.} =
  ## Enable animation for the current node's height using its previously set value as the start.
  let previousY = previousAnimationFieldStartValue(b.previousFrame, UiAnimation(), b.currentNode.id, UiNodeFieldSizeY)
  if previousY.hasValue:
    let animIdx = b.resolveAnimationIndex(b.currentNode.id, true)
    let anim = b.animations[animIdx].addr
    let initializeY = findAnimationFieldIndex(anim[], UiNodeFieldSizeY) < 0 and previousY.hasValue
    discard anim[].applyAnimatedFieldTarget(b.currentNode[], UiNodeFieldSizeY, b.currentNode.size.y, speed, b.frameCtx.input.frameIndex, initializeY, previousY.value)
  b

proc size*(b: var UiBuilder, wh: Vec2): var UiBuilder {.discardable.} =
  ## Set the size of the current node (Vec2 overload).
  discard b.size(wh.x, wh.y)
  b

proc sizeAnim*(b: var UiBuilder, wh: Vec2): var UiBuilder {.discardable.} =
  ## Animated version of size (Vec2 overload).
  discard b.sizeAnim(wh.x, wh.y)
  b

proc padding*(b: var UiBuilder, value: float32): var UiBuilder {.discardable.} =
  ## Set uniform padding on all sides. Triggers size-to-content and layout cursor update.
  let nodeStyle = b.ensureNodeStyle(b.currentNode).addr
  nodeStyle.paddingX = value
  nodeStyle.paddingY = value
  b.updateNodeFit(b.currentNode)
  b.frame.initCursorForLayout(b.currentNode)
  b

proc paddingX*(b: var UiBuilder, value: float32): var UiBuilder {.discardable.} =
  ## Set horizontal padding. Triggers size-to-content and layout cursor update.
  let nodeStyle = b.ensureNodeStyle(b.currentNode).addr
  nodeStyle.paddingX = value
  b.updateNodeFit(b.currentNode)
  b.frame.initCursorForLayout(b.currentNode)
  b

proc paddingY*(b: var UiBuilder, value: float32): var UiBuilder {.discardable.} =
  ## Set vertical padding. Triggers size-to-content and layout cursor update.
  let nodeStyle = b.ensureNodeStyle(b.currentNode).addr
  nodeStyle.paddingY = value
  b.updateNodeFit(b.currentNode)
  b.frame.initCursorForLayout(b.currentNode)
  b

func baseFontRelativeValue(b: UiBuilder, value: float32): float32 {.inline.} =
  result = value * b.defaultText.fontSize * b.fontScale
  if b.backendType == UiBackendType.Terminal:
    result = floor(result)

func baseFontRelativeRoundedValue(b: UiBuilder, value: float32): float32 {.inline.} =
  round(value * b.defaultText.fontSize * b.fontScale)

proc widthRelative*(b: var UiBuilder, value: float32): var UiBuilder {.discardable.} =
  ## Set width in rounded multiples of the effective base font size.
  return b.width(b.baseFontRelativeRoundedValue(value))

proc heightRelative*(b: var UiBuilder, value: float32): var UiBuilder {.discardable.} =
  ## Set height in rounded multiples of the effective base font size.
  return b.height(b.baseFontRelativeRoundedValue(value))

proc sizeRelative*(b: var UiBuilder, width, height: float32): var UiBuilder {.discardable.} =
  ## Set size in rounded multiples of the effective base font size.
  return b.size(
    b.baseFontRelativeRoundedValue(width),
    b.baseFontRelativeRoundedValue(height))

proc sizeRelative*(b: var UiBuilder, value: Vec2): var UiBuilder {.discardable.} =
  ## Set size in rounded multiples of the effective base font size.
  return b.sizeRelative(value.x, value.y)

proc widthAnimRelative*(b: var UiBuilder, value: float32): var UiBuilder {.discardable.} =
  ## Animate width to a rounded multiple of the effective base font size.
  return b.widthAnim(b.baseFontRelativeRoundedValue(value))

proc heightAnimRelative*(b: var UiBuilder, value: float32): var UiBuilder {.discardable.} =
  ## Animate height to a rounded multiple of the effective base font size.
  return b.heightAnim(b.baseFontRelativeRoundedValue(value))

proc sizeAnimRelative*(b: var UiBuilder, width, height: float32): var UiBuilder {.discardable.} =
  ## Animate size to rounded multiples of the effective base font size.
  return b.sizeAnim(
    b.baseFontRelativeRoundedValue(width),
    b.baseFontRelativeRoundedValue(height))

proc sizeAnimRelative*(b: var UiBuilder, value: Vec2): var UiBuilder {.discardable.} =
  ## Animate size to rounded multiples of the effective base font size.
  return b.sizeAnimRelative(value.x, value.y)

proc paddingRelative*(b: var UiBuilder, value: float32): var UiBuilder {.discardable.} =
  ## Set uniform padding in multiples of the effective base font size.
  return b.padding(b.baseFontRelativeValue(value))

proc paddingXRelative*(b: var UiBuilder, value: float32): var UiBuilder {.discardable.} =
  ## Set horizontal padding in multiples of the effective base font size.
  return b.paddingX(b.baseFontRelativeValue(value))

proc paddingYRelative*(b: var UiBuilder, value: float32): var UiBuilder {.discardable.} =
  ## Set vertical padding in multiples of the effective base font size.
  return b.paddingY(b.baseFontRelativeValue(value))

proc paddingAnim*(b: var UiBuilder, value: float32): var UiBuilder {.discardable.} =
  ## Animated version of padding. Smoothly transitions the padding value.
  let idx = b.stack[^1]
  let nodeStyle = b.ensureNodeStyle(b.currentNode).addr
  assignAnimatedField(b, nodeStyle.paddingX, idx, UiNodeFieldStylePaddingX, value)
  assignAnimatedField(b, nodeStyle.paddingY, idx, UiNodeFieldStylePaddingY, value)
  b.updateNodeFit(b.currentNode)
  b.frame.initCursorForLayout(b.currentNode)
  b

proc paddingAnimRelative*(b: var UiBuilder, value: float32): var UiBuilder {.discardable.} =
  ## Animate uniform padding to a multiple of the effective base font size.
  return b.paddingAnim(b.baseFontRelativeValue(value))

proc gap*(b: var UiBuilder, value: float32): var UiBuilder {.discardable.} =
  ## Set the spacing between child nodes in a layout.
  b.ensureNodeGap(b.currentNode) = value
  b

proc gapRelative*(b: var UiBuilder, value: float32): var UiBuilder {.discardable.} =
  ## Set child spacing in multiples of the effective base font size.
  return b.gap(b.baseFontRelativeValue(value))

proc gapAnim*(b: var UiBuilder, value: float32): var UiBuilder {.discardable.} =
  ## Animated version of gap. Smoothly transitions the gap value.
  let idx = b.stack[^1]
  assignAnimatedField(b, b.ensureNodeGap(b.currentNode), idx, UiNodeFieldGap, value)
  b

proc gapAnimRelative*(b: var UiBuilder, value: float32): var UiBuilder {.discardable.} =
  ## Animate child spacing to a multiple of the effective base font size.
  return b.gapAnim(b.baseFontRelativeValue(value))

proc layout*(b: var UiBuilder, value: UiFlag): var UiBuilder {.discardable.} =
  ## Set the layout kind for the current node (LayoutVertical or LayoutHorizontal).
  b.currentNode.flags.setNodeLayoutKind(value)
  b.frame.initCursorForLayout(b.currentNode)
  b

proc customLayout*(b: var UiBuilder, layoutProc: UiCustomLayoutProc, userData: int = 0): var UiBuilder {.discardable.} =
  ## Assign a custom layout callback for the current node.
  let cl = b.ensureNodeCustomLayout(b.currentNode).addr
  cl.layoutProc = layoutProc
  cl.userData = userData
  b.currentNode.flags.incl PostProcessChildren
  b

proc deferBuild*(b: var UiBuilder, buildProc: UiDeferredBuildProc, userData: int = 0): var UiBuilder {.discardable.} =
  ## Schedule a build callback to run during flushDeferredNodes for the current node.
  if b.stack.len == 0:
    return b
  let idx = b.stack[^1]
  b.deferredNodes.add default(UiDeferredNode)
  b.deferredNodes[^1].nodeIdx = idx
  b.deferredNodes[^1].buildProc = buildProc
  b.deferredNodes[^1].userData = userData
  b.deferredNodes[^1].storageParentStack = b.storageParentStack
  b.deferredNodes[^1].focusScopeStack = b.focusScopeStack
  b

proc deferPostProcess*(b: var UiBuilder): var UiBuilder {.discardable.} =
  ## Schedule postProcessChildren to run during flushDeferredNodes for the current node.
  b.deferBuild(deferredPostProcessBuildProc)

proc forwardLayout*(b: var UiBuilder): var UiBuilder {.discardable.} =
  ## Set the current node's layout direction to forward (default).
  b.currentNode.flags.excl DirectionReverse
  b

proc reverseLayout*(b: var UiBuilder): var UiBuilder {.discardable.} =
  ## Set the current node's layout direction to reverse.
  b.currentNode.flags.setNodeDirectionKind(DirectionReverse)
  b.frame.initCursorForLayout(b.currentNode)
  b

proc layerIndex*(b: var UiBuilder, value: int32): var UiBuilder {.discardable.} =
  ## Set the render command layer index for the current node.
  b.currentNode.layerIndex = value
  b

proc measuredTextSize*(b: var UiBuilder, text: ptr UiNodeText, maxWidth: float32 = -1): Vec2 =
  ## Measure the pixel size of the text using the frame's measureText callback.
  if text.text.len == 0:
    return vec2(0.0'f32, 0.0'f32)
  let arrangement = b.getTextArrangement(text, maxWidth)
  return arrangement.size

proc measuredTextSize*(b: var UiBuilder, text: openArray[char], fontId: UiFontId,
    fontSize: float32, maxWidth: float32 = -1, textFlags: UiTextFlags = {}): Vec2 =
  ## Measure a borrowed char slice without allocating. Cache inserts still copy.
  if text.len == 0:
    return vec2(0.0'f32, 0.0'f32)
  let arrangement = b.getTextArrangement(text, fontId, fontSize, maxWidth, textFlags)
  return arrangement.size

proc cachedMeasuredTextSize*(b: var UiBuilder, node: ptr UiNode): Vec2 {.raises: [].} =
  ## Return the cached measured text size for a node, re-measuring only if the text is dirty.
  let textSlot = int(node.textIndex)
  if textSlot <= 0 or textSlot > b.frame.texts.len:
    return vec2(0)

  let nodeText = addr(b.frame.texts[textSlot - 1])

  if nodeText.text.len == 0:
    nodeText.measuredTextSizeCache = vec2(0.0'f32, 0.0'f32)
    nodeText.measuredTextDirty = false
    return nodeText.measuredTextSizeCache

  if WrapText in node.flags and b.currentParent != nil:
    if SizeXKnown notin node.flags or node.size.x <= 0:
      b.traceEvent(node.id, "skip measure parent size unknown")
      return vec2(0)

  if nodeText.measuredTextDirty:
    try:
      let nodeStyle = b.nodeStyle(node)
      let maxWidth =
        if WrapText in node.flags:
          max(0.0'f32, node.size.x - nodeStyle.paddingX * 2)
        else:
          -1.0'f32
      nodeText.measuredTextSizeCache = b.measuredTextSize(nodeText, maxWidth)
      b.traceEvent(node.id, "measure size")
      nodeText.measuredTextDirty = false
    except:
      nodeText.measuredTextDirty = false

  nodeText.measuredTextSizeCache

proc isHovered(b: UiBuilder, frame: ptr UiFrame, idx: int, includeChildren: bool = false): bool =
  ## Check if the node at idx (in the given frame) is currently hovered by the mouse.
  let n = frame.nodes[idx].addr
  if n.id == b.previousOutput.hoveredId:
    return true
  if not includeChildren:
    return false
  for c in b.children(idx, frame):
    if b.isHovered(frame, c, includeChildren):
      return true
  return false

proc hoveredNodeIndex*(b: UiBuilder): int {.inline.} =
  ## Return the directly hovered node's index in `previousFrame`, or -1.
  let index = b.previousOutput.hoveredIndex
  if index >= 0 and index < b.previousFrame.nodes.len and
      b.previousFrame.nodes[index].id == b.previousOutput.hoveredId:
    return index
  return -1

proc isClicked(b: UiBuilder, frame: ptr UiFrame, idx: int, includeChildren: bool = false): bool =
  ## Check if the node at idx (in the given frame) was clicked this frame.
  let n = frame.nodes[idx].addr
  if n.id == b.previousOutput.clickedId:
    return true
  if not includeChildren:
    return false
  for c in b.children(idx, frame):
    if b.isClicked(frame, c, includeChildren):
      return true
  return false

proc isRightClicked(b: UiBuilder, frame: ptr UiFrame, idx: int, includeChildren: bool = false): bool =
  ## Check if the node at idx (in the given frame) was right clicked this frame.
  let n = frame.nodes[idx].addr
  if n.id == b.previousOutput.rightClickedId:
    return true
  if not includeChildren:
    return false
  for c in b.children(idx, frame):
    if b.isRightClicked(frame, c, includeChildren):
      return true
  return false

proc isDragged(b: UiBuilder, frame: ptr UiFrame, idx: int, includeChildren: bool = false): bool =
  ## Check if the node at idx (in the given frame) was dragged this frame.
  let n = frame.nodes[idx].addr
  if n.id == b.previousOutput.draggedId:
    return true
  if not includeChildren:
    return false
  for c in b.children(idx, frame):
    if b.isDragged(frame, c, includeChildren):
      return true
  return false

proc isHeld(b: UiBuilder, frame: ptr UiFrame, idx: int, includeChildren: bool = false): bool =
  ## Check if the node at idx (in the given frame) was pressed this frame.
  let n = frame.nodes[idx].addr
  if n.id == b.previousOutput.heldId:
    return true
  if not includeChildren:
    return false
  for c in b.children(idx, frame):
    if b.isHeld(frame, c, includeChildren):
      return true
  return false

proc isPressed(b: UiBuilder, frame: ptr UiFrame, idx: int, includeChildren: bool = false): bool =
  ## Check if the node at idx (in the given frame) was pressed this frame.
  let n = frame.nodes[idx].addr
  if n.id == b.previousOutput.pressedId:
    return true
  if not includeChildren:
    return false
  for c in b.children(idx, frame):
    if b.isPressed(frame, c, includeChildren):
      return true
  return false

proc hasFlagInChain(b: UiBuilder, idx: int, flags: UiFlags): bool =
  var i = idx
  while i >= 0 and i < b.frame.nodes.len:
    if (flags * b.frame.nodes[i].flags) != {}:
      return true
    i = b.frame.nodes[i].parent.int
  false

proc isInChain(b: UiBuilder, idx: int, target: int): bool =
  var i = idx
  while i >= 0 and i < b.frame.nodes.len:
    if i == target:
      return true
    i = b.frame.nodes[i].parent.int
  false

proc hasFlagOutsideChain(b: UiBuilder, idx, otherIdx: int, flags: UiFlags): bool =
  ## Whether a node in the ancestor chain of `idx` that isn't in the chain of `otherIdx` has one of `flags`.
  var i = idx
  while i >= 0 and i < b.frame.nodes.len:
    if (flags * b.frame.nodes[i].flags) != {} and not b.isInChain(otherIdx, i):
      return true
    i = b.frame.nodes[i].parent.int
  false

proc mouseMoveNeedsRender*(b: var UiBuilder, mouse: Vec2): bool =
  ## Whether moving the mouse to `mouse` can change anything that depends on hover.
  ## Call between frames. If the hovered node stays the same, true only when the node (or an
  ## ancestor) has `WantsHover`. If it changes, true when a node (or ancestor) with
  ## `WantsHoverChanged` is entered or left, i.e. is an ancestor of only one of the old and new
  ## hovered nodes, or when either chain has `WantsHover`.
  if b.frame.nodes.len == 0:
    return true
  var transformStack: seq[UiAffine2] = @[identityAffine2()]
  var inverseStack: seq[UiAffine2] = @[identityAffine2()]
  let newIndex = b.pickHoveredIndex(0, 0, 0, mouse.x, mouse.y, transformStack, inverseStack)
  let newId = if newIndex >= 0: b.frame.nodes[newIndex].id else: noneNodeId()
  let oldId = b.previousOutput.hoveredId
  if newId == oldId:
    return b.hasFlagInChain(newIndex, {WantsHover})
  var oldIndex = -1
  if oldId != noneNodeId():
    oldIndex = b.currentNodeIndex(oldId, b.previousOutput.hoveredIndex)
    if oldIndex < 0:
      return true
  if b.anyHoverChangeWanted:
    return true
  b.hasFlagInChain(newIndex, {WantsHover}) or b.hasFlagInChain(oldIndex, {WantsHover}) or
    b.hasFlagOutsideChain(newIndex, oldIndex, {WantsHoverChanged}) or
    b.hasFlagOutsideChain(oldIndex, newIndex, {WantsHoverChanged})

proc markWantsHover(b: UiBuilder, nodeId: UiNodeId, indexHint: int) {.inline.} =
  let idx = b.currentNodeIndex(nodeId, indexHint)
  if idx >= 0 and idx < b.frame.nodes.len:
    b.frame.nodes[idx].addr.flags.incl WantsHoverChanged

proc wasHovered*(b: UiBuilder, nodeId: UiNodeId, includeChildren: bool = false, indexHint: int = -1): bool =
  ## Check if the given node was hovered. Also flags the node as wanting hover updates.
  b.markWantsHover(nodeId, indexHint)
  if nodeId == b.previousOutput.hoveredId:
    return true
  let prevIndex = b.previousNodeIndex(nodeId, indexHint)
  if prevIndex >= 0:
    return b.isHovered(b.previousFrame.addr, prevIndex, includeChildren)
  return false

proc wasHovered*(b: UiBuilder, n: ptr UiNode, includeChildren: bool = false, indexHint: int = -1): bool =
  ## Check if the given node was hovered.
  return b.wasHovered(n.id, includeChildren, indexHint)

proc wasHovered*(b: UiBuilder, includeChildren: bool = false): bool =
  ## Check if the current node was hovered.
  return b.wasHovered(b.currentNode, includeChildren, b.currentNodeIndex)

proc wasHovered*(b: UiBuilder, idx: int, includeChildren: bool = false): bool =
  ## Check if the node at idx was hovered.
  return b.wasHovered(b.frame.nodes[idx].addr, includeChildren, idx)

proc wasHeld*(b: UiBuilder, nodeId: UiNodeId, includeChildren: bool = false, indexHint: int = -1): bool =
  ## Check if the given node was pressed.
  if nodeId == b.previousOutput.heldId:
    return true
  let prevIndex = b.previousNodeIndex(nodeId, indexHint)
  if prevIndex >= 0:
    return b.isHeld(b.previousFrame.addr, prevIndex, includeChildren)
  return false

proc wasHeld*(b: UiBuilder, n: ptr UiNode, includeChildren: bool = false, indexHint: int = -1): bool =
  ## Check if the given node was pressed.
  return b.wasHeld(n.id, includeChildren, indexHint)

proc wasHeld*(b: UiBuilder, includeChildren: bool = false): bool =
  ## Check if the current node was pressed.
  return b.wasHeld(b.currentNode, includeChildren, b.currentNodeIndex)

proc wasHeld*(b: UiBuilder, idx: int, includeChildren: bool = false): bool =
  ## Check if the node at idx was pressed.
  return b.wasHeld(b.frame.nodes[idx].addr, includeChildren, idx)

proc holdPointer*(b: UiBuilder): Vec2 =
  ## Pointer position for hold-style widgets such as scrollbar tracks. A press and release
  ## within one frame leaves no held state, so this is the position of the press then.
  let input = b.frameCtx.input
  if MouseLeft in input.mouseDown:
    return input.mouse
  for i in countdown(b.uiEvents.high, 0):
    if b.uiEvents[i].kind == ueMouseDown and b.uiEvents[i].button == MouseLeft:
      return b.uiEvents[i].mouse
  input.mouse

proc wasPressed*(b: UiBuilder, nodeId: UiNodeId, includeChildren: bool = false, indexHint: int = -1): bool =
  ## Check if the given node was pressed.
  if nodeId == b.previousOutput.pressedId:
    return true
  let prevIndex = b.previousNodeIndex(nodeId, indexHint)
  if prevIndex >= 0:
    return b.isPressed(b.previousFrame.addr, prevIndex, includeChildren)
  return false

proc wasPressed*(b: UiBuilder, n: ptr UiNode, includeChildren: bool = false, indexHint: int = -1): bool =
  ## Check if the given node was pressed.
  return b.wasPressed(n.id, includeChildren, indexHint)

proc wasPressed*(b: UiBuilder, includeChildren: bool = false): bool =
  ## Check if the current node was pressed.
  return b.wasPressed(b.currentNode, includeChildren, b.currentNodeIndex)

proc wasPressed*(b: UiBuilder, idx: int, includeChildren: bool = false): bool =
  ## Check if the node at idx was pressed.
  return b.wasPressed(b.frame.nodes[idx].addr, includeChildren, idx)

proc wasGrabbed*(b: UiBuilder, idx: int, includeChildren: bool = false): bool =
  ## The left button is held on the node, or went down on it this frame (even if it was also
  ## released this frame). Use for track-style widgets that react to the pointer position.
  (MouseLeft in b.frameCtx.input.mouseDown and b.wasHeld(idx, includeChildren)) or
    b.wasPressed(idx, includeChildren)

proc wasClicked*(b: UiBuilder, nodeId: UiNodeId, includeChildren: bool = false, indexHint: int = -1): bool =
  ## Check if the given node was clicked.
  if nodeId == b.previousOutput.clickedId:
    return true
  let prevIndex = b.previousNodeIndex(nodeId, indexHint)
  if prevIndex >= 0:
    return b.isClicked(b.previousFrame.addr, prevIndex, includeChildren)
  return false

proc wasClicked*(b: UiBuilder, n: ptr UiNode, includeChildren: bool = false, indexHint: int = -1): bool =
  ## Check if the given node was clicked.
  return b.wasClicked(n.id, includeChildren, indexHint)

proc wasClicked*(b: UiBuilder, includeChildren: bool = false): bool =
  ## Check if the current node was clicked.
  return b.wasClicked(b.currentNode, includeChildren, b.currentNodeIndex)

proc wasClicked*(b: UiBuilder, idx: int, includeChildren: bool = false): bool =
  ## Check if the node at idx was clicked.
  return b.wasClicked(b.frame.nodes[idx].addr, includeChildren, idx)

proc wasDoubleClicked*(b: UiBuilder, nodeId: UiNodeId,
    includeChildren: bool = false, indexHint: int = -1): bool =
  ## Check if the given node received the second left click in a multi-click sequence.
  if b.previousOutput.clickedClickCount != 2:
    return false
  return b.wasClicked(nodeId, includeChildren, indexHint)

proc wasDoubleClicked*(b: UiBuilder, n: ptr UiNode,
    includeChildren: bool = false, indexHint: int = -1): bool =
  ## Check if the given node received the second left click in a multi-click sequence.
  return b.wasDoubleClicked(n.id, includeChildren, indexHint)

proc wasDoubleClicked*(b: UiBuilder, includeChildren: bool = false): bool =
  ## Check if the current node received the second left click in a multi-click sequence.
  return b.wasDoubleClicked(b.currentNode, includeChildren, b.currentNodeIndex)

proc wasDoubleClicked*(b: UiBuilder, idx: int,
    includeChildren: bool = false): bool =
  ## Check if the node at idx received the second left click in a multi-click sequence.
  return b.wasDoubleClicked(b.frame.nodes[idx].addr, includeChildren, idx)

proc wasDragged*(b: UiBuilder, nodeId: UiNodeId, includeChildren: bool = false, indexHint: int = -1): bool =
  ## Check if the given node was dragged (held and moved).
  if nodeId == b.previousOutput.draggedId:
    return true
  let prevIndex = b.previousNodeIndex(nodeId, indexHint)
  if prevIndex >= 0:
    return b.isDragged(b.previousFrame.addr, prevIndex, includeChildren)
  return false

proc wasDragged*(b: UiBuilder, n: ptr UiNode, includeChildren: bool = false, indexHint: int = -1): bool =
  ## Check if the given node was dragged.
  return b.wasDragged(n.id, includeChildren, indexHint)

proc wasDragged*(b: UiBuilder, includeChildren: bool = false): bool =
  ## Check if the current node was dragged.
  return b.wasDragged(b.currentNode, includeChildren, b.currentNodeIndex)

proc wasDragged*(b: UiBuilder, idx: int, includeChildren: bool = false): bool =
  ## Check if the node at idx was dragged.
  return b.wasDragged(b.frame.nodes[idx].addr, includeChildren, idx)

proc wasRightClicked*(b: UiBuilder, nodeId: UiNodeId, includeChildren: bool = false, indexHint: int = -1): bool =
  ## Check if the given node was right clicked.
  if nodeId == b.previousOutput.rightClickedId:
    return true
  let prevIndex = b.previousNodeIndex(nodeId, indexHint)
  if prevIndex >= 0:
    return b.isRightClicked(b.previousFrame.addr, prevIndex, includeChildren)
  return false

proc wasRightClicked*(b: UiBuilder, n: ptr UiNode, includeChildren: bool = false, indexHint: int = -1): bool =
  ## Check if the given node was right clicked.
  return b.wasRightClicked(n.id, includeChildren, indexHint)

proc wasRightClicked*(b: UiBuilder, includeChildren: bool = false): bool =
  ## Check if the current node was right clicked.
  return b.wasRightClicked(b.currentNode, includeChildren, b.currentNodeIndex)

proc wasRightClicked*(b: UiBuilder, idx: int, includeChildren: bool = false): bool =
  ## Check if the node at idx was right-clicked.
  return b.wasRightClicked(b.frame.nodes[idx].addr, includeChildren, idx)

proc beginDrag*(b: var UiBuilder): tuple[dragging: bool, began: bool] =
  ## Begin dragging for the current node if no drag is active.
  ## Returns (dragging, began) where `dragging` is true when the current node
  ## is the dragged node, and `began` is true only on the frame dragging started.
  if b.stack.len == 0:
    return (false, false)
  if b.dragData.nodeId != noneNodeId():
    let isDragging = b.dragData.nodeId == b.currentNode.id
    return (isDragging, false)
  # No drag active — start drag for current node if it is interacted and left button is down.
  # Require hover/held/pressed/dragged to avoid auto-starting drag without user interaction.
  let interacted = b.wasDragged()
  if interacted and MouseLeft in b.frameCtx.input.mouseDown:
    b.dragData = DragData(nodeId: b.currentNode.id)
    return (true, true)
  return (false, false)

proc setDragData*(b: var UiBuilder, userData: UiDragUserData) =
  ## Set the application-defined data for the current drag.
  if b.dragData.nodeId != noneNodeId():
    b.dragData.userData = userData

proc setDragUiCallback*(b: var UiBuilder, cb: UiDragUiCallback) =
  ## Set the callback that builds tooltip contents for the current drag.
  if b.dragData.nodeId != noneNodeId():
    b.dragData.uiCallback = cb

proc beginDrop*(b: var UiBuilder, includeChildren = true): bool =
  ## Returns true when the mouse is hovered over the current node while drag data exists.
  if b.dragData.nodeId == noneNodeId():
    return false
  return b.wasHovered(includeChildren)

proc endDrop*(b: var UiBuilder, canDrop: bool): bool =
  ## Store target acceptance even while dragging, and report a successful release
  ## (left-button release for in-app drags, OS drop for external drags).
  b.dragData.canDrop = canDrop
  let released = b.dragReleased()
  if released and b.isExternalDrag():
    b.externalDropConsumed = true
  return canDrop and released

proc externalDragData*(b: UiBuilder): UiExternalDragUserData =
  ## Payload of the active external (OS) drag, or nil when the active drag is
  ## not external.
  if not b.isExternalDrag():
    return nil
  let userData = b.dragData.userData
  if userData != nil and userData of UiExternalDragUserData:
    return UiExternalDragUserData(userData)
  return nil

proc buildDragUi(b: var UiBuilder) =
  if b.dragData.nodeId == noneNodeId():
    return

  let overlayIdx = b.currentNodeIndex(b.overlays)
  let attached = b.beginAttach(overlayIdx)
  try:
    discard b.beginNodeId("drag-tooltip")
    let uiCallback = b.dragData.uiCallback
    if uiCallback != nil:
      let userData = b.dragData.userData
      let canDrop = b.dragData.canDrop
      uiCallback(b, userData, canDrop)
    let input = b.frameCtx.input
    discard b.offsets(input.mouse.x, input.mouse.y, 0, 0).pivot(0, 1).finishAnchors().noHover()
    discard b.endNode()
  finally:
    if attached:
      b.endAttach()

when defined(nuiDebug):
  proc buildDebugHoverTooltip(b: var UiBuilder) =
    if b.showDebugPanel or ModAlt notin b.frameCtx.input.modsDown:
      return

    let hoveredIndex = b.hoveredNodeIndex()
    if hoveredIndex < 0:
      return

    let hovered = b.previousFrame.nodes[hoveredIndex]
    let absolutePos = b.absoluteNodePosPrev(hovered.id, hoveredIndex)
    var details = hovered.nodeDebugName()
    details.add("\nindex=" & $hoveredIndex & " id=" & $nodeIdValue(hovered.id))
    details.add("\npos=(" & fmt2(absolutePos.x) & ", " & fmt2(absolutePos.y) & ")" &
      " size=(" & fmt2(hovered.size.x) & ", " & fmt2(hovered.size.y) & ")")
    details.add("\nflags=" & $hovered.flags)

    let textIndex = int(hovered.textIndex) - 1
    if textIndex >= 0 and textIndex < b.previousFrame.texts.len:
      let nodeText = b.previousFrame.texts[textIndex]
      details.add("\ntext=\"" & nodeText.text.value & "\"" &
        " font=" & $nodeText.fontId & " size=" & fmt2(nodeText.fontSize) &
        " flags=" & $nodeText.textFlags)

    let styleIndex = int(hovered.styleIndex) - 1
    if styleIndex >= 0 and styleIndex < b.previousFrame.styles.len:
      let style = b.previousFrame.styles[styleIndex]
      details.add("\nstyle=" & $styleIndex &
        " padding=(" & fmt2(style.paddingX) & ", " & fmt2(style.paddingY) & ")" &
        " border=" & fmt2(style.borderWidth) &
        " corner=" & fmt2(style.cornerRadius))
    else:
      details.add("\nstyle=default")

    let overlayIndex = b.currentNodeIndex(b.overlays)
    let parentIndex = if overlayIndex >= 0: overlayIndex else: 0
    let attached = b.beginAttach(parentIndex)
    try:
      discard b.beginNodeId("debug-hover-tooltip")
      discard b.copyStyleIndex(UiStyleIndexTooltip)
      discard b.copyTextStyleIndex(UiStyleIndexSmallText)
      discard b.fit().fillBackground().noHover().noChildHover()
      discard b.text(details)
      let mouse = b.frameCtx.input.mouse
      discard b.offsets(mouse.x + 1.0'f32, mouse.y + 1.0'f32, 0, 0)
      discard b.pivot(0, 0).finishAnchors()
      discard b.endNode()
    finally:
      if attached:
        b.endAttach()

template node*(b: var UiBuilder, body: untyped): untyped =
  ## Create an anonymous child node, execute body in its context, then close it.
  block:
    prof("node")
    discard b.beginNode()
    when not defined(nimony) and defined(nuiDebug):
      let info = instantiationInfo(-1, fullPaths = true)
      b.currentNode.debugSourceFile = info.filename
      b.currentNode.debugSourceLine = info.line.int32
      b.currentNode.debugSourceColumn = info.column.int32
    body
    discard b.endNode()

proc beginAttach*(b: var UiBuilder, parentIdx: int): bool =
  ## Pushes the existing node at parentIdx as the current node. Use `endAttach` to pop it and restore the previous current node.
  if parentIdx >= 0 and parentIdx < b.frame.nodes.len:
    # An external build is not copied with its originating cached subtree.
    var ancestor = if b.stack.len > 0: b.stack[^1] else: -1
    while ancestor >= 0:
      if CacheSubtree in b.frame.nodes[ancestor].flags:
        var targetAncestor = parentIdx
        while targetAncestor >= 0 and targetAncestor != ancestor:
          targetAncestor = int(b.frame.nodes[targetAncestor].parent)
        if targetAncestor < 0:
          b.frame.nodes[ancestor].flags.excl CacheSubtree
      ancestor = int(b.frame.nodes[ancestor].parent)
    b.stack.add parentIdx
    b.nodeIdStack.add b.frame.nodes[parentIdx].id
    b.currentNode = b.frame.nodes[parentIdx].addr
    if b.currentNode.parent >= 0:
      b.currentParent = b.frame.nodes[b.currentNode.parent].addr
    else:
      b.currentParent = nil
    return true
  return false

proc endAttach*(b: var UiBuilder) =
  ## Restores the previous current node.
  discard b.stack.pop()
  discard b.nodeIdStack.pop()
  if b.stack.len > 0:
    b.currentNode = b.frame.nodes[b.stack[^1]].addr
  else:
    b.currentNode = cast[ptr UiNode](b.sentinelNode)
  if b.currentNode.parent >= 0:
    b.currentParent = b.frame.nodes[b.currentNode.parent].addr
  else:
    b.currentParent = nil

template withParent*(b: var UiBuilder, parentIdx: int, body: untyped): untyped =
  ## Execute body with parentIdx as the current parent. Restores the previous parent afterwards.
  block:
    let attached = b.beginAttach(parentIdx)
    try:
      body
    finally:
      if attached:
        b.endAttach()

template withParent*(b: var UiBuilder, parentId: UiNodeId, body: untyped): untyped =
  ## Execute body with the node identified by parentId as the current parent.
  let parentIdx = b.currentNodeIndex(parentId)
  b.withParent(parentIdx):
    body

template withLast*(b: var UiBuilder, body: untyped): untyped =
  ## Execute body with the node last ended node as the current parent.
  b.withParent(b.lastNodeIndex):
    body

proc renderUnder*(b: var UiBuilder, parentIdx: int) =
  ## Cause the current node to render under the node at parentIdx.
  ## The node is added to the parent's render child chain (renderChildLast/renderSibling linked list).
  if parentIdx < 0 or parentIdx >= b.frame.nodes.len:
    return
  if b.stack.len <= 0:
    return
  let currentIdx = b.stack[^1]
  if currentIdx < 0 or currentIdx >= b.frame.nodes.len:
    return
  var currentNode = b.frame.nodes[currentIdx].addr
  currentNode.renderParent = parentIdx.int32
  var parentNode = b.frame.nodes[parentIdx].addr
  if parentNode.renderChildLast >= 0:
    currentNode.renderSibling = b.frame.nodes[parentNode.renderChildLast].renderSibling
    b.frame.nodes[parentNode.renderChildLast].renderSibling = currentIdx.int32
  else:
    currentNode.renderSibling = currentIdx.int32
  parentNode.renderChildLast = currentIdx.int32

template nodeWithId*(b: var UiBuilder, id: UiNodeId, body: untyped): untyped =
  ## Create a child node with a deterministic ID derived from the string key.
  block:
    prof("node")
    discard b.beginNodeWithId(id)
    when not defined(nimony) and defined(nuiDebug):
      let info = instantiationInfo(-1, fullPaths = true)
      b.currentNode.debugSourceFile = info.filename
      b.currentNode.debugSourceLine = info.line.int32
      b.currentNode.debugSourceColumn = info.column.int32
    body
    discard b.endNode()

template node*(b: var UiBuilder, key: string, body: untyped): untyped =
  ## Create a child node with a deterministic ID derived from the string key.
  block:
    prof("node")
    discard b.beginNodeId(key)
    when not defined(nimony) and defined(nuiDebug):
      let info = instantiationInfo(-1, fullPaths = true)
      b.currentNode.debugSourceFile = info.filename
      b.currentNode.debugSourceLine = info.line.int32
      b.currentNode.debugSourceColumn = info.column.int32
    body
    discard b.endNode()

template node*(b: var UiBuilder, key: uint64, body: untyped): untyped =
  ## Create a child node with a deterministic ID derived from the uint64 key.
  block:
    prof("node")
    discard b.beginNodeId(key)
    when not defined(nimony) and defined(nuiDebug):
      let info = instantiationInfo(-1, fullPaths = true)
      b.currentNode.debugSourceFile = info.filename
      b.currentNode.debugSourceLine = info.line.int32
      b.currentNode.debugSourceColumn = info.column.int32
    body
    discard b.endNode()

template layoutVertical*(b: var UiBuilder, body: untyped): untyped =
  ## Create an anonymous vertical layout node.
  block:
    prof("layoutVertical")
    discard b.beginNode().layout(LayoutVertical)
    when not defined(nimony) and defined(nuiDebug):
      let info = instantiationInfo(-1, fullPaths = true)
      b.currentNode.debugSourceFile = info.filename
      b.currentNode.debugSourceLine = info.line.int32
      b.currentNode.debugSourceColumn = info.column.int32
    body
    discard b.endNode()

template layoutHorizontal*(b: var UiBuilder, body: untyped): untyped =
  ## Create an anonymous horizontal layout node.
  block:
    prof("layoutHorizontal")
    discard b.beginNode().layout(LayoutHorizontal)
    when not defined(nimony) and defined(nuiDebug):
      let info = instantiationInfo(-1, fullPaths = true)
      b.currentNode.debugSourceFile = info.filename
      b.currentNode.debugSourceLine = info.line.int32
      b.currentNode.debugSourceColumn = info.column.int32
    body
    discard b.endNode()

template layoutVerticalReverse*(b: var UiBuilder, body: untyped): untyped =
  ## Create an anonymous vertical reverse layout node.
  block:
    prof("layoutVerticalReverse")
    discard b.beginNode().layout(LayoutVertical).reverseLayout()
    when not defined(nimony) and defined(nuiDebug):
      let info = instantiationInfo(-1, fullPaths = true)
      b.currentNode.debugSourceFile = info.filename
      b.currentNode.debugSourceLine = info.line.int32
      b.currentNode.debugSourceColumn = info.column.int32
    body
    discard b.endNode()

template layoutHorizontalReverse*(b: var UiBuilder, body: untyped): untyped =
  ## Create an anonymous horizontal reverse layout node.
  block:
    prof("layoutHorizontalReverse")
    discard b.beginNode().layout(LayoutHorizontal).reverseLayout()
    when not defined(nimony) and defined(nuiDebug):
      let info = instantiationInfo(-1, fullPaths = true)
      b.currentNode.debugSourceFile = info.filename
      b.currentNode.debugSourceLine = info.line.int32
      b.currentNode.debugSourceColumn = info.column.int32
    body
    discard b.endNode()

template layoutVertical*(b: var UiBuilder, key: string, body: untyped): untyped =
  ## Create a vertical layout node with a deterministic ID from the string key.
  block:
    prof("layoutVertical")
    discard b.beginNodeId(key).layout(LayoutVertical)
    when not defined(nimony) and defined(nuiDebug):
      let info = instantiationInfo(-1, fullPaths = true)
      b.currentNode.debugSourceFile = info.filename
      b.currentNode.debugSourceLine = info.line.int32
      b.currentNode.debugSourceColumn = info.column.int32
    body
    discard b.endNode()

template layoutHorizontal*(b: var UiBuilder, key: string, body: untyped): untyped =
  ## Create a horizontal layout node with a deterministic ID from the string key.
  block:
    prof("layoutHorizontal")
    discard b.beginNodeId(key).layout(LayoutHorizontal)
    when not defined(nimony) and defined(nuiDebug):
      let info = instantiationInfo(-1, fullPaths = true)
      b.currentNode.debugSourceFile = info.filename
      b.currentNode.debugSourceLine = info.line.int32
      b.currentNode.debugSourceColumn = info.column.int32
    body
    discard b.endNode()

template layoutVerticalReverse*(b: var UiBuilder, key: string, body: untyped): untyped =
  ## Create a vertical reverse layout node with a deterministic ID from the string key.
  block:
    prof("layoutVerticalReverse")
    discard b.beginNodeId(key).layout(LayoutVertical).reverseLayout()
    when not defined(nimony) and defined(nuiDebug):
      let info = instantiationInfo(-1, fullPaths = true)
      b.currentNode.debugSourceFile = info.filename
      b.currentNode.debugSourceLine = info.line.int32
      b.currentNode.debugSourceColumn = info.column.int32
    body
    discard b.endNode()

template layoutHorizontalReverse*(b: var UiBuilder, key: string, body: untyped): untyped =
  ## Create a horizontal reverse layout node with a deterministic ID from the string key.
  block:
    prof("layoutHorizontalReverse")
    discard b.beginNodeId(key).layout(LayoutHorizontal).reverseLayout()
    when not defined(nimony) and defined(nuiDebug):
      let info = instantiationInfo(-1, fullPaths = true)
      b.currentNode.debugSourceFile = info.filename
      b.currentNode.debugSourceLine = info.line.int32
      b.currentNode.debugSourceColumn = info.column.int32
    body
    discard b.endNode()
