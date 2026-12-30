#if canImport(ObjectiveC)
import Foundation
import ObjectiveC

/// A method replaced by a block, which can be put back. One that somebody else replaced later stays where it is: taking
/// it out would take theirs too, and the block only passes the call on.
package final class Swizzle: @unchecked Sendable {
    private let method: Method
    private let before: IMP
    private let ours: IMP

    /// `make` receives the implementation from before. `nil` if the class does not have the method.
    package init?(_ type: AnyClass, _ selector: Selector, _ make: (IMP) -> Any) {
        guard let method = class_getInstanceMethod(type, selector) else { return nil }
        self.method = method
        before = method_getImplementation(method)
        ours = imp_implementationWithBlock(make(before))
        method_setImplementation(method, ours)
    }

    /// `false` if it had to stay.
    package func undo() -> Bool {
        guard method_getImplementation(method) == ours else { return false }
        method_setImplementation(method, before)
        return true
    }
}
#endif
