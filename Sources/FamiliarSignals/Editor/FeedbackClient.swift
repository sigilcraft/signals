#if canImport(UIKit)
import Foundation

/// Sending feedback from any text the app has, in whatever shape it takes: a form, a chat box, a review prompt, a
/// support screen. No UI: it calls the same functions the editor and the list do (`changeRequests:send` and so on), on
/// the app's own Convex backend, the feedback hub, or Familiar, where each one is considered for Claude to make.
///
///     let feedback = FeedbackClient(url: convexURL, key: key)
///     let id = try await feedback.send(text, from: "Sam", via: "the support form")
///     let mine = try await feedback.list()  // where each stands, and what Claude said
@MainActor public final class FeedbackClient {
  private let backend: any FeedbackBackend
  private let module: String

  /// On a backend the app already calls, like the one ChangeRequests is configured with.
  public init(backend: any FeedbackBackend, module: String = "changeRequests") {
    self.backend = backend
    self.module = module
  }

  /// Over Convex's HTTP API: with the app's key (and on the feedback hub, its name), or as the signed-in user.
  public convenience init(url: URL, key: String? = nil, app: String? = nil, module: String = "changeRequests", token: @escaping @MainActor () -> String? = { nil }) {
    var scope: [String: String] = [:]
    if let key { scope["key"] = key }
    if let app { scope["app"] = app }
    self.init(backend: ConvexHTTPBackend(url: url, scope: scope, token: token), module: module)
  }

  /// Whether this app or account can send feedback, so it offers it only then.
  public func enabled() async -> Bool {
    (try? await backend.query("\(module):enabled", NoArgs()) as Bool) ?? false
  }

  /// Sends what someone said, to be considered for Claude to make, and gives back its id. `from` is who said it, when
  /// that isn't whoever's signed in; `via` is where it was said ("the support form"); `screen` is what they were on.
  @discardableResult
  public func send(_ text: String, from: String? = nil, via: String? = nil, screen: String = "") async throws -> String {
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw FeedbackError(message: "Say what to change.") }
    return try await backend.mutation("\(module):send", ChangeRequests.sendArgs(note: text, storageId: nil, screen: screen, from: from, via: via))
  }

  /// The latest requests from this app or account, newest first.
  public func list() async throws -> [ChangeRequests.Sent] {
    try await backend.query("\(module):mine", NoArgs())
  }

  /// Answers Claude's question about one, or says more about one that failed, which puts it back in line.
  public func answer(_ id: String, _ text: String) async throws {
    struct Args: Encodable { var id: String; var text: String }
    let _: Ignored? = try await backend.mutation("\(module):answer", Args(id: id, text: text))
  }

  /// Takes one off the list; one Claude hasn't finished stops there.
  public func dismiss(_ id: String) async throws {
    struct Args: Encodable { var id: String }
    let _: Ignored? = try await backend.mutation("\(module):dismiss", Args(id: id))
  }
}
#endif
