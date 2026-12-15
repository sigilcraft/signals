import Foundation
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif
#if canImport(AuthenticationServices)
import AuthenticationServices
#endif

/// Signals: feedback and errors from any app, straight to Familiar.
///
///     Signals.start(key: "fpk_…")
///     Signals.feedback("The timer skips a second", screenshot: image)
///
/// Every call sends one signal to `POST /v1/signals`: words, where it happened, what happened just before, and who sent
/// it when they're known. Familiar turns it into work on the project, or joins it to work already under way on the same
/// problem. Signals that can't be sent (offline, Familiar unreachable) wait on disk and go out later with the same id, so
/// none is ever counted twice. Crashes are written down as they happen and sent at the next launch.
public enum Signals {
  public static let version = "2026-12-15"
  public static let defaultHost = URL(string: "https://unique-minnow-651.convex.site")!

  public enum Kind: String, Codable, Sendable { case feedback, error, anomaly, report }

  /// What became of a signal. `working`: an agent took it. `waiting`: it's on the owner's list to approve. `joined`: the
  /// same problem as work already open. `received`: being compared with open work. `queued`: not sent yet, will be.
  /// `dropped`: refused (a bad or revoked key, or nothing to say), and not retried.
  public enum Status: String, Sendable { case working, waiting, joined, received, queued, dropped }

  public struct Result: Sendable {
    public let id: String
    public let status: Status
    public let error: String?
  }

  public struct Step: Codable, Sendable {
    public var at: Double?
    public var kind: String?
    public var text: String
  }

  struct Where: Codable, Sendable {
    var screen: String?
    var release: String?
    var device: String?
    var os: String?
    var platform: String?
    var via: String?
  }

  struct ErrorInfo: Codable, Sendable {
    var type: String?
    var message: String?
    var stack: String?
  }

  struct Signal: Codable, Sendable {
    var id: String
    var kind: Kind
    var text: String
    var from: String?
    var `where`: Where?
    var error: ErrorInfo?
    var trail: [Step]?
    var fingerprint: String?
    var links: [String: String]?
    var person: String?
    var install: String?
  }

  /// This install's id, made once and kept: the request list shows each person what they sent from here, and (signed in
  /// with Familiar) from anywhere. Nobody else's.
  public static let install: String = {
    let defaults = UserDefaults.standard
    let name = "familiar.signals.install"
    if let id = defaults.string(forKey: name) { return id }
    let id = "in_\(UUID().uuidString)"
    defaults.set(id, forKey: name)
    return id
  }()

  /// Starts Signals. `key` is the project's publishable `fpk_` key. Crashes from the last run go out now.
  public static func start(key: String, host: URL = defaultHost, release: String? = nil, captureCrashes: Bool = true) {
    started = key
    Task { await core.start(key: key, host: host, release: release ?? appRelease) }
    if captureCrashes { Crashes.install() }
  }

  /// Something someone said about the app, with a picture of what they saw if there is one.
  @discardableResult
  public static func feedback(_ text: String, screenshot: Data? = nil, from: String? = nil, screen: String? = nil) async -> Result {
    await core.send(.feedback, text: text, screenshot: screenshot, from: from, screen: screen)
  }

  #if canImport(UIKit)
  /// The same, with an image: sent as JPEG.
  @discardableResult
  public static func feedback(_ text: String, image: UIImage, from: String? = nil, screen: String? = nil) async -> Result {
    await feedback(text, screenshot: image.jpegData(compressionQuality: 0.8), from: from, screen: screen)
  }
  #endif

  /// An error the app caught. The same one is sent once a minute at most.
  @discardableResult
  public static func error(_ error: Error, screen: String? = nil) async -> Result {
    let ns = error as NSError
    let info = ErrorInfo(type: "\(ns.domain) \(ns.code)", message: error.localizedDescription, stack: Thread.callStackSymbols.prefix(30).joined(separator: "\n"))
    return await core.send(.error, text: error.localizedDescription, error: info, screen: screen)
  }

  /// Something that looks wrong without anyone saying so.
  @discardableResult
  public static func anomaly(_ text: String) async -> Result {
    await core.send(.anomaly, text: text)
  }

  /// The screen they're on now: sent with everything after, and kept in the trail.
  public static func screen(_ name: String) {
    Task { await core.screen(name) }
  }

  /// Something that happened, kept for the next signal's trail ("Tapped Pay").
  public static func step(_ text: String, kind: String = "action") {
    Task { await core.step(text, kind: kind) }
  }

  /// Who's using the app, as Familiar knows them: the token Sign in with Familiar gave, or one your backend got for
  /// them. The owner's list of people then decides whether what they send runs right away. Nil signs out.
  public static func setPerson(_ token: String?) {
    Keychain.set(token)
    Task { await core.setPerson(token) }
  }

  /// Whether someone is signed in with Familiar on this device.
  public static var signedIn: Bool { Keychain.get() != nil }

  #if canImport(AuthenticationServices) && !os(watchOS)
  /// Sign in with Familiar: Google confirms who they are, and nothing else is shared. `returnScheme` is your app's URL
  /// scheme (`ombu`), which the project must list as a return address. Returns their email.
  @MainActor
  public static func signIn(returnScheme: String) async throws -> String {
    guard let key = await core.key, let host = await core.host else { throw SignalsError.notStarted }
    var c = URLComponents(url: host.appendingPathComponent("v1/signals/signin"), resolvingAgainstBaseURL: false)!
    let state = UUID().uuidString
    c.queryItems = [.init(name: "key", value: key), .init(name: "return", value: "\(returnScheme)://signals"), .init(name: "state", value: state)]
    let back: URL = try await withCheckedThrowingContinuation { done in
      let session = ASWebAuthenticationSession(url: c.url!, callbackURLScheme: returnScheme) { url, error in
        if let url { done.resume(returning: url) } else { done.resume(throwing: error ?? SignalsError.cancelled) }
      }
      session.presentationContextProvider = Presenter.shared
      session.prefersEphemeralWebBrowserSession = false
      session.start()
    }
    let q = URLComponents(url: back, resolvingAgainstBaseURL: false)?.queryItems ?? []
    func value(_ n: String) -> String? { q.first { $0.name == n }?.value }
    guard value("state") == state else { throw SignalsError.signIn("This sign in wasn't started here") }
    guard let token = value("token") else { throw SignalsError.signIn(value("error") ?? "Sign in didn't finish") }
    setPerson(token)
    return value("email") ?? ""
  }
  #endif

  /// Sends whatever is still waiting.
  public static func flush() async { await core.flush() }

  public enum SignalsError: LocalizedError {
    case notStarted, cancelled, signIn(String)
    public var errorDescription: String? {
      switch self {
      case .notStarted: return "Signals.start wasn't called"
      case .cancelled: return "Sign in was canceled"
      case .signIn(let m): return m
      }
    }
  }

  static let core = Core()
  /// The key `start` was given, at once (the core takes it a moment later).
  nonisolated(unsafe) static var started: String?

  static var appRelease: String? {
    let info = Bundle.main.infoDictionary ?? [:]
    guard let v = info["CFBundleShortVersionString"] as? String else { return nil }
    return (info["CFBundleVersion"] as? String).map { "\(v) (\($0))" } ?? v
  }
}

/// Everything that changes, on one actor.
actor Core {
  private(set) var key: String?
  private(set) var host: URL?
  private var place = Signals.Where()
  private var trail: [Signals.Step] = []
  private var person: String? = Keychain.get()
  private var recent: [String: Date] = [:]
  private var errorTimes: [Date] = []
  private var draining = false
  private let session = URLSession(configuration: .ephemeral)

  private static var queueFile: URL {
    let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("FamiliarSignals", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appendingPathComponent("queue.json")
  }

  func start(key: String, host: URL, release: String?) async {
    self.key = key
    self.host = host
    place.release = release
    place.via = "signals-swift"
    #if canImport(UIKit) && !os(watchOS)
    let (device, os) = await MainActor.run { (UIDevice.current.model, "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)") }
    place.device = Self.machine ?? device
    place.os = os
    place.platform = "ios"
    #else
    place.os = ProcessInfo.processInfo.operatingSystemVersionString
    place.platform = "macos"
    #endif
    for crash in Crashes.takeSaved() {
      enqueue(signal(.error, text: crash.message, error: Signals.ErrorInfo(type: crash.type, message: crash.message, stack: crash.stack), id: crash.id))
    }
    await flush()
  }

  func screen(_ name: String) {
    place.screen = name
    step("Opened \(name)", kind: "screen")
  }

  func step(_ text: String, kind: String) {
    trail.append(.init(at: Date().timeIntervalSince1970 * 1000, kind: kind, text: String(text.prefix(300))))
    if trail.count > 30 { trail.removeFirst(trail.count - 30) }
  }

  func setPerson(_ token: String?) { person = token }

  func signal(_ kind: Signals.Kind, text: String, error: Signals.ErrorInfo? = nil, from: String? = nil, screen: String? = nil, id: String? = nil) -> Signals.Signal {
    var w = place
    if let screen { w.screen = screen }
    return .init(id: id ?? "sig_\(UUID().uuidString)", kind: kind, text: String(text.prefix(8000)), from: from, where: w, error: error,
                 trail: trail.isEmpty ? nil : trail, fingerprint: nil, links: nil, person: person, install: Signals.install)
  }

  func send(_ kind: Signals.Kind, text: String, error: Signals.ErrorInfo? = nil, screenshot: Data? = nil, from: String? = nil, screen: String? = nil) async -> Signals.Result {
    let s = signal(kind, text: text, error: error, from: from, screen: screen)
    if let error, !allow(error) { return .init(id: s.id, status: .dropped, error: "Sent recently") }
    guard key != nil else { enqueue(s); return .init(id: s.id, status: .queued, error: nil) }
    switch await post(s, screenshot: screenshot) {
    case .some(let r): return r
    case .none:
      // Kept to send later, without the picture: too big to keep, and what they said matters most.
      enqueue(s)
      return .init(id: s.id, status: .queued, error: nil)
    }
  }

  func flush() async {
    guard !draining, key != nil else { return }
    draining = true
    defer { draining = false }
    var q = read()
    while let first = q.first {
      guard await post(first, screenshot: nil) != nil else { return }
      q = read().filter { $0.id != first.id }
      write(q)
    }
  }

  private func allow(_ e: Signals.ErrorInfo) -> Bool {
    let now = Date()
    let shape = "\(e.type ?? "")\n\(e.message ?? "")"
    if let last = recent[shape], now.timeIntervalSince(last) < 60 { return false }
    errorTimes = errorTimes.filter { now.timeIntervalSince($0) < 60 }
    if errorTimes.count >= 20 { return false }
    recent[shape] = now
    errorTimes.append(now)
    return true
  }

  /// The result, or nil when it may go through later.
  private func post(_ s: Signals.Signal, screenshot: Data?) async -> Signals.Result? {
    guard let key, let host else { return nil }
    var req = URLRequest(url: host.appendingPathComponent("v1/signals"))
    req.httpMethod = "POST"
    req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
    req.setValue(Signals.version, forHTTPHeaderField: "Signals-Version")
    guard let json = try? JSONEncoder().encode(s) else { return .init(id: s.id, status: .dropped, error: "Unable to encode") }
    if let screenshot {
      let boundary = "signals-\(UUID().uuidString)"
      req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
      var body = Data()
      func add(_ s: String) { body.append(s.data(using: .utf8)!) }
      add("--\(boundary)\r\nContent-Disposition: form-data; name=\"signal\"\r\nContent-Type: application/json\r\n\r\n")
      body.append(json)
      let png = screenshot.starts(with: [0x89, 0x50, 0x4E, 0x47])
      add("\r\n--\(boundary)\r\nContent-Disposition: form-data; name=\"screenshot\"; filename=\"screenshot.\(png ? "png" : "jpg")\"\r\nContent-Type: \(png ? "image/png" : "image/jpeg")\r\n\r\n")
      body.append(screenshot)
      add("\r\n--\(boundary)--\r\n")
      req.httpBody = body
    } else {
      req.setValue("application/json", forHTTPHeaderField: "Content-Type")
      req.httpBody = json
    }
    guard let (data, res) = try? await session.data(for: req), let http = res as? HTTPURLResponse else { return nil }
    if http.statusCode == 429 || http.statusCode >= 500 { return nil }
    let reply = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    if (200..<300).contains(http.statusCode) {
      return .init(id: s.id, status: Signals.Status(rawValue: reply["status"] as? String ?? "") ?? .received, error: nil)
    }
    return .init(id: s.id, status: .dropped, error: reply["error"] as? String ?? "HTTP \(http.statusCode)")
  }

  private func read() -> [Signals.Signal] {
    guard let data = try? Data(contentsOf: Self.queueFile) else { return [] }
    return (try? JSONDecoder().decode([Signals.Signal].self, from: data)) ?? []
  }

  private func write(_ q: [Signals.Signal]) {
    if q.isEmpty { try? FileManager.default.removeItem(at: Self.queueFile); return }
    try? JSONEncoder().encode(Array(q.suffix(50))).write(to: Self.queueFile, options: .atomic)
  }

  private func enqueue(_ s: Signals.Signal) {
    var q = read()
    if !q.contains(where: { $0.id == s.id }) { q.append(s) }
    write(q)
  }

  /// "iPhone17,1", not just "iPhone".
  private static var machine: String? {
    var info = utsname()
    uname(&info)
    let m = withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    return m.isEmpty || m.hasPrefix("x86") || m.hasPrefix("arm64") ? nil : m
  }
}

/// Crashes: written to disk as the app goes down (nothing can be sent then), and sent at the next start.
enum Crashes {
  struct Saved: Codable { var id: String; var type: String; var message: String; var stack: String }

  static let file: URL = {
    let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("FamiliarSignals", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appendingPathComponent("crash.json")
  }()

  nonisolated(unsafe) private static var previous: (@convention(c) (NSException) -> Void)?
  nonisolated(unsafe) private static var installed = false

  static func install() {
    guard !installed else { return }
    installed = true
    previous = NSGetUncaughtExceptionHandler()
    NSSetUncaughtExceptionHandler { e in
      let saved = Saved(id: "sig_\(UUID().uuidString)", type: e.name.rawValue, message: e.reason ?? e.name.rawValue,
                        stack: e.callStackSymbols.prefix(40).joined(separator: "\n"))
      try? JSONEncoder().encode(saved).write(to: Crashes.file, options: .atomic)
      Crashes.previous?(e)
    }
  }

  static func takeSaved() -> [Saved] {
    guard let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return [] }
    try? FileManager.default.removeItem(at: file)
    return [saved]
  }
}

/// The person token, in the Keychain: it survives reinstalls of the app's data, never leaves the device but to Familiar.
enum Keychain {
  private static let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "so.familiar.signals", kSecAttrAccount as String: "person"]

  static func get() -> String? {
    var q = query
    q[kSecReturnData as String] = true
    var out: AnyObject?
    guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
    return String(data: data, encoding: .utf8)
  }

  static func set(_ token: String?) {
    SecItemDelete(query as CFDictionary)
    guard let token, let data = token.data(using: .utf8) else { return }
    var q = query
    q[kSecValueData as String] = data
    q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
    SecItemAdd(q as CFDictionary, nil)
  }
}

#if canImport(AuthenticationServices) && !os(watchOS)
final class Presenter: NSObject, ASWebAuthenticationPresentationContextProviding {
  static let shared = Presenter()
  func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
    #if canImport(UIKit)
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    return scenes.flatMap(\.windows).first { $0.isKeyWindow } ?? ASPresentationAnchor()
    #else
    return NSApplication.shared.keyWindow ?? ASPresentationAnchor()
    #endif
  }
}
#endif
