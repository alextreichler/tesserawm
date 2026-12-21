// The `tessera` binary: the window manager plus its CLI. Configure it with
// ~/.config/tessera/tessera.toml (`tessera config init`); no Swift needed.
//
// Prefer config in code, penrose-style? Replace this file with something like:
//
//     import Tessera
//     var config = Config(settings: Settings())
//     config.keys["A-g"] = Actions.modify { $0.rotateDown() }
//     config.manageHook = { w in w.appName == "Zoom" ? .float : nil }
//     WindowManager(config).run()
import Tessera
import Foundation

exit(TesseraCLI.main())
