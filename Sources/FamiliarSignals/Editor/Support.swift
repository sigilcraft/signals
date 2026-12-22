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

/// How the editor and the list look: the app's own colors. The defaults are Familiar's: fine shades of white (near black
/// in dark mode), hairlines, a black send button and Display P3 reds, greens and blues, in Söhne when the app has it.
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
  /// The font family everything is set in; nil for the system's. Familiar's Söhne when the app has it registered.
  public var font: String?

  public init(
    ink: Color = Agua.ink, muted: Color = Agua.muted, surface: Color = Agua.surface, wash: Color = Agua.wash,
    paper: Color = Agua.paper, line: Color = Agua.line, accent: Color = Agua.solid, danger: Color = Agua.danger,
    success: Color = Agua.positive, working: Color = Agua.accent, idle: Color = Agua.faint, font: String? = Agua.sohne
  ) {
    (self.ink, self.muted, self.surface, self.wash, self.paper, self.line) = (ink, muted, surface, wash, paper, line)
    (self.accent, self.danger, self.success, self.working, self.idle, self.font) = (accent, danger, success, working, idle, font)
  }

  /// Familiar's type ramp, on a 16pt body: 12, 14, 16, 20. It grows with Dynamic Type from the nearest text style.
  func type(_ size: CGFloat, bold: Bool = false) -> Font {
    let style: Font.TextStyle = size >= 20 ? .title3 : size >= 16 ? .body : size >= 14 ? .subheadline : .caption
    guard let font else { return .system(size: size, weight: bold ? .medium : .regular) }
    return .custom(font, size: size, relativeTo: style).weight(bold ? .bold : .regular)
  }

  /// How things settle into place.
  static let settle = Animation.spring(response: 0.35, dampingFraction: 0.82)
  static let press = Animation.spring(response: 0.22, dampingFraction: 0.7)
  /// No movement for those who turned it down.
  @MainActor static func motion(_ animation: Animation) -> Animation? {
    UIAccessibility.isReduceMotionEnabled ? nil : animation
  }
}

public extension FeedbackStyle {
  /// Familiar's colors (Agua), light and dark: `FeedbackStyle.Agua.ink` and so on.
  enum Agua {
    public static let ink = tone(0x111111, 0xF2F2F2)
    public static let muted = tone(0x5C5C5C, 0xA1A1A1)
    public static let faint = tone(0x8F8F8F, 0x6E6E6E)
    public static let paper = tone(0xFFFFFF, 0x0C0C0C)
    public static let wash = tone(0xF7F7F7, 0x151515)
    public static let surface = tone(0xFFFFFF, 0x1E1E1E)
    /// Under a finger, and behind a quiet button.
    public static let hover = tone(0xF0F0F0, 0x252525)
    public static let line = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 1, alpha: 0.08) : UIColor(white: 0, alpha: 0.065) })
    /// The send button: black, white in dark mode.
    public static let solid = tone(0x141414, 0xF2F2F2)
    public static let accent = Color(.displayP3, red: 0.02, green: 0.45, blue: 1)
    public static let danger = Color(.displayP3, red: 0.90, green: 0.14, blue: 0.17)
    public static let positive = Color(.displayP3, red: 0, green: 0.80, blue: 0.44)

    /// Söhne's family name when the app registered it, as Familiar does; otherwise nil, for the system font.
    public static var sohne: String? {
      UIFont.familyNames.first { $0.folding(options: .diacriticInsensitive, locale: nil).caseInsensitiveCompare("Sohne") == .orderedSame }
    }

    private static func tone(_ light: UInt32, _ dark: UInt32) -> Color {
      func color(_ hex: UInt32) -> UIColor {
        UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
      }
      return Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? color(dark) : color(light) })
    }
  }
}

/// What a button does as it's pressed: shrinks a little and dims, as Familiar's do.
struct PressStyle: ButtonStyle {
  var scale: CGFloat = 0.982
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .scaleEffect(configuration.isPressed ? scale : 1)
      .opacity(configuration.isPressed ? 0.85 : 1)
      .animation(FeedbackStyle.motion(FeedbackStyle.press), value: configuration.isPressed)
  }
}

/// Familiar's soft shadows: `small` under fields, `medium` under the screenshot and chips.
extension View {
  func agua(shadow medium: Bool) -> some View {
    shadow(color: .black.opacity(medium ? 0.08 : 0.05), radius: medium ? 18 : 8, y: medium ? 8 : 3)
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
