#if canImport(UIKit)
import XCTest

@testable import FamiliarSignals

final class ChangeRequestsTests: XCTestCase {
  private func request(_ id: String, _ status: String) -> ChangeRequests.Sent {
    ChangeRequests.Sent(id: id, at: 0, note: id, status: status)
  }

  /// Those the agent is still on come first, those it's finished after, each keeping the server's newest-first order.
  func testSplitKeepsOrderWithinEachSection() {
    let sent = [request("a", "done"), request("b", "working"), request("c", "failed"), request("d", "open"), request("e", "replied")]
    let (going, finished) = ChangeRequestsView.split(sent)
    XCTAssertEqual(going.map(\.id), ["b", "d"])
    XCTAssertEqual(finished.map(\.id), ["a", "c", "e"])
  }

  func testEveryStatusIsInOneSection() {
    for status in ["sending", "open", "working", "building"] { XCTAssertFalse(ChangeRequestsView.finished(status), status) }
    for status in ["replied", "done", "failed", "closed"] { XCTAssertTrue(ChangeRequestsView.finished(status), status) }
  }

  /// Each status reads as a word or two under the note.
  func testLabelsAreShort() {
    for status in ["sending", "open", "working", "building", "replied", "done", "failed", "closed"] {
      XCTAssertLessThanOrEqual(ChangeRequestsView.label(status).split(separator: " ").count, 2, status)
    }
  }

  /// A result that's never read decodes from whatever the server sends, null included.
  func testIgnoredDecodesAnything() throws {
    struct Reply: Decodable { var value: Ignored? }
    for body in [#"{"value":null}"#, #"{"value":"k123"}"#, #"{"value":{"a":1}}"#] {
      XCTAssertNoThrow(try JSONDecoder().decode(Reply.self, from: Data(body.utf8)), body)
    }
  }

  /// A call to the shared hub carries the app and its key along with its own arguments.
  @MainActor func testScopeJoinsTheArguments() throws {
    struct Args: Encodable { var id = "k1"; var text = "hi" }
    let data = try ConvexHTTPBackend.body("changeRequests:answer", Args(), scope: ["app": "ombu", "key": "s"])
    let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    XCTAssertEqual(body["path"] as? String, "changeRequests:answer")
    XCTAssertEqual(body["args"] as? [String: String], ["id": "k1", "text": "hi", "app": "ombu", "key": "s"])
  }

  /// An ask in words alone leaves the screenshot out, and who said it when nobody did, rather than sending null, which
  /// the server would turn down.
  @MainActor func testWordsAloneSendNoScreenshot() throws {
    let args = ChangeRequests.sendArgs(note: "The receipt never came", storageId: nil, screen: "", from: " Ana ", via: "the feedback form")
    let body = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(args)) as? [String: Any])
    XCTAssertNil(body["storageId"])
    XCTAssertEqual(body["from"] as? String, "Ana")
    let bare = try JSONEncoder().encode(ChangeRequests.sendArgs(note: "x", storageId: nil, screen: ""))
    XCTAssertNil(try XCTUnwrap(JSONSerialization.jsonObject(with: bare) as? [String: Any])["from"])
    let context = try XCTUnwrap(body["context"] as? [String: Any])
    XCTAssertNil(context["screen"])
    XCTAssertEqual(context["via"] as? String, "the feedback form")
    XCTAssertNil(context["state"])
  }

  /// What the app says of its state goes as `context.state`, trimmed and kept to 2000 characters, and none goes when
  /// it says nothing.
  @MainActor func testStateGoesInTheContext() throws {
    func context(_ state: String?) throws -> [String: Any] {
      let args = ChangeRequests.sendArgs(note: "x", storageId: "s1", screen: "Recipes", state: state)
      let body = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(args)) as? [String: Any])
      return try XCTUnwrap(body["context"] as? [String: Any])
    }
    XCTAssertEqual(try context("  blur: 12pt, sheet open \n")["state"] as? String, "blur: 12pt, sheet open")
    XCTAssertEqual((try context(String(repeating: "a", count: 5000))["state"] as? String)?.count, 2000)
    for state in [nil, "", " \n "] { XCTAssertNil(try context(state)["state"], String(describing: state)) }
    XCTAssertEqual(try context(nil)["screen"] as? String, "Recipes")
  }
}
#endif
