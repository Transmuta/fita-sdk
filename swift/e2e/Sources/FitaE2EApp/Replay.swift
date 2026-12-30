// The session recording on a real screen (e2e/ios-simulator.sh replay). Every screen has a secret in each kind of view,
// and is opened with one secret and then with another: if what is written reached the picture in any way, the two pictures
// would not be the same. While something moves there is no second one to compare with, and each picture is searched for
// strokes as thin as a letter's. The app only shows the screens and keeps how they really look;
// swift/scripts/check-replay.py compares them with what arrived.
#if canImport(UIKit)
import Fita
import FitaReplay
import ObjectiveC
import SwiftUI
import UIKit
import WebKit

@MainActor
enum Replay {
    /// Of eight digits. The font has all of them with the same width: two secrets make the same screen, except for the
    /// drawing of each digit.
    private static let secrets = ["47119034", "82605517"]
    /// In each screen, past the longest the SDK waits between two pictures on a slow machine (`Pace.slowest`).
    private static let look = 6.5
    private static var folder: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("fita-replay")
    }
    /// From when to when each screen was as its name says, in ms since 1970; and where the button to pay is.
    private static var facts: [String: [Double]] = [:]
    private static let screens = Screens()

    /// Right after `Fita.start`, as an app does.
    static func begin(_ window: UIWindow) {
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        window.rootViewController = screens
        swallowFakes()
        FitaReplay.ignoreScreens("/pin-*")
        print("FitaReplay.install: \(FitaReplay.install())")
    }

    static func run(_ queue: URL) async -> Int32 {
        for (secret, side) in zip(secrets, ["-a", "-b"]) { await still(secret, side) }
        await moving(secrets[0])
        FitaReplay.off()
        let data = try? JSONSerialization.data(withJSONObject: facts)
        try? data?.write(to: folder.appendingPathComponent("facts.json"))
        for _ in 0..<240 {
            await sleep(0.5)
            let left = (try? FileManager.default.contentsOfDirectory(atPath: queue.path)) ?? []
            if left.isEmpty { return 0 }
        }
        print("the recording was not all sent")
        return 2
    }

    // MARK: - The steps

    private static func still(_ secret: String, _ side: String) async {
        for what in ["shop", "dialog", "keyboard", "kinds", "swiftui", "keypad", "shown", "pin"] {
            screens.show(what == "pin" ? "shop" : what, secret)
            await sleep(0.3)
            screen(what + side)
            await sleep(look)
            facts[what + side]?[1] = now()
            keep(what + side)
            if what == "shop", let pay = screens.pay {
                let place = pay.convert(pay.bounds, to: nil)
                facts["pay"] = [place.minX, place.minY, place.maxX, place.maxY]
                tap(pay)
            }
            if what == "pin", let pay = screens.pay { tap(pay) }
            if what == "keypad", let key = screens.key { for _ in 0..<4 { tap(key) } }
            if what == "kinds", let option = screens.option { tap(option) }
            await sleep(0.3)
        }
    }

    private static func moving(_ secret: String) async {
        screens.show("shop", secret)
        await during("scrolling") { t in screens.table?.contentOffset.y = t * 900 }
        screens.show("kinds", secret)
        await during("animating") { t in
            let far = CGAffineTransform(translationX: sin(t * 6) * 200, y: 0)
            var turned = CATransform3DMakeAffineTransform(far.rotated(by: t * 2).scaledBy(x: 1 + sin(t * 5) / 2, y: 1))
            // as React Native's `scale` does
            turned.m33 = 1.5
            screens.moving?.layer.transform = turned
            screens.moving?.alpha = 0.5 + cos(t * 3) / 2
        }
        screens.show("shown", secret)
        // the secret goes back and forth over the piece that shows
        await during("shown-moving") { t in
            screens.moving?.transform = CGAffineTransform(translationX: 0, y: -t.truncatingRemainder(dividingBy: 1) * 400)
        }
        // from one screen to the next
        screen("changing")
        for i in 0..<6 {
            screens.show(i % 2 == 0 ? "shop" : "kinds", secret)
            await sleep(0.7)
        }
        facts["changing"]?[1] = now()
    }

    /// `what` in each frame, past the longest the SDK waits between two pictures (`Pace.slowest`), and one more.
    private static func during(_ name: String, _ what: (Double) -> Void) async {
        await sleep(0.3)
        screen(name)
        let from = now()
        while now() - from < 8000 {
            what((now() - from) / 1000)
            await sleep(0.016)
        }
        facts[name]?[1] = now()
    }

    private static func screen(_ name: String) {
        Fita.screen(name)
        facts[name] = [now(), .greatestFiniteMagnitude]
    }

    private static func now() -> Double { Date().timeIntervalSince1970 * 1000 }
    private static func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

    /// How the screen really is.
    private static func keep(_ name: String) {
        guard let front = screens.view.window else { return }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 480 / front.bounds.width
        let image = UIGraphicsImageRenderer(bounds: front.bounds, format: format).image { _ in
            for window in [front, screens.dialog] {
                if let window { window.drawHierarchy(in: window.frame, afterScreenUpdates: false) }
            }
        }
        // as the recording would, if it copied the screen
        try? image.jpegData(compressionQuality: 0.3)?.write(to: folder.appendingPathComponent("\(name).jpg"))
    }

    // MARK: - A finger

    /// Down and up in the middle of `view`, by the same door a real one comes in.
    private static func tap(_ view: UIView) {
        guard let window = view.window else { return }
        let touch = FakeTouch(view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil), window)
        for phase in [UITouch.Phase.began, .ended] {
            touch.step = phase
            window.sendEvent(FakeEvent(touch))
        }
    }

    /// iOS would not know what to do with an event it did not make: under the SDK's hook, nobody gets it.
    private nonisolated static func swallowFakes() {
        let selector = #selector(UIWindow.sendEvent(_:))
        guard let method = class_getInstanceMethod(UIWindow.self, selector) else { return }
        let before = method_getImplementation(method)
        let original = unsafeBitCast(before, to: (@convention(c) (AnyObject, Selector, AnyObject) -> Void).self)
        let block: @convention(block) (AnyObject, AnyObject) -> Void = { window, event in
            if !(event is FakeEvent) { original(window, selector, event) }
        }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }
}

private final class FakeTouch: UITouch {
    private let place: CGPoint
    private let inside: UIWindow
    var step = UITouch.Phase.began

    init(_ place: CGPoint, _ inside: UIWindow) {
        self.place = place
        self.inside = inside
        super.init()
    }

    override var phase: UITouch.Phase { step }
    override var window: UIWindow? { inside }
    override func location(in view: UIView?) -> CGPoint { place }
}

private final class FakeEvent: UIEvent {
    private let touch: UITouch

    init(_ touch: UITouch) {
        self.touch = touch
        super.init()
    }

    override var type: UIEvent.EventType { .touches }
    override var allTouches: Set<UITouch>? { [touch] }
}

/// One controller for all of them, so that the only screens are the ones `Fita.screen` says.
@MainActor
private final class Screens: UIViewController, UITableViewDataSource {
    private var secret = ""
    private var hosted: UIViewController?
    private(set) var dialog: UIWindow?
    private(set) var pay: UIView?
    private(set) var key: UIView?
    private(set) var option: UIView?
    private(set) var moving: UIView?
    private(set) var table: UITableView?
    private var field: UITextField?

    // the two secrets give different answers
    private var isYes: Bool { secret.hasPrefix("4") }

    func show(_ what: String, _ secret: String) {
        self.secret = secret
        view.endEditing(true)
        for inner in view.subviews { inner.removeFromSuperview() }
        hosted?.removeFromParent()
        dialog?.isHidden = true
        (hosted, dialog, pay, key, option, moving, table, field) = (nil, nil, nil, nil, nil, nil, nil, nil)
        view.backgroundColor = UIColor(red: 0.96, green: 0.96, blue: 0.97, alpha: 1)
        let bar = text("  Order \(secret)", 20, .white)
        bar.backgroundColor = .systemBlue
        place(bar, 0, 0, width, 56)
        switch what {
        case "kinds": kinds()
        case "swiftui": swiftUI()
        case "keypad": keypad()
        case "shown": shown()
        default: shop()
        }
        if what == "dialog" { openDialog() }
        if what == "keyboard" { field?.becomeFirstResponder() }
    }

    private var width: Double { view.bounds.width }

    /// `y` counts from under the clock.
    private func place(_ inner: UIView, _ x: Double, _ y: Double, _ width: Double, _ height: Double) {
        inner.frame = CGRect(x: x, y: y + view.safeAreaInsets.top, width: width, height: height)
        view.addSubview(inner)
    }

    private func text(_ words: String, _ size: CGFloat, _ colour: UIColor = .black) -> UILabel {
        let label = UILabel()
        label.text = words
        label.font = .monospacedDigitSystemFont(ofSize: size, weight: .regular)
        label.textColor = colour
        return label
    }

    private func typed(isSecure: Bool = false) -> UITextField {
        let field = UITextField()
        field.borderStyle = .roundedRect
        field.isSecureTextEntry = isSecure
        field.text = secret
        return field
    }

    /// A picture with the secret written in it, as a photo of a document has.
    private func photo(_ side: Double) -> UIImage {
        let secret = secret as NSString
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { context in
            UIColor.systemYellow.setFill()
            context.fill(CGRect(x: 0, y: 0, width: side, height: side))
            secret.draw(at: CGPoint(x: 4, y: side / 3), withAttributes: [.font: UIFont.boldSystemFont(ofSize: side / 6)])
        }
    }

    // MARK: - A shop

    private func shop() {
        let table = UITableView()
        table.dataSource = self
        table.rowHeight = 88
        table.register(UITableViewCell.self, forCellReuseIdentifier: "row")
        let bottom = view.bounds.height - view.safeAreaInsets.top - 190
        place(table, 0, 56, width, bottom - 56)
        self.table = table
        let field = typed()
        place(field, 16, bottom + 4, width - 32, 40)
        self.field = field
        let pay = UIButton(type: .system)
        pay.setTitle("Pay \(secret)", for: .normal)
        pay.titleLabel?.font = .monospacedDigitSystemFont(ofSize: 17, weight: .bold)
        pay.setTitleColor(.white, for: .normal)
        pay.backgroundColor = .systemBlue
        pay.layer.cornerRadius = 8
        place(pay, 16, bottom + 52, width - 32, 48)
        self.pay = pay
        let tabs = UITabBar()
        tabs.items = ["Items", "Delivery", "Payment"].enumerated().map { UITabBarItem(title: $1, image: nil, tag: $0) }
        tabs.selectedItem = tabs.items?.first
        place(tabs, 0, bottom + 108, width, 49)
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { 200 }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "row", for: indexPath)
        for inner in cell.contentView.subviews { inner.removeFromSuperview() }
        let image = UIImageView(image: photo(72))
        image.frame = CGRect(x: 12, y: 8, width: 72, height: 72)
        let title = text((indexPath.row % 2 == 0 ? "Ceramic mug " : "Notebook, dotted ") + secret, 16)
        let detail = text("Card ending in \(secret.suffix(4))", 13, .darkGray)
        let price = text("R$ \(secret)", 16, .systemGreen)
        for (i, label) in [title, detail, price].enumerated() {
            label.frame = CGRect(x: 96, y: 8 + Double(i) * 24, width: width - 110, height: 22)
            cell.contentView.addSubview(label)
        }
        cell.contentView.addSubview(image)
        return cell
    }

    /// In a window of its own.
    private func openDialog() {
        guard let scene = view.window?.windowScene else { return }
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert
        window.backgroundColor = UIColor.black.withAlphaComponent(0.5)
        let card = UIView(frame: CGRect(x: 30, y: 300, width: width - 60, height: 160))
        card.backgroundColor = .white
        card.layer.cornerRadius = 16
        for (i, words) in ["Cancel \(secret)?", "The refund goes to \(secret.suffix(4))."].enumerated() {
            let label = text(words, 18)
            label.frame = CGRect(x: 20, y: 20 + Double(i) * 40, width: width - 100, height: 26)
            card.addSubview(label)
        }
        window.addSubview(card)
        window.isHidden = false
        dialog = window
    }

    // MARK: - Every kind of view

    private func kinds() {
        let toggle = UISwitch()
        toggle.isOn = isYes
        let slider = UISlider()
        slider.value = isYes ? 0.2 : 0.8
        let choice = UISegmentedControl(items: ["Yes", "No"])
        choice.selectedSegmentIndex = isYes ? 0 : 1
        let web = WKWebView()
        web.loadHTMLString("<h1 style='font-size:120px'>\(secret)</h1>", baseURL: nil)
        let progress = UIProgressView(progressViewStyle: .default)
        progress.progress = isYes ? 0.2 : 0.8
        let layered = UIView()
        layered.layer.contents = photo(84).cgImage
        let turned = text(secret, 22, .red)
        turned.transform = CGAffineTransform(rotationAngle: 0.3).scaledBy(x: 1.3, y: 1)
        let options = UIView()
        for (i, name) in ["Yes", "No"].enumerated() {
            let option = Option(name, isChosen: (i == 0) == isYes)
            option.frame = CGRect(x: 0, y: Double(i) * 34, width: 150, height: 32)
            options.addSubview(option)
            self.option = option
        }
        let label = text("Text \(secret)", 18)
        let all: [UIView] = [
            label, UIImageView(image: photo(84)), typed(), typed(isSecure: true), Drawn(secret), Written(secret), toggle, slider, choice,
            web,
            progress, layered, turned, options,
        ]
        for (i, each) in all.enumerated() {
            place(each, 8 + Double(i % 2) * width / 2, 64 + Double(i / 2) * 84, width / 2 - 16, 72)
        }
        moving = label
    }

    private func swiftUI() {
        let controller = UIHostingController(rootView: Hosted(secret: secret, isOn: isYes))
        addChild(controller)
        place(controller.view, 0, 56, width, 500)
        controller.didMove(toParent: self)
        hosted = controller
    }

    // MARK: - A keypad of the app's

    private func keypad() {
        place(text("Type your code", 20), 16, 64, width - 32, 30)
        for (i, digit) in ["1", "2", "3", "4", "5", "6", "7", "8", "9", "", "0", "<"].enumerated() {
            let key = UIButton(type: .system)
            key.setTitle(digit, for: .normal)
            key.titleLabel?.font = .systemFont(ofSize: 28)
            place(key, Double(i % 3) * width / 3, 120 + Double(i / 3) * 80, width / 3 - 8, 72)
            if digit == "5" { self.key = key }
        }
    }

    // MARK: - A piece the app shows

    private func shown() {
        let piece = UIView()
        piece.backgroundColor = UIColor(red: 1, green: 0.91, blue: 0.78, alpha: 1)
        FitaReplay.show(piece)
        let covered = text(secret, 22)
        covered.accessibilityIdentifier = "fita-cover"
        for (i, each) in [text("Free delivery this week", 22), typed(), covered].enumerated() {
            each.frame = CGRect(x: 12, y: 8 + Double(i) * 60, width: width - 24, height: 44)
            piece.addSubview(each)
        }
        place(piece, 0, 64, width, 190)
        place(text(secret, 30), 12, 270, width - 24, 40)
        let drawn = Drawn(secret)
        place(drawn, 0, 320, width, 60)
        moving = drawn
    }
}

/// The app's own view, which draws the secret.
private class Drawn: UIView {
    private let secret: String

    init(_ secret: String) {
        self.secret = secret
        super.init(frame: .zero)
        backgroundColor = .systemTeal
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func draw(_ rect: CGRect) {
        (secret as NSString).draw(at: CGPoint(x: 6, y: 12), withAttributes: [.font: UIFont.boldSystemFont(ofSize: 28)])
    }
}

/// One that receives what is typed without being a `UITextField`.
private final class Written: Drawn, UIKeyInput {
    var hasText: Bool { true }
    func insertText(_ text: String) {}
    func deleteBackward() {}
}

/// An answer to pick, made of a text.
private final class Option: UILabel {
    init(_ words: String, isChosen: Bool) {
        super.init(frame: .zero)
        text = words
        isUserInteractionEnabled = true
        addGestureRecognizer(UITapGestureRecognizer())
        backgroundColor = isChosen ? .systemOrange : .lightGray
        if isChosen { accessibilityTraits.insert(.selected) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }
}

private struct Hosted: View {
    let secret: String
    @State var isOn: Bool

    var body: some View {
        VStack(spacing: 20) {
            Text(verbatim: "Order \(secret)").font(.system(size: 30))
            TextField("name", text: .constant(secret)).textFieldStyle(.roundedBorder)
            SecureField("password", text: .constant(secret))
            Toggle(isOn: $isOn) { Text(verbatim: "Do you smoke?") }
        }
        .padding()
    }
}
#endif
