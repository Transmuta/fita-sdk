import Fita

/// The session recording: pictures of the app's screens made only of flat blocks, with where the user touched, which
/// screens they went through and when an error happened.
///
/// ```swift
/// import Fita
/// import FitaReplay
///
/// Fita.start(key: "fita_br_pub_…")
/// FitaReplay.install()
/// ```
///
/// No text, no image and nothing typed is ever in a picture: the SDK draws the blocks by where each view is, and does not
/// look at the screen. The app may show a piece of a screen (`show`); a field for typing never shows. Whether it records,
/// and how much, is chosen in Fita, where it starts off.
public enum FitaReplay {
    private struct State {
        var ignored: [String] = []
        var session: Session?
        var isOff = false
    }

    private static let state = Locked(State())

    /// Turns it on. Call it right after `Fita.start`. `true` if it did; without `Fita.start` before it, in `development`
    /// and outside iOS, it does nothing.
    @discardableResult
    public static func install() -> Bool {
        #if os(iOS)
        return install(through: FitaBridge.onReplay, watch: ScreenCamera.watch)
        #else
        return false
        #endif
    }

    /// Nothing is recorded from here on, whatever Fita says, until the app opens again.
    public static func off() {
        let session = state.withLock { state in
            state.isOff = true
            return state.session
        }
        session?.closed()
    }

    /// Screens never to record, besides the ones chosen in Fita, by their names there (`/checkout`, `/account/*`). Call it
    /// before `install`.
    public static func ignoreScreens(_ names: String...) {
        ignoreScreens(names)
    }

    /// The same, for the Fita packages that get the names in a list.
    @_spi(Fita)
    public static func ignoreScreens(_ names: [String]) {
        state.withLock { $0.ignored += names }
    }

    /// `through`: how the SDK gets who listens. `watch`: puts a camera on the session.
    static func install(
        through hand: ((any ReplayLink) -> any ReplayListener) -> Bool, watch: (Session) -> Void
    ) -> Bool {
        let (ignored, isOn, isOff) = state.withLock { ($0.ignored, $0.session != nil, $0.isOff) }
        if isOn || isOff { return isOn }
        let isTaken = hand { link in
            let session = Session(link, ignored: ignored) { ended in
                state.withLock { state in if state.session === ended { state.session = nil } }
            }
            state.withLock { $0.session = session }
            return session
        }
        guard isTaken, let session = state.withLock({ $0.session }) else { return false }
        watch(session)
        return true
    }

    /// As the app was when it opened. Only the tests ask.
    static func reset() { state.withLock { $0 = State() } }
}
