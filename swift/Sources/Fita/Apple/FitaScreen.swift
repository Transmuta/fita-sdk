#if canImport(SwiftUI)
import SwiftUI

extension View {
    /// Counts this SwiftUI screen as viewed, each time it appears: `.fitaScreen("checkout")`.
    public func fitaScreen(_ name: String) -> some View {
        onAppear { Fita.screen(name) }
    }
}
#endif
