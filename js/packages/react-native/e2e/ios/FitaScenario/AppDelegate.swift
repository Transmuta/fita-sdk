// The end-to-end test app on iOS, as the React Native template creates it: SceneDelegate opens the screen. And a finger, for
// the session recording's test (replay.js), because nothing outside touches a simulator.
import UIKit

@main
class AppDelegate: UIResponder, UIApplicationDelegate {
  func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
  ) -> Bool {
    if UserDefaults.standard.string(forKey: "step") == "replay" { Finger.follow() }
    return true
  }
}

/// Touches where the setting `touch` says (`x y n shop`, in points), by the same door a real finger comes in.
@MainActor
private enum Finger {
  private static var last: String?

  static func follow() {
    swallowFakes()
    last = UserDefaults.standard.string(forKey: "touch")
    NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { _ in
      MainActor.assumeIsolated { look() }
    }
  }

  private static func look() {
    guard let said = UserDefaults.standard.string(forKey: "touch"), said != last else { return }
    last = said
    let place = said.split(separator: " ").compactMap { Double($0) }
    let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
    guard place.count == 3, let window = windows.first(where: \.isKeyWindow) ?? windows.first else { return }
    let touch = FakeTouch(CGPoint(x: place[0], y: place[1]), window)
    let at = Int(Date().timeIntervalSince1970 * 1000)
    for phase in [UITouch.Phase.began, .ended] {
      touch.step = phase
      window.sendEvent(FakeEvent(touch))
    }
    // for the test to know that it was made, and when: this may arrive late
    guard let shop = said.split(separator: " ").last, let url = URL(string: "\(shop)/look") else { return }
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.httpBody = Data("FITA_TOUCHED {\"at\":\(at),\"x\":\(place[0]),\"y\":\(place[1])}".utf8)
    URLSession.shared.dataTask(with: request).resume()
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
