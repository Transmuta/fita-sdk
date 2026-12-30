#if os(iOS)
import UIKit

extension FitaReplay {
    /// The `accessibilityIdentifier` of a piece to show, for a storyboard.
    static let shows = "fita-show"
    /// And of one to cover.
    static let covers = "fita-cover"

    @MainActor static let chosen = NSMapTable<UIView, NSNumber>.weakToStrongObjects()

    /// Shows this piece of the screen as it is, with what is in it: only for what is the same for every user. The fields in
    /// it, a web page and a video stay covered. In a storyboard, it is the accessibility identifier `fita-show`.
    ///
    /// SwiftUI is shown by the whole `UIHostingController`, with its `view`: what is inside it cannot be told apart.
    @MainActor
    public static func show(_ view: UIView) {
        chosen.setObject(true, forKey: view)
    }

    /// Covers this piece whole, with not even its blocks: also inside one that shows. In a storyboard, it is the
    /// accessibility identifier `fita-cover`.
    @MainActor
    public static func cover(_ view: UIView) {
        chosen.setObject(false, forKey: view)
    }
}

/// For the Fita packages of frameworks with views of their own (React Native): what each of these views is, as far as
/// covering it goes. Everything else about the recording stays the same. It is not for the app.
@_spi(Fita)
@MainActor
public enum FitaReplayBridge {
    static var views = Views()

    /// Asks `next` about each view, from now on.
    public static func use(_ next: Views) {
        views = next
    }

    /// What the framework says a view is.
    public enum Kind: Sendable {
        /// Like any other view of UIKit's.
        case usual
        /// Something to pick, or typed: always the same grey, and a touch on it is not told.
        case picked
        /// The same grey, for what is in it.
        case quiet
        /// It writes a text by itself, and which one is not known: one bar.
        case text
        /// The one selected of a row of tabs, when the app says that they are tabs.
        case tab
    }

    /// What the framework knows of its views. Called for each view of each picture.
    @MainActor
    open class Views {
        /// One that knows nothing: every view is one of UIKit's.
        public init() {}

        /// What this view is.
        open func kind(of view: UIView) -> Kind { .usual }

        /// Did the app say to show it (`true`), or to cover it (`false`)? `nil`: neither.
        open func choice(for view: UIView) -> Bool? { nil }

        /// Does this class of the framework's draw nothing by itself, but a background under what it holds? The framework
        /// may also take what is in one out of it.
        open func isPlain(_ type: UIView.Type) -> Bool { false }

        /// The text it draws, for a view that is not a `UILabel`: only its lines and its colour are taken from it. `nil`: none.
        open func words(in view: UIView) -> NSAttributedString? { nil }

        /// Does it hear touches, by a way of the framework's that UIKit does not know? The keys of a keypad are found by it.
        open func isTouchable(_ view: UIView) -> Bool { false }

        /// The colour of its background, when UIKit's own does not say it.
        open func background(of view: UIView) -> UIColor? { nil }
    }
}
#endif
