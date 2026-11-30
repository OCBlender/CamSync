import XCTest
@testable import CamSyncCore
final class SettingsTests: XCTestCase {
  func testRoundTrip() throws {
    var s = CamSyncSettings(); s.channelRight = nil; s.targetLUFS = nil
    let d = try JSONEncoder().encode(s)
    let r = try JSONDecoder().decode(CamSyncSettings.self, from: d)
    XCTAssertEqual(s, r)
    let empty = try JSONDecoder().decode(CamSyncSettings.self, from: Data("{}".utf8))
    XCTAssertEqual(empty, CamSyncSettings())
  }
}
