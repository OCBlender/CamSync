import Foundation

/// Sony cameras append a top-level ISO `meta` box (handler `nrtm`) to every clip. It carries the
/// NonRealTimeMeta XML (CaptureGammaEquation such as `s-log3-cine`, colour primaries, lens, related
/// LUT) and the embedded "Look Control" LUT. Players and NLEs use it to auto-apply LUTs, but
/// AVFoundation / ffmpeg drop it when re-muxing. Its items are `idat`-relative (construction
/// method 1), so the box can be copied verbatim to the end of the output without fixing offsets.
public enum SonyMetadata {
    static let maxBoxBytes: UInt64 = 64 * 1024 * 1024

    /// Raw bytes of the clip's `nrtm` meta box, or nil if the file has none.
    public static func readNRTMeta(from url: URL) -> Data? {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        guard let (pos, size) = findNRTMeta(fh) else { return nil }
        try? fh.seek(toOffset: pos)
        return try? fh.read(upToCount: Int(size))
    }

    public static func hasNRTMeta(_ url: URL) -> Bool {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? fh.close() }
        return findNRTMeta(fh) != nil
    }

    /// Appends `source`'s shooting-metadata box to `destination` once. Returns true when written.
    @discardableResult
    public static func appendNRTMeta(from source: URL, to destination: URL) throws -> Bool {
        guard let box = readNRTMeta(from: source), !hasNRTMeta(destination) else { return false }
        let fh = try FileHandle(forWritingTo: destination)
        defer { try? fh.close() }
        try fh.seekToEnd()
        try fh.write(contentsOf: box)
        return true
    }

    // MARK: - Box scanning

    private static func findNRTMeta(_ fh: FileHandle) -> (UInt64, UInt64)? {
        guard let fileSize = try? fh.seekToEnd() else { return nil }
        var pos: UInt64 = 0
        while pos + 8 <= fileSize {
            try? fh.seek(toOffset: pos)
            guard let hdr = try? fh.read(upToCount: 16), hdr.count >= 8 else { return nil }
            var size = UInt64(be32(hdr, 0))
            let type = String(decoding: hdr[hdr.startIndex + 4 ..< hdr.startIndex + 8], as: UTF8.self)
            var headerLen: UInt64 = 8
            if size == 1 {
                guard hdr.count >= 16 else { return nil }
                size = (UInt64(be32(hdr, 8)) << 32) | UInt64(be32(hdr, 12))
                headerLen = 16
            } else if size == 0 {
                size = fileSize - pos
            }
            guard size >= headerLen else { return nil }

            if type == "meta" && size <= maxBoxBytes {
                try? fh.seek(toOffset: pos + headerLen)
                if let head = try? fh.read(upToCount: Int(min(size - headerLen, 64))),
                   let r = head.range(of: Data("hdlr".utf8)) {
                    let h = r.lowerBound + 12 // 'hdlr' + version/flags + pre_defined -> handler_type
                    if h + 4 <= head.endIndex, head[h ..< h + 4] == Data("nrtm".utf8) {
                        return (pos, size)
                    }
                }
            }
            pos += size
        }
        return nil
    }

    private static func be32(_ d: Data, _ offset: Int) -> UInt32 {
        let i = d.startIndex + offset
        return (UInt32(d[i]) << 24) | (UInt32(d[i + 1]) << 16) | (UInt32(d[i + 2]) << 8) | UInt32(d[i + 3])
    }

    // MARK: - Backfill

    /// Adds the metadata box to existing exports in `outputDir` (and its NG folder) that lack it,
    /// matching each `.MOV` to the camera clip with the same file stem. Returns the number updated.
    @discardableResult
    public static func backfill(cameraDir: URL, outputDir: URL, ngFolderName: String) -> (added: Int, skipped: Int, missing: Int) {
        let fm = FileManager.default
        var sources: [String: URL] = [:]
        for url in AlignmentJob.listVideoURLs(in: cameraDir, ngFolderName: ngFolderName) ?? [] {
            let stem = url.deletingPathExtension().lastPathComponent
            if sources[stem] == nil { sources[stem] = url }
        }
        var added = 0, skipped = 0, missing = 0
        for dir in [outputDir, outputDir.appendingPathComponent(ngFolderName)] {
            let entries = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
            for out in entries where out.pathExtension.lowercased() == "mov" {
                guard let src = sources[out.deletingPathExtension().lastPathComponent] else {
                    missing += 1
                    continue
                }
                let mtime = (try? fm.attributesOfItem(atPath: out.path))?[.modificationDate] as? Date
                if (try? appendNRTMeta(from: src, to: out)) == true {
                    if let mtime { try? fm.setAttributes([.modificationDate: mtime], ofItemAtPath: out.path) }
                    added += 1
                } else {
                    skipped += 1
                }
            }
        }
        return (added, skipped, missing)
    }
}
