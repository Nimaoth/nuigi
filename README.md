# Nuigi

Nuigi is a backend agnostic, immediate mode UI library written in Nim. The core library doesn't have any dependencies, and it has experimental SDL3 and uirelays based window creation/input handling/rendering.

It is under active development and its APIs may still change.

[Check out the online demo](https://nimaoth.github.io/nuigi/nuigi-demo.html)


I'm also using this library for [Nev](https://github.com/Nimaoth/Nev) and some other tools.

![Nuigi screenshots](screenshots/overview.png)

## Features

Some of these things are very experimental or basic.

- **Immediate mode**: build the UI every frame or only on events, without a retained widget tree.
- **Stable state**: node IDs persist across frames, so hover, press, focus, text cursors, scroll positions, window positions and animations survive rebuilds.
- **Automatic storage cleanup**: per-node storage is garbage collected once its node is no longer built.
- **Backend agnostic**: emits render commands (rectangles, text, images, clipping, transforms, custom vertices); bring your own renderer.
- **Hosts**: SDL3 host (Windows and WebAssembly), ANSI true-color terminal backend with Unicode cell-aware text, and a uirelays host.
- **Layout**: vertical and horizontal stacks, anchors, flexbox, CSS-style grid, table layouts and custom layouts.
- **Sizing**: fill, fit, fixed size and min/max constraints, including content-driven sizing.
- **Animation**: immediate and delayed animation of position, size, color and transform.
- **Theming**: named theme styles you can override, with a live theme editor.
- **Widgets**: label, button, checkbox, slider, drag float (1 to 4 components), color picker, text field, collapsing header, tab bar, menu, scroll box, highlighted text and plots.
- **Lists and tables**: list tables, tree tables, and dynamic, anchored and cursor-anchored virtual lists for large data sets.
- **Windows and docking**: draggable and resizable windows, and a dock layout with split panes and tabs.
- **Text**: UTF-8 grapheme-aware editing and wrapping, with system font discovery on Windows and Linux.
- **Input**: keyboard focus and activation, drag and drop within the UI and from the OS.
- **Caching**: `reuseCachedNode` reuses rendered textures for widgets that have not changed.
- **Images**: optional SVG rendering.
- **Debugging**: node inspector debug panel (node picking, previous-frame view, trace mode), in-app profiler, and source locations with the `nuiDebug` define.
- **Accessibility**: built-in controls support keyboard focus. An AccessKit bridge for screen readers is in development (Windows only).
- **Compilers**: Nim 2 and nimony.

## Building

```text
nim -r build.nim all            # SDL3, FreeType, HarfBuzz and FriBidi dependencies, then the SDL demo
nim -r build.nim demo           # SDL3 demo (examples/demo.nim)
nim -r build.nim terminal-demo  # terminal demo (examples/terminal_demo.nim)
nim -r build.nim uirelays-demo  # uirelays demo (examples/uirelays_demo.nim)
nim -r build.nim test           # test suite with Nim 2 (use --nimony for nimony)
```

## Examples

Each frame follows the same lifecycle: begin the frame with the viewport size and input, build nodes, end the frame, then render the emitted commands.

### Terminal

```nim
import nuigi
import nuigi/widgets
import nuigi/backend/terminal/terminal

proc main() =
  var terminal: TerminalBackend
  var ui = newTerminalBuilder()
  terminal.init()
  defer: terminal.deinit()

  var running = true
  while running:
    let input = terminal.pollInput()
    if KeyQ in input.keysPressed:
      running = false
      continue

    ui.beginUiFrame(terminal.width.float32, terminal.height.float32, input)
    ui.layoutVertical:
      ui.label("hello from the terminal")
    ui.endUiFrame()
    terminal.render(ui)

main()
```

`examples/terminal_demo.nim` shows a complete event loop that hosts the shared demo window and debug panel.

### SDL3 host

```nim
import nuigi
import nuigi/sdl3_app
import nuigi/widgets
import nuigi/widgets/windows

var app: Sdl3App
var enabled = false
var volume: float32 = 0.5'f32
var name = ""

proc renderUi(app: var Sdl3App) =
  app.ui.window("Settings", 100, 100, 400, 300):
    app.ui.layoutVertical:
      if app.ui.button("click me"):
        echo "clicked"
      discard app.ui.checkbox("enable", enabled)
      discard app.ui.slider(volume, 0, 1)
      discard app.ui.textField(name, "type here...")
      app.ui.label("just text")

proc main() =
  app.init(defaultSdl3AppConfig("nuigi", 1280, 720), renderUi)
  app.run()
  app.deinit()

main()
```

The host opens the window, begins the frame and calls `renderUi`, so `renderUi` only builds nodes. Keep the `Sdl3App` at a stable address while it is initialized; a global variable works. `examples/demo.nim` shows every feature.

### Nodes

Nodes can be built in any proc that takes a `var UiBuilder`, such as a helper called from `renderUi` (use `app.ui`) or the code between `beginUiFrame` and `endUiFrame`.

```nim
import nuigi

proc buildNodes(ui: var UiBuilder) =
  ui.layoutVertical:
    ui.node:
      ui.debugName("header")
      discard ui.fit().text("hello")
    ui.node:
      ui.debugName("box")
      discard ui.fillX().size(200, 100)
      discard ui.text("a sized box")
```

### Widgets

Widgets come from `nuigi/widgets`. Application state lives in your own variables; widgets that edit a value take it as `var`.

```nim
import nuigi
import nuigi/widgets

var enabled = false
var value: float32 = 0.5'f32
var text = ""
var activeTab = 0

proc buildWidgets(ui: var UiBuilder) =
  ui.layoutVertical:
    if ui.button("click me"):
      echo "clicked"
    discard ui.checkbox("enable", enabled)
    discard ui.slider(value, 0, 1)
    discard ui.textField(text, "type here...")
    ui.label("just text")

  ui.tabBar(["General", "Advanced"], activeTab):
    case activeTab
    of 0:
      ui.label("general settings")
    else:
      ui.label("advanced settings")
```

### Windows

Windows are built inside a window space. The SDL3 host creates one for you; in a custom loop, call `ui.windowSpace()` after `beginUiFrame`.

```nim
import nuigi
import nuigi/widgets
import nuigi/widgets/windows

proc buildWindows(ui: var UiBuilder) =
  ui.window("Settings", 100, 100, 400, 300):
    ui.layoutVertical:
      ui.label("a window with widgets")
      if ui.button("ok"):
        echo "ok"
```

#### Docking

Pass a `DockSpace` to `windowSpace` to let windows dock. The `window` calls
stay the same; the dock layout decides whether each window floats or is docked.
Windows that are not in the layout float at the geometry given to `window`.

```nim
import nuigi
import nuigi/widgets
import nuigi/widgets/dock_layout
import nuigi/widgets/windows

var layout = initDockLayout()
layout.dockWindow("Scene")                          # fills the space
layout.dockWindow("Outline", "", DockLeft, 0.25)    # left quarter of the space
layout.dockWindow("Log", "Scene", DockBottom, 0.3)  # split below Scene
layout.dockWindow("Console", "Log", DockCenter)     # tab next to Log
let dock = newDockSpace(layout)

proc buildDocked(ui: var UiBuilder) =
  ui.windowSpace(dock)
  ui.window("Scene", 0, 0, 400, 300):
    ui.label("docked")
```

### Custom host

To use nuigi with your own renderer, create the builder with your text callbacks: `measureText` shapes and wraps text into a `UiTextArrangement`, and the optional `buildTextMesh` turns an arrangement into vertices for your renderer. `src/nuigi/sdl3_app.nim` (`arrangeSdl3Text`, `meshSdl3Text`) and `src/nuigi/uirelays_app.nim` (`uirelaysMeasureText`) contain complete implementations.

```nim
import nuigi
import nuigi/widgets

proc myMeasureText(text: openArray[char], fontId: UiFontId, fontSize: float32,
    maxWidth: float32, textFlags: UiTextFlags): UiTextArrangement {.raises: [].} =
  discard # shape and wrap `text` with your font layer

var ui = newBuilder(myMeasureText, textHeight = 16.0'f32)

proc buildFrame(viewW, viewH: float32, input: UiInputSnapshot) =
  ui.beginUiFrame(viewW, viewH, input)
  ui.layoutVertical:
    ui.label("custom host")
  ui.endUiFrame()
```

## Documentation

There's no documentation yet other than the code docs, but you can check out the [demo code](./src/nuigi/demo/demo_window.nim)
