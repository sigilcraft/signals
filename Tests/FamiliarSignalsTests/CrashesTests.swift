import XCTest

@testable import FamiliarSignals

final class CrashesTests: XCTestCase {
  override func setUp() {
    try? FileManager.default.removeItem(at: Crashes.file)
    try? FileManager.default.removeItem(at: Crashes.signalFile)
  }

  /// A fatal signal: past the handler's own frames and the system's abort, to where the app went down.
  func testSignalFileSaysWhereTheAppWentDown() throws {
    let text = """
    SIGABRT
    0   Familiar                            0x0000000100f00010 _mh_execute_header + 61456
    1   libsystem_platform.dylib            0x00000001e0001234 _sigtramp + 56
    2   libsystem_kernel.dylib              0x00000001d0000100 __pthread_kill + 8
    3   libsystem_c.dylib                   0x00000001c0000200 abort + 180
    4   hermes                              0x0000000105000300 hermes::vm::Runtime::crash + 40
    5   Familiar                            0x0000000100f00400 _mh_execute_header + 62464
    """
    let saved = try XCTUnwrap(Crashes.fromSignal(text, id: "sig_1"))
    XCTAssertEqual(saved.id, "sig_1")
    XCTAssertEqual(saved.type, "SIGABRT")
    XCTAssertEqual(saved.message, "Crashed with SIGABRT in hermes (hermes::vm::Runtime::crash + 40)")
    XCTAssertEqual(saved.stack.split(separator: "\n").first, "libsystem_kernel.dylib  __pthread_kill + 8")
    XCTAssertFalse(saved.stack.contains("_sigtramp"))
  }

  /// The same crash in two runs reads the same, so it joins the task already on it: no addresses in the message.
  func testSignalMessageLeavesOutAddresses() throws {
    let a = try XCTUnwrap(Crashes.fromSignal("SIGSEGV\n0   Familiar   0x0000000100f00400 _mh_execute_header + 62464\n"))
    let b = try XCTUnwrap(Crashes.fromSignal("SIGSEGV\n0   Familiar   0x0000000104a00400 _mh_execute_header + 62464\n"))
    XCTAssertEqual(a.message, b.message)
    XCTAssertEqual(a.message, "Crashed with SIGSEGV in Familiar (_mh_execute_header + 62464)")
  }

  /// A Swift trap (a force unwrap, fatalError) names the app's code that tripped it, not Swift's own.
  func testSwiftTrapNamesTheAppsCode() throws {
    let text = """
    SIGTRAP
    0   libsystem_platform.dylib   0x00000001e0001234 _sigtramp + 56
    1   libswiftCore.dylib         0x00000001a0000100 $ss17_assertionFailure + 208
    2   Familiar                   0x0000000100f00400 _mh_execute_header + 62464
    """
    XCTAssertEqual(try XCTUnwrap(Crashes.fromSignal(text)).message, "Crashed with SIGTRAP in Familiar (_mh_execute_header + 62464)")
  }

  func testEmptySignalFileIsNothing() {
    XCTAssertNil(Crashes.fromSignal(""))
  }

  /// A watchdog kill is a crash only iOS sees: its report comes in, with why and the main thread's stack.
  func testSystemReportOfAWatchdogKill() throws {
    let report: [String: Any] = [
      "diagnosticMetaData": ["signal": 9, "exceptionType": 10, "terminationReason": "Namespace SPRINGBOARD, Code 0x8badf00d"],
      "callStackTree": ["callStackPerThread": true, "callStacks": [
        ["threadAttributed": false, "callStackRootFrames": [["binaryName": "Other", "offsetIntoBinaryTextSegment": 1]]],
        ["threadAttributed": true, "callStackRootFrames": [
          ["binaryName": "libsystem_kernel.dylib", "offsetIntoBinaryTextSegment": 3000, "subFrames": [
            ["binaryName": "Familiar", "offsetIntoBinaryTextSegment": 123456, "subFrames": [
              ["binaryName": "UIKitCore", "offsetIntoBinaryTextSegment": 77],
            ]],
          ]],
        ]],
      ]],
    ]
    let saved = try XCTUnwrap(Crashes.fromSystemReport(JSONSerialization.data(withJSONObject: report), id: "sig_2"))
    XCTAssertEqual(saved.type, "SIGKILL")
    XCTAssertEqual(saved.message, "Crashed with SIGKILL in Familiar (+ 123456): Namespace SPRINGBOARD, Code 0x8badf00d")
    XCTAssertEqual(saved.stack, "libsystem_kernel.dylib  + 3000\nFamiliar  + 123456\nUIKitCore  + 77")
  }

  /// Crashes the handlers caught were sent already: iOS's report of the same one isn't sent again.
  func testSystemReportOfACaughtSignalIsLeftOut() throws {
    let report: [String: Any] = ["diagnosticMetaData": ["signal": 11], "callStackTree": ["callStacks": []]]
    XCTAssertNil(Crashes.fromSystemReport(try JSONSerialization.data(withJSONObject: report)))
  }

  /// An exception is also an abort: when the last run left both, the exception says more.
  func testExceptionWinsOverItsAbort() throws {
    let exception = Crashes.Saved(id: "sig_3", type: "NSInvalidArgumentException", message: "unrecognized selector", stack: "")
    try JSONEncoder().encode(exception).write(to: Crashes.file)
    try "SIGABRT\n0   libsystem_kernel.dylib   0x1 __pthread_kill + 8\n".write(to: Crashes.signalFile, atomically: true, encoding: .utf8)
    XCTAssertEqual(Crashes.takeSaved(), [exception])
    XCTAssertEqual(Crashes.takeSaved(), [])
  }

  func testSignalAloneIsSent() throws {
    try "SIGBUS\n0   Familiar   0x1 _mh_execute_header + 8\n".write(to: Crashes.signalFile, atomically: true, encoding: .utf8)
    XCTAssertEqual(Crashes.takeSaved().map(\.type), ["SIGBUS"])
    XCTAssertFalse(FileManager.default.fileExists(atPath: Crashes.signalFile.path))
  }
}
