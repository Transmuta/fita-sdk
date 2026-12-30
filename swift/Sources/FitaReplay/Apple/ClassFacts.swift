#if os(iOS)
import ObjectiveC
import UIKit

/// What is known of a class of views, found out once.
struct ClassFacts {
    enum Kind {
        case label, image, progress, other
    }

    /// What is from somewhere else, or draws by itself: by name, so that no app links what it does not use.
    private static let elsewhere: Set<String> = [
        "WKWebView", "UIWebView", "MKMapView", "GMSMapView", "MGLMapView", "MLNMapView", "SKView", "SCNView", "MTKView", "GLKView",
        "ARView", "PDFView", "QLPreviewView", "AVPlayerView", "_UIRemoteView", "_UISceneLayerHostContainerView", "UIKBKeyplaneView",
    ]
    private static let elsewhereLayers: Set<String> = [
        "AVPlayerLayer", "AVCaptureVideoPreviewLayer", "AVSampleBufferDisplayLayer", "CAMetalLayer", "CAEAGLLayer", "CALayerHost",
    ]

    let role: Look.Role
    let kind: Kind
    /// It is not the system's, and so may draw anything.
    let isForeign: Bool
    /// It draws by itself.
    let isDrawing: Bool
    /// `UIView` itself, which says nothing of what it is for.
    let isBare: Bool

    @MainActor
    init(_ type: UIView.Type) {
        isForeign = !ClassFacts.isSystem(type)
        isBare = type == UIView.self
        kind = ClassFacts.kind(type)
        isDrawing = isForeign && (kind == .other || kind == .label) && ClassFacts.draws(type)
        role = ClassFacts.role(type)
    }

    @MainActor
    private static func role(_ type: UIView.Type) -> Look.Role {
        if has(type, elsewhere) || isElsewhere(type.layerClass) { return .elsewhere }
        // `_UIHostingView<Content>`, and the ones of a row in a list
        if String(describing: type).prefix(while: { $0 != "<" }).hasSuffix("HostingView") { return .swiftUI }
        let fields: [AnyClass] = [UITextField.self, UITextView.self]
        // a view the app made for typing, a code for one
        if fields.contains(where: { type.isSubclass(of: $0) }) || conforms(type, UIKeyInput.self) { return .field }
        let picked: [AnyClass] = [
            UISwitch.self, UISlider.self, UIStepper.self, UISegmentedControl.self, UIPickerView.self, UIDatePicker.self,
            UIColorWell.self, UIPageControl.self,
        ]
        if picked.contains(where: { type.isSubclass(of: $0) }) || has(type, ["UICalendarView"]) { return .picked }
        return type.isSubclass(of: UITabBar.self) ? .tabs : .usual
    }

    @MainActor
    private static func kind(_ type: UIView.Type) -> Kind {
        if type.isSubclass(of: UILabel.self) { return .label }
        if type.isSubclass(of: UIImageView.self) { return .image }
        if type.isSubclass(of: UIProgressView.self) || type.isSubclass(of: UIActivityIndicatorView.self) { return .progress }
        return .other
    }

    /// A layer whose pixels come from somewhere else.
    static func isElsewhere(_ layer: AnyClass) -> Bool { has(layer, elsewhereLayers) }

    private static func has(_ type: AnyClass, _ names: Set<String>) -> Bool {
        chain(type).contains { names.contains(name($0)) }
    }

    private static func conforms(_ type: AnyClass, _ to: Protocol) -> Bool {
        chain(type).contains { class_conformsToProtocol($0, to) }
    }

    /// It and the ones it comes from.
    private static func chain(_ type: AnyClass) -> UnfoldFirstSequence<AnyClass> {
        sequence(first: type) { class_getSuperclass($0) }
    }

    /// Without the module of one in Swift.
    private static func name(_ type: AnyClass) -> String {
        let whole = NSStringFromClass(type)
        return whole.lastIndex(of: ".").map { String(whole[whole.index(after: $0)...]) } ?? whole
    }

    private static func isSystem(_ type: AnyClass) -> Bool {
        guard let image = class_getImageName(type) else { return false }
        let path = String(cString: image)
        // in the simulator, inside the folder of its system
        return path.contains("/System/Library/") || path.contains("/usr/lib/")
    }

    /// It, or one between it and UIKit's, has a drawing or a kind of layer of its own.
    @MainActor
    private static func draws(_ type: UIView.Type) -> Bool {
        guard let system = chain(type).first(where: isSystem) as? UIView.Type else { return true }
        return type.layerClass != system.layerClass
            || ["drawRect:", "displayLayer:", "drawLayer:inContext:"].map(NSSelectorFromString).contains { selector in
                class_getMethodImplementation(type, selector) != class_getMethodImplementation(system, selector)
            }
    }
}
#endif
