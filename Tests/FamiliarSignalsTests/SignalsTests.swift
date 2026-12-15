import XCTest

@testable import FamiliarSignals

final class SignalsTests: XCTestCase {
  /// The shape on the wire is the server's: `where`, not a Swift-escaped name, and nothing sent that wasn't set.
  func testSignalEncodesInTheServersShape() throws {
    let s = Signals.Signal(id: "sig_1", kind: .feedback, text: "The total is wrong", from: nil,
                           where: .init(screen: "Checkout", release: "2.0 (7)", via: "signals-swift"), error: nil,
                           trail: [.init(at: 1, kind: "action", text: "Tapped Pay")], fingerprint: nil, links: nil, person: nil)
    let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(s)) as? [String: Any])
    XCTAssertEqual(json["kind"] as? String, "feedback")
    XCTAssertEqual((json["where"] as? [String: Any])?["screen"] as? String, "Checkout")
    XCTAssertNil(json["from"])
    XCTAssertEqual((json["trail"] as? [[String: Any]])?.first?["text"] as? String, "Tapped Pay")
  }

  /// One id per install, kept: the request list shows each person what they sent from here.
  func testInstallIsMadeOnceAndKept() {
    XCTAssertTrue(Signals.install.hasPrefix("in_"))
    XCTAssertEqual(Signals.install, UserDefaults.standard.string(forKey: "familiar.signals.install"))
    XCTAssertEqual(Signals.install, Signals.install)
  }
}
