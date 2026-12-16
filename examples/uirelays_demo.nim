## Nuigi demo hosted by the uirelays app (`nuigi/uirelays_app`). Nim 2 only.
import nuigi/uirelays_app

var app: UirelaysApp

proc renderUi(app: var UirelaysApp) =
  discard

proc main() =
  var config = defaultUirelaysAppConfig("nuigi (uirelays)", 1280, 900)
  app.init(config, renderUi)
  app.showDemoWindow = true
  app.showDebugPanel = false
  app.run()
  app.deinit()

main()
