// The scenario on Linux (and on a Mac, without a simulator), with the real core. Here there is no
// `UIViewController` and no `NSException`: the screen comes in through the screen call, and the error that escapes
// goes down the same path the Objective-C hook uses on iOS (recorded on the spot), followed by the `abort()` with
// which the runtime ends the app, which the signal records too.
@_spi(Testing) import Fita
import Foundation
import Scenario

let command = CommandLine.arguments.dropFirst().first ?? ""
let platform = Scenario.Platform(
    showScreen: { Fita.screen("checkout") },
    crash: { reason in
        Fita.recordUncaughtException(type: "NSInternalInconsistencyException", reason: reason)
        FileHandle.standardError.write(
            Data("*** Terminating app due to uncaught exception 'NSInternalInconsistencyException', reason: '\(reason)'\n".utf8))
        abort()
    }
)
Scenario.begin(command)
exit(await Scenario.main(command, platform))
