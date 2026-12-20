#if canImport(UIKit)
import SwiftUI

public extension Signals {
  /// Familiar's Convex address, which the editor and its list talk to.
  static let appHost = URL(string: "https://unique-minnow-651.convex.cloud")!

  /// Turns on the screenshot editor: a screenshot opens it to draw on and say what to change, and the list shows where
  /// each request stands and what the agent said. Call it after `start`; call it again when their name changes. It
  /// sends who they are when they've signed in with Familiar (or the app vouched for them with `setPerson`), so the
  /// project's People list decides whether their requests run right away. `onSent` is called once a request from the
  /// editor has gone, so the app can count it; pass it on every call.
  @MainActor
  static func startEditor(
    appName: String, from: String? = nil, style: FeedbackStyle = FeedbackStyle(), host: URL = appHost,
    onSent: (@MainActor () -> Void)? = nil
  ) async {
    guard let key = started else { return }
    var scope = ["key": key, "install": install]
    if let from, !from.isEmpty { scope["from"] = from }
    let backend = ConvexHTTPBackend(url: host, scope: scope, more: { Keychain.get().map { ["person": $0] } ?? [:] })
    ChangeRequests.shared.configure(backend: backend, appName: appName, style: style)
    ChangeRequests.shared.onSent = onSent
    if !editorOn {
      editorOn = true
      ChangeRequests.shared.start()
    }
    await ChangeRequests.shared.refresh()
  }

  @MainActor private static var editorOn = false
}
#endif
