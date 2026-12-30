#if os(iOS)
import UIKit

/// Looks at the views of UIKit. Always on the main thread.
struct Sight: Eyes {
    @MainActor private static var known: [ObjectIdentifier: ClassFacts] = [:]

    func look(at view: UIView) -> Look { MainActor.assumeIsolated { Sight.look(at: view) } }
    func inside(_ view: UIView) -> [UIView] { MainActor.assumeIsolated { view.subviews } }

    func isMoving(_ view: UIView) -> Bool {
        MainActor.assumeIsolated {
            sequence(first: view) { $0.superview }.contains { each in
                if each.layer.animationKeys()?.isEmpty == false || !CATransform3DIsAffine(each.layer.transform) { return true }
                guard let scroll = each as? UIScrollView else { return false }
                return scroll.isDragging || scroll.isDecelerating
            }
        }
    }

    @MainActor
    private static func facts(_ type: UIView.Type) -> ClassFacts {
        if let facts = known[ObjectIdentifier(type)] { return facts }
        let new = ClassFacts(type)
        known[ObjectIdentifier(type)] = new
        return new
    }

    @MainActor
    private static func look(at view: UIView) -> Look {
        var look = Look()
        guard !view.isHidden, view.alpha > 0.02 else {
            look.isSeen = false
            return look
        }
        let type = type(of: view)
        let facts = facts(type)
        let bridge = FitaReplayBridge.views
        let layer = view.layer
        look.bounds = Frame(view.bounds)
        look.move = Move(layer)
        look.level = Double(layer.zPosition)
        look.isClipping = view.clipsToBounds || layer.mask != nil
        look.role = facts.role
        look.mayLift = bridge.isPlain(type)
        look.choice = choice(view, bridge)

        switch bridge.kind(of: view) {
        case .usual: break
        case .picked: look.role = .picked
        case .quiet: look.role = .field
        case .text: look.role = .text
        case .tab: look.mark = look.bounds
        }
        if look.role == .usual, shows(elsewhere: layer) { look.role = .elsewhere }
        if let button = view as? UIButton, button.changesSelectionAsPrimaryAction { look.role = .picked }
        if [.field, .picked, .elsewhere].contains(look.role) { return look }

        look.background = background(view, bridge)
        if let words = bridge.words(in: view) {
            look.content = text(words, in: view).map(Look.Content.text) ?? .nothing
        } else if !look.mayLift {
            look.content = content(view, facts)
        }
        touch(view, facts, bridge, &look)
        if look.role == .usual, facts.isForeign || facts.isBare, view.accessibilityTraits.contains(.tabBar) { look.role = .tabs }
        if look.role == .tabs { look.mark = selected(view) }
        return look
    }

    @MainActor
    private static func choice(_ view: UIView, _ bridge: FitaReplayBridge.Views) -> Bool? {
        let name = view.accessibilityIdentifier
        if name == FitaReplay.covers { return false }
        if let said = bridge.choice(for: view) { return said }
        // a framework may take what is in a plain one out of it: there, the identifier does not say what the app chose
        if name == FitaReplay.shows, !bridge.isPlain(type(of: view)) { return true }
        return FitaReplay.chosen.object(forKey: view)?.boolValue
    }

    /// A video or the camera, put straight in the view's layer.
    @MainActor
    private static func shows(elsewhere layer: CALayer) -> Bool {
        layer.sublayers?.contains { !($0.delegate is UIView) && ClassFacts.isElsewhere(Swift.type(of: $0)) } ?? false
    }

    // MARK: - What it shows by itself

    @MainActor
    private static func content(_ view: UIView, _ facts: ClassFacts) -> Look.Content {
        if facts.isDrawing { return .drawing }
        switch facts.kind {
        case .label: return (view as? UILabel).flatMap(text).map(Look.Content.text) ?? .nothing
        case .image:
            guard let picture = view as? UIImageView, let image = picture.image else { return .nothing }
            let isPainted = image.isSymbolImage || image.renderingMode == .alwaysTemplate
            return .image(tint: isPainted ? colour(picture.tintColor, picture) : 0)
        case .progress: return .progress
        case .other:
            let layer = view.layer
            if layer.contents != nil { return .drawing }
            guard facts.isForeign || facts.isBare else { return .nothing }
            // something the app put there with no view
            let isMore = layer.sublayers?.contains { !($0.delegate is UIView) && !$0.isHidden && isDrawn($0) } ?? false
            return isMore ? .drawing : .nothing
        }
    }

    private static func isDrawn(_ layer: CALayer) -> Bool {
        Swift.type(of: layer) != CALayer.self || layer.contents != nil || layer.backgroundColor != nil
    }

    @MainActor
    private static func text(_ label: UILabel) -> Look.Text? {
        guard let words = label.text, !words.isEmpty, let font = label.font else { return nil }
        let guess = Lines.guess(words, size: font.pointSize, in: label.bounds.width)
        let lines = label.numberOfLines > 0 ? min(guess.lines, label.numberOfLines) : guess.lines
        return text(
            words, CGSize(width: guess.width, height: font.lineHeight * CGFloat(lines)), font.lineHeight, label.textAlignment,
            label.textColor, in: label)
    }

    /// One a framework draws by itself.
    @MainActor
    private static func text(_ words: NSAttributedString, in view: UIView) -> Look.Text? {
        guard words.length > 0 else { return nil }
        let first = words.attributes(at: 0, effectiveRange: nil)
        let font = first[.font] as? UIFont ?? .systemFont(ofSize: 12)
        let style = first[.paragraphStyle] as? NSParagraphStyle
        let line = max(font.lineHeight, style?.minimumLineHeight ?? 0)
        let guess = Lines.guess(words.string, size: font.pointSize, in: view.bounds.width)
        return text(
            words.string, CGSize(width: guess.width, height: line * CGFloat(guess.lines)), line, style?.alignment ?? .natural,
            first[.foregroundColor] as? UIColor ?? .black, in: view)
    }

    @MainActor
    private static func text(
        _ words: String, _ size: CGSize, _ line: CGFloat, _ alignment: NSTextAlignment, _ ink: UIColor?, in view: UIView
    ) -> Look.Text? {
        let bounds = view.bounds
        let height = min(size.height, bounds.height)
        let width = min(size.width, bounds.width)
        guard height > 0, width > 0, line > 0 else { return nil }
        let side: Lines.Side
        switch alignment {
        case .center: side = .middle
        case .right: side = .right
        case .left: side = .left
        default: side = view.effectiveUserInterfaceLayoutDirection == .leftToRight ? .left : .right
        }
        let x: CGFloat
        switch side {
        case .left: x = bounds.minX
        case .middle: x = bounds.midX - width / 2
        case .right: x = bounds.maxX - width
        }
        // how long each line is would take laying the text out again: all of them are as long as the longest one
        let count = max(1, min(40, Int((height / line).rounded())))
        let each = height / CGFloat(count)
        // a label puts its text in the middle; the frameworks, at the top
        let top = view is UILabel ? bounds.midY - height / 2 : bounds.minY
        let lines = (0..<count).map { Frame(CGRect(x: x, y: top + CGFloat($0) * each, width: width, height: each)) }
        return Look.Text(lines: lines, side: side, colour: colour(ink, view), label: .init(words))
    }

    @MainActor
    private static func background(_ view: UIView, _ bridge: FitaReplayBridge.Views) -> Colour {
        let own = bridge.background(of: view) ?? view.backgroundColor ?? view.layer.backgroundColor.map { UIColor(cgColor: $0) }
        guard let own else { return 0 }
        let colour = colour(own, view)
        let alpha = Double(colour >> 24) * Double(view.alpha)
        return Colour(min(255, max(0, alpha.rounded()))) << 24 | colour & 0xFF_FFFF
    }

    /// As it is in the light, or in the dark, the view is in. One that is a pattern has none.
    @MainActor
    private static func colour(_ colour: UIColor?, _ view: UIView) -> Colour {
        var (red, green, blue, alpha): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
        guard let colour, colour.resolvedColor(with: view.traitCollection).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        else { return 0 }
        return [alpha, red, green, blue].reduce(Colour(0)) { $0 << 8 | Colour((min(1, max(0, $1)) * 255).rounded()) }
    }

    // MARK: - What it is for a finger

    @MainActor
    private static func touch(_ view: UIView, _ facts: ClassFacts, _ bridge: FitaReplayBridge.Views, _ look: inout Look) {
        var isTouchable = view is UIControl || bridge.isTouchable(view)
        var isChosen = (view as? UIControl)?.isSelected ?? false
        if let cell = view as? UITableViewCell {
            isTouchable = true
            isChosen = cell.isSelected || cell.accessoryType == .checkmark
        } else if let cell = view as? UICollectionViewCell {
            isTouchable = true
            isChosen = cell.isSelected
        }
        if !isTouchable, let gestures = view.gestureRecognizers, !gestures.isEmpty {
            isTouchable = gestures.contains { $0 is UITapGestureRecognizer || $0 is UILongPressGestureRecognizer }
        }
        guard isTouchable else { return }
        look.isTouchable = true
        look.isChosen = isChosen || view.accessibilityTraits.contains(.selected)
        look.likeness = facts.isBare || look.mayLift ? nil : ObjectIdentifier(type(of: view))
        look.said = .init(view.accessibilityLabel)
    }

    /// The place of the selected one among the tabs.
    @MainActor
    private static func selected(_ bar: UIView) -> Frame? {
        var tab: UIView?
        if let bar = bar as? UITabBar {
            let tabs = bar.subviews.filter { $0 is UIControl && !$0.isHidden }.sorted { $0.frame.minX < $1.frame.minX }
            guard let items = bar.items, let item = bar.selectedItem, let at = items.firstIndex(of: item), tabs.count == items.count
            else { return nil }
            tab = tabs[bar.effectiveUserInterfaceLayoutDirection == .leftToRight ? at : tabs.count - 1 - at]
        } else {
            tab = bar.subviews.first { $0.accessibilityTraits.contains(.selected) }
        }
        return tab.map { Frame($0.convert($0.bounds, to: bar)) }
    }
}

extension Frame {
    init(_ rect: CGRect) {
        self.init(x: rect.origin.x, y: rect.origin.y, width: rect.size.width, height: rect.size.height)
    }
}

extension Move {
    /// From the coordinates of a layer to the ones of the layer it is in.
    init(_ layer: CALayer) {
        let whole = layer.transform
        // what a view draws has no depth: only a perspective cannot be followed. React Native's `scale` is of the depth too,
        // which `CATransform3DIsAffine` refuses
        let isFlat = whole.m14 == 0 && whole.m24 == 0 && whole.m44 == 1
        let turn =
            isFlat
            ? CGAffineTransform(a: whole.m11, b: whole.m12, c: whole.m21, d: whole.m22, tx: whole.m41, ty: whole.m42)
            : .identity
        let bounds = layer.bounds
        // the point of the layer that stays in `position` however it is turned
        let x = bounds.minX + layer.anchorPoint.x * bounds.width
        let y = bounds.minY + layer.anchorPoint.y * bounds.height
        self.init(
            a: turn.a, b: turn.b, c: turn.c, d: turn.d, x: layer.position.x + turn.tx - x * turn.a - y * turn.c,
            y: layer.position.y + turn.ty - x * turn.b - y * turn.d)
    }
}
#endif
