#if canImport(SwiftUI)
import SwiftUI

extension View {
    /// Counts this SwiftUI screen as viewed, each time it appears: `.fitaScreen("checkout")`.
    public func fitaScreen(_ name: String) -> some View {
        onAppear {
            Fita.screen(name)
            #if canImport(UIKit) && !os(watchOS)
            // the device traces: the controller SwiftUI put around it is appearing now, and has no name
            DrawingHooks.named(name)
            #endif
        }
    }
}
#endif
