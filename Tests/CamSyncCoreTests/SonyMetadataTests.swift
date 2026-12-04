import Foundation
import XCTest
@testable import CamSyncCore

/// Sony shooting metadata (`meta` box with handler `nrtm`) must survive re-muxing.
final class SonyMetadataTests: XCTestCase {
    private func box(_ type: String, _ payload: Data) -> Data {
        var d = Data()
        let size = UInt32(8 + payload.count).bigEndian
        withUnsafeBytes(of: size) { d.append(contentsOf: $0) }
        d.append(Data(type.utf8))
        d.append(payload)
        return d
    }

    private func nrtmMeta(xml: String) -> Data {
        var hdlr = Data(count: 8)                      // version/flags + pre_defined
        hdlr.append(Data("nrtm".utf8))
        hdlr.append(Data(count: 12))
        var payload = Data(count: 4)                   // FullBox version/flags
        payload.append(box("hdlr", hdlr))
        payload.append(box("xml ", Data(count: 4) + Data(xml.utf8)))
        return box("meta", payload)
    }

    func testCopiesNRTMetaBoxOnceToEndOfOutput() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("camsync_sony_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let meta = nrtmMeta(xml: #"<Item name="CaptureGammaEquation" value="s-log3-cine"/>"#)
        let src = dir.appendingPathComponent("C0001.MP4")
        let dst = dir.appendingPathComponent("C0001.MOV")
        let other = box("meta", Data(count: 4) + box("hdlr", Data(count: 8) + Data("mdta".utf8) + Data(count: 12)))
        try (box("ftyp", Data("XAVC".utf8)) + box("mdat", Data(count: 64)) + box("moov", Data(count: 16)) + meta).write(to: src)
        let original = box("ftyp", Data("qt  ".utf8)) + box("mdat", Data(count: 32)) + box("moov", Data(count: 16)) + other
        try original.write(to: dst)

        XCTAssertEqual(SonyMetadata.readNRTMeta(from: src), meta)
        XCTAssertNil(SonyMetadata.readNRTMeta(from: dst), "a non-nrtm meta box must not count")

        XCTAssertTrue(try SonyMetadata.appendNRTMeta(from: src, to: dst))
        XCTAssertFalse(try SonyMetadata.appendNRTMeta(from: src, to: dst), "second append is a no-op")
        XCTAssertEqual(try Data(contentsOf: dst), original + meta)

        // Source without Sony metadata: nothing appended.
        let plain = dir.appendingPathComponent("plain.MP4")
        try (box("ftyp", Data("isom".utf8)) + box("moov", Data(count: 8))).write(to: plain)
        XCTAssertFalse(try SonyMetadata.appendNRTMeta(from: plain, to: dst))
    }
}
