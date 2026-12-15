#if canImport(UIKit)
import SwiftUI
import UIKit

/// Where requests go: the app's server, called as whoever is signed in. An app on Convex with its own Swift client can
/// conform it as it is, since the shapes match; ConvexHTTPBackend calls Convex over HTTP for one that has none.
@MainActor public protocol FeedbackBackend: AnyObject {
  /// Whether someone is signed in; no one sees change requests until they are, and only those the server allows.
  var signedIn: Bool { get }
  func query<T: Decodable>(_ path: String, _ args: some Encodable) async throws -> T
  func mutation<T: Decodable>(_ path: String, _ args: some Encodable) async throws -> T
}

/// Convex's HTTP API, as the user `token` gives the auth token for; nil when no one is signed in. For the shared feedback
/// hub, which apps without accounts send to, pass the app's name and key there as `scope` and no token.
///
///     ConvexHTTPBackend(url: hubURL, scope: ["app": "ombu", "key": key])
@MainActor public final class ConvexHTTPBackend: FeedbackBackend {
  private let url: URL
  private let token: @MainActor () -> String?
  private let scope: [String: String]
  /// Added to the scope at each call, for what changes while the app runs (who's signed in with Familiar).
  private let more: @MainActor () -> [String: String]
  public init(url: URL, scope: [String: String] = [:], token: @escaping @MainActor () -> String? = { nil },
              more: @escaping @MainActor () -> [String: String] = { [:] }) {
    self.url = url
    self.scope = scope
    self.token = token
    self.more = more
  }
  /// Signed in as a user, or sending as an app.
  public var signedIn: Bool { token() != nil || !scope.isEmpty }
  public func query<T: Decodable>(_ path: String, _ args: some Encodable) async throws -> T { try await call("query", path, args) }
  public func mutation<T: Decodable>(_ path: String, _ args: some Encodable) async throws -> T { try await call("mutation", path, args) }

  private struct Reply<Value: Decodable>: Decodable { var value: Value }
  private struct Failure: Decodable { var status: String; var errorMessage: String?; var errorData: String? }
  private func call<T: Decodable>(_ kind: String, _ path: String, _ args: some Encodable) async throws -> T {
    var request = URLRequest(url: url.appending(path: "api/\(kind)"))
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    if let token = token() { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
    request.httpBody = try Self.body(path, args, scope: scope.merging(more()) { _, new in new })
    let (data, _) = try await Network.data(for: request)
    if let failure = try? JSONDecoder().decode(Failure.self, from: data), failure.status != "success" {
      throw FeedbackError(message: failure.errorData ?? failure.errorMessage ?? "The server had a problem. Try again.")
    }
    return try JSONDecoder().decode(Reply<T>.self, from: data).value
  }

  /// The request's JSON: the function, and its arguments with the scope added.
  static func body(_ path: String, _ args: some Encodable, scope: [String: String]) throws -> Data {
    var merged = (try JSONSerialization.jsonObject(with: JSONEncoder().encode(args))) as? [String: Any] ?? [:]
    for (key, value) in scope { merged[key] = value }
    return try JSONSerialization.data(withJSONObject: ["path": path, "args": merged, "format": "json"])
  }
}

/// The network, tried twice: a phone back from the background often finds its old connection gone ("The network
/// connection was lost"), and the second try opens a new one. What still fails reads as a plain problem, not URLError's.
enum Network {
  static func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    try await twice { try await URLSession.shared.data(for: request) }
  }
  static func upload(for request: URLRequest, from data: Data) async throws -> (Data, URLResponse) {
    try await twice { try await URLSession.shared.upload(for: request, from: data) }
  }
  private static func twice<T>(_ attempt: () async throws -> T) async throws -> T {
    do { return try await attempt() } catch let error as URLError where error.code != .cancelled {
      try? await Task.sleep(for: .milliseconds(600))
      do { return try await attempt() } catch is URLError {
        throw FeedbackError(message: "Couldn’t connect. Check your connection and try again.")
      }
    }
  }
}

/// How the editor and the list look: the app's own colors. The defaults are the system's neutral colors, in light and dark.
public struct FeedbackStyle: Sendable {
  public var ink: Color
  public var muted: Color
  /// Fields and chips.
  public var surface: Color
  /// Behind the screenshot in the editor.
  public var wash: Color
  /// Behind the list.
  public var paper: Color
  public var line: Color
  /// The send button, and the tint.
  public var accent: Color
  public var danger: Color
  /// Done, and replied.
  public var success: Color
  /// Working, and building.
  public var working: Color
  /// Waiting, and closed.
  public var idle: Color

  public init(
    ink: Color = Color(uiColor: .label), muted: Color = Color(uiColor: .secondaryLabel),
    surface: Color = Color(uiColor: .secondarySystemGroupedBackground), wash: Color = Color(uiColor: .systemGroupedBackground),
    paper: Color = Color(uiColor: .systemBackground), line: Color = Color(uiColor: .separator),
    accent: Color = Color(uiColor: .label), danger: Color = Color(uiColor: .systemRed),
    success: Color = Color(uiColor: .systemGreen), working: Color = Color(uiColor: .systemOrange),
    idle: Color = Color(uiColor: .systemGray)
  ) {
    (self.ink, self.muted, self.surface, self.wash, self.paper, self.line) = (ink, muted, surface, wash, paper, line)
    (self.accent, self.danger, self.success, self.working, self.idle) = (accent, danger, success, working, idle)
  }

  /// How things settle into place.
  static let settle = Animation.spring(response: 0.35, dampingFraction: 0.82)
  static let press = Animation.spring(response: 0.22, dampingFraction: 0.7)
  /// No movement for those who turned it down.
  @MainActor static func motion(_ animation: Animation) -> Animation? {
    UIAccessibility.isReduceMotionEnabled ? nil : animation
  }
}

/// What a button does as it's pressed: shrinks a little and dims.
struct PressStyle: ButtonStyle {
  var scale: CGFloat = 0.97
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .scaleEffect(configuration.isPressed ? scale : 1)
      .opacity(configuration.isPressed ? 0.85 : 1)
      .animation(FeedbackStyle.motion(FeedbackStyle.press), value: configuration.isPressed)
  }
}

public struct FeedbackError: LocalizedError, Sendable {
  public var message: String
  public init(message: String) { self.message = message }
  public var errorDescription: String? { message }
}

/// No arguments.
struct NoArgs: Encodable, Sendable {}
/// A result that's never read, whatever it is.
struct Ignored: Decodable, Sendable {
  init() {}
  init(from decoder: Decoder) throws {}
}
#endif
