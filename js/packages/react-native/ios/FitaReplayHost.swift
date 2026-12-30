// The session recording (FitaReplay, of Fita's iOS SDK), for @fita-sh/react-native-replay: only in the app that has that
// package, whose podspec puts the FitaReplay product in this pod. It is here, and not there, because this pod is the one
// with the Swift package inside: the recording has to be of the same Fita that FitaNativeBridge starts. The other package
// finds FitaReplayHost by its name, and says what React Native's views are (FitaReplayViews).
#if canImport(FitaReplay)
@_spi(Fita) import Fita
@_spi(Fita) import FitaReplay
import UIKit

/// What `ReactViews` answers, in js/packages/react-native-replay/ios: the same names, there in Objective-C.
@MainActor
@objc(FitaReplayViews)
protocol ReplayViews: NSObjectProtocol, Sendable {
    /// 0: like any other view; 1: picked; 2: quiet; 3: a text; 4: the tab that is open.
    @objc(kindOfView:) func kind(of view: UIView) -> Int
    /// Shown, covered, or `nil`: the app did not say.
    @objc(choiceForView:) func choice(for view: UIView) -> NSNumber?
    @objc(isPlainClass:) func isPlain(_ type: AnyClass) -> Bool
    @objc(wordsInView:) func words(in view: UIView) -> NSAttributedString?
    @objc(isTouchableView:) func isTouchable(_ view: UIView) -> Bool
}

@objc(FitaReplayHost)
final class FitaReplayHost: NSObject {
    @objc(startIgnoring:views:)
    static func start(ignoring names: [String], views: any ReplayViews) {
        FitaReplay.ignoreScreens(names)
        DispatchQueue.main.async {
            MainActor.assumeIsolated { FitaReplayBridge.use(ReactNativeViews(views)) }
            if !FitaReplay.install() { NSLog("[fita] the session recording is not on in this app.") }
        }
    }

    /// Empty ids: the user did not consent, and nothing stays on the device.
    @objc(visitOf:session:startedAt:)
    static func visit(of visitorId: String, session: String, startedAt: Double) {
        let isKnown = !visitorId.isEmpty && !session.isEmpty
        FitaBridge.visit(visitorId: isKnown ? visitorId : nil, sessionId: isKnown ? session : "", startedAt: startedAt)
    }

    @objc(failed:where:)
    static func failed(_ message: String, where place: String) {
        FitaBridge.failed(message, where: place)
    }

    @objc static func off() {
        FitaReplay.off()
    }
}

private final class ReactNativeViews: FitaReplayBridge.Views {
    private let views: any ReplayViews

    init(_ views: any ReplayViews) {
        self.views = views
        super.init()
    }

    override func kind(of view: UIView) -> FitaReplayBridge.Kind {
        switch views.kind(of: view) {
        case 0: return .usual
        case 2: return .quiet
        case 3: return .text
        case 4: return .tab
        default: return .picked
        }
    }

    override func choice(for view: UIView) -> Bool? { views.choice(for: view)?.boolValue }
    override func isPlain(_ type: UIView.Type) -> Bool { views.isPlain(type) }
    override func words(in view: UIView) -> NSAttributedString? { views.words(in: view) }
    override func isTouchable(_ view: UIView) -> Bool { views.isTouchable(view) }
}
#endif
