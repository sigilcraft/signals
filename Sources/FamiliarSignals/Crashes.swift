import Darwin
import Foundation
#if canImport(MetricKit) && os(iOS)
import MetricKit
#endif

/// Crashes: written to disk as the app goes down (nothing can be sent then), and sent at the next start.
///
/// Three ways in, so no crash goes unreported:
/// - An uncaught Objective-C exception (and a fatal JavaScript error in React Native, which becomes one): its name,
///   reason and stack.
/// - A fatal signal (a bad memory access, a Swift trap, an abort from C++): the signal and the crashing thread's stack,
///   written by a handler that only does what is safe inside one.
/// - What the system kills without a signal the app can catch (the watchdog, when the app hangs on open; running out of
///   a resource): the report iOS hands over at the next launch through MetricKit.
enum Crashes {
  struct Saved: Codable, Equatable { var id: String; var type: String; var message: String; var stack: String }

  static let file: URL = directory.appendingPathComponent("crash.json")
  static let signalFile: URL = directory.appendingPathComponent("crash-signal.txt")

  private static var directory: URL {
    let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("FamiliarSignals", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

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
    FatalSignals.install(path: signalFile.path)
    #if canImport(MetricKit) && os(iOS)
    MXMetricManager.shared.add(SystemReports.shared)
    #endif
  }

  /// What the last run left. An exception is also an abort, so when both are there the exception says more.
  static func takeSaved() -> [Saved] {
    defer {
      try? FileManager.default.removeItem(at: file)
      try? FileManager.default.removeItem(at: signalFile)
    }
    if let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode(Saved.self, from: data) { return [saved] }
    if let text = try? String(contentsOf: signalFile, encoding: .utf8), let saved = fromSignal(text) { return [saved] }
    return []
  }

  /// The signal handler's file: the signal's name on the first line, then the stack as backtrace_symbols_fd wrote it,
  /// one frame a line ("4   Familiar   0x0000000102f3c1a4 _mh_execute_header + 1234").
  static func fromSignal(_ text: String, id: String = "sig_\(UUID().uuidString)") -> Saved? {
    var lines = text.split(separator: "\n").map { String($0) }
    guard let name = lines.first?.trimmingCharacters(in: .whitespaces), !name.isEmpty else { return nil }
    lines.removeFirst()
    // The handler's own frames come first, up to the system's trampoline into it.
    if let trampoline = lines.firstIndex(where: { $0.contains("_sigtramp") }) { lines.removeFirst(trampoline + 1) }
    let frames = lines.map { Frame(line: $0) }
    return saved(id: id, type: name, frames: frames)
  }

  /// A crash report iOS kept (MXCrashDiagnostic's JSON), for the crashes the handlers above can't see: a kill (SIGKILL,
  /// as the watchdog does) or a signal they don't handle. Nil for the rest, which they already sent.
  static func fromSystemReport(_ json: Data, id: String = "sig_\(UUID().uuidString)") -> Saved? {
    guard let report = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] else { return nil }
    let meta = (report["diagnosticMetaData"] ?? report["diagnosticMetadata"]) as? [String: Any] ?? [:]
    let signal = (meta["signal"] as? NSNumber)?.int32Value
    if let signal, FatalSignals.handled.contains(signal) { return nil }
    let name = signal.map(FatalSignals.name) ?? "Crash"
    let reason = (meta["terminationReason"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    // The crashed thread's stack, top frame first: each frame holds the one that called it.
    let stacks = (report["callStackTree"] as? [String: Any])?["callStacks"] as? [[String: Any]] ?? []
    let stack = stacks.first { $0["threadAttributed"] as? Bool == true } ?? stacks.first
    var frames: [Frame] = []
    var next = (stack?["callStackRootFrames"] as? [[String: Any]])?.first
    while let f = next, frames.count < 60 {
      frames.append(Frame(image: f["binaryName"] as? String ?? "?", symbol: (f["offsetIntoBinaryTextSegment"] as? NSNumber).map { "+ \($0)" } ?? ""))
      next = (f["subFrames"] as? [[String: Any]])?.first
    }
    return saved(id: id, type: name, frames: frames, reason: reason)
  }

  private static func saved(id: String, type: String, frames: [Frame], reason: String? = nil) -> Saved {
    // Where it went down: the first frame in the app or a library it ships, past the system's own abort and kill and
    // Swift's own trap (a force unwrap, an index out of range).
    let top = frames.first { !$0.isSystem } ?? frames.first
    var message = "Crashed with \(type)"
    if let top { message += " in \(top.image)\(top.symbol.isEmpty ? "" : " (\(top.symbol))")" }
    if let reason, !reason.isEmpty { message += ": \(reason)" }
    let stack = frames.prefix(40).map { "\($0.image)  \($0.symbol)" }.joined(separator: "\n")
    return Saved(id: id, type: type, message: message, stack: stack)
  }

  struct Frame {
    var image: String
    var symbol: String

    init(image: String, symbol: String) {
      self.image = image
      self.symbol = symbol
    }

    /// One line of backtrace_symbols_fd: index, image, address, then the nearest symbol and the offset from it.
    init(line: String) {
      let parts = line.split(separator: " ", omittingEmptySubsequences: true)
      image = parts.count > 1 ? String(parts[1]) : line
      symbol = parts.count > 3 ? parts[3...].joined(separator: " ") : ""
    }

    var isSystem: Bool {
      ["libsystem_", "libc++abi", "libdyld", "libobjc", "libswiftCore", "dyld", "CoreFoundation", "?"].contains { image.hasPrefix($0) }
    }
  }
}

/// Fatal signals, caught on their way down. Everything the handler touches is made at install: inside it, only calls
/// that are safe in a signal handler (open, write, close, backtrace, sigaction, raise), no Swift allocation.
enum FatalSignals {
  static let handled: [Int32] = [SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGABRT, SIGFPE]

  static func name(_ signal: Int32) -> String {
    switch signal {
    case SIGSEGV: return "SIGSEGV"
    case SIGBUS: return "SIGBUS"
    case SIGILL: return "SIGILL"
    case SIGTRAP: return "SIGTRAP"
    case SIGABRT: return "SIGABRT"
    case SIGFPE: return "SIGFPE"
    case SIGKILL: return "SIGKILL"
    case SIGSYS: return "SIGSYS"
    case SIGPIPE: return "SIGPIPE"
    default: return "Signal \(signal)"
    }
  }

  nonisolated(unsafe) static var path: UnsafeMutablePointer<CChar>?
  nonisolated(unsafe) static var names = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: Int(NSIG))
  nonisolated(unsafe) static var previous = UnsafeMutablePointer<sigaction>.allocate(capacity: Int(NSIG))
  nonisolated(unsafe) static var frames = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: 128)

  static func install(path: String) {
    self.path = strdup(path)
    names.initialize(repeating: nil, count: Int(NSIG))
    // A stack of its own, so a crash from running out of stack can still be written down.
    let size = 64 * 1024
    var alt = stack_t(ss_sp: UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16), ss_size: size, ss_flags: 0)
    sigaltstack(&alt, nil)
    // The first backtrace loads what it needs; inside a handler it must not have to.
    _ = backtrace(frames, 128)
    for s in handled {
      names[Int(s)] = strdup(name(s) + "\n")
      var action = sigaction()
      action.__sigaction_u.__sa_sigaction = onFatalSignal
      action.sa_flags = SA_SIGINFO | SA_ONSTACK
      sigemptyset(&action.sa_mask)
      sigaction(s, &action, previous + Int(s))
    }
  }
}

private func onFatalSignal(_ signal: Int32, _ info: UnsafeMutablePointer<__siginfo>?, _ context: UnsafeMutableRawPointer?) {
  if let path = FatalSignals.path {
    let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
    if fd >= 0 {
      if let name = FatalSignals.names[Int(signal)] { _ = write(fd, name, strlen(name)) }
      let count = backtrace(FatalSignals.frames, 128)
      backtrace_symbols_fd(FatalSignals.frames, count, fd)
      close(fd)
    }
  }
  // Put back what handled it before (the system, or another crash reporter) and let the app go down as it would have,
  // so iOS still keeps its own report.
  sigaction(signal, FatalSignals.previous + Int(signal), nil)
  raise(signal)
}

#if canImport(MetricKit) && os(iOS)
/// iOS's own crash reports, handed over at the next launch.
final class SystemReports: NSObject, MXMetricManagerSubscriber {
  static let shared = SystemReports()

  func didReceive(_ payloads: [MXDiagnosticPayload]) {
    for payload in payloads {
      for crash in payload.crashDiagnostics ?? [] {
        guard let saved = Crashes.fromSystemReport(crash.jsonRepresentation()) else { continue }
        Task { await Signals.core.crashed(saved) }
      }
    }
  }
}
#endif
