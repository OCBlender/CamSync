import XCTest
@testable import CamSyncCore

final class SettingsTests: XCTestCase {
    func testRoundTrip() throws {
        var s = CamSyncSettings()
        s.channelRight = nil
        s.targetLUFS = nil
        s.hotkey = nil
        let d = try JSONEncoder().encode(s)
        let r = try JSONDecoder().decode(CamSyncSettings.self, from: d)
        XCTAssertEqual(s, r)
        XCTAssertNil(r.channelRight)
        XCTAssertNil(r.targetLUFS)
        XCTAssertNil(r.hotkey)

        // Old/partial config missing those keys still falls back to non-nil defaults.
        let empty = try JSONDecoder().decode(CamSyncSettings.self, from: Data("{}".utf8))
        XCTAssertEqual(empty, CamSyncSettings())
        XCTAssertEqual(empty.channelRight, 2)
        XCTAssertEqual(empty.targetLUFS, -16)
        XCTAssertNotNil(empty.hotkey)
    }
}
