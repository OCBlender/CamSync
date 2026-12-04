import Foundation

/// Copies completed local WAV recordings to an optional upload destination (e.g. NAS mount).
/// Skips already-copied files (matching filename and size) and checks volume mount availability.
public struct UploadResult: Sendable {
    public let copiedCount: Int
    public let skippedCount: Int
    public let volumeUnmounted: Bool
    public let errorMessage: String?
}

public enum UploadManager {
    /// Checks whether a destination path is on an unmounted `/Volumes/<name>` mount point.
    public static func isDestinationAvailable(_ destPath: String) -> Bool {
        let trimmed = destPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let expanded = (trimmed as NSString).expandingTildeInPath
        let fm = FileManager.default

        // If path is under /Volumes/<MountName>/..., verify /Volumes/<MountName> is actually mounted.
        if expanded.hasPrefix("/Volumes/") {
            let comps = (expanded as NSString).pathComponents
            // comps = ["/", "Volumes", "<MountName>", ...]
            guard comps.count >= 3 else { return false }
            let mountRoot = "/Volumes/\(comps[2])"
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: mountRoot, isDirectory: &isDir), isDir.boolValue else {
                return false
            }
            // Also check it is a real mount point or readable directory
            return fm.isWritableFile(atPath: mountRoot)
        }

        // For local directories, check parent or directory itself
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: expanded, isDirectory: &isDir) {
            return isDir.boolValue
        }
        return true
    }

    /// Copies file contents only, without extended attributes / ACLs / ownership.
    /// `FileManager.copyItem` also copies xattrs such as `com.apple.provenance`, which
    /// SMB shares (e.g. Synology) reject with EACCES — the whole copy then fails with
    /// "you don't have permission", even though plain data writes are allowed.
    static func copyDataOnly(from src: URL, to dst: URL) throws {
        let flags = copyfile_flags_t(COPYFILE_DATA | COPYFILE_EXCL)
        guard copyfile(src.path, dst.path, nil, flags) == 0 else {
            let code = errno
            throw CocoaError(.fileWriteUnknown, userInfo: [
                NSFilePathErrorKey: dst.path,
                NSUnderlyingErrorKey: POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO),
            ])
        }
    }

    /// Copies specific WAV files (or all `.wav` files in `localDir` when `specificFiles == nil`) to `uploadDir`.
    public static func upload(
        specificFiles: [URL]? = nil,
        localDir: String,
        uploadDir: String,
        excluding: Set<String> = []
    ) async -> UploadResult {
        await Task.detached(priority: .utility) {
            let expandedUpload = (uploadDir as NSString).expandingTildeInPath
            guard isDestinationAvailable(expandedUpload) else {
                return UploadResult(copiedCount: 0, skippedCount: 0, volumeUnmounted: true, errorMessage: nil)
            }

            let fm = FileManager.default
            let destDirURL = URL(fileURLWithPath: expandedUpload, isDirectory: true)
            do {
                try fm.createDirectory(at: destDirURL, withIntermediateDirectories: true)
            } catch {
                return UploadResult(copiedCount: 0, skippedCount: 0, volumeUnmounted: false, errorMessage: error.localizedDescription)
            }

            let filesToCopy: [URL]
            if let specificFiles {
                filesToCopy = specificFiles
            } else {
                let expandedLocal = (localDir as NSString).expandingTildeInPath
                let localURL = URL(fileURLWithPath: expandedLocal, isDirectory: true)
                let contents = (try? fm.contentsOfDirectory(at: localURL, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles])) ?? []
                filesToCopy = contents.filter { $0.pathExtension.lowercased() == "wav" }
            }

            var copied = 0
            var skipped = 0

            for src in filesToCopy {
                // Never copy the segment that is still being recorded.
                if excluding.contains(src.standardizedFileURL.path) { continue }
                guard fm.fileExists(atPath: src.path) else { continue }
                let dst = destDirURL.appendingPathComponent(src.lastPathComponent)

                let srcSize = (try? fm.attributesOfItem(atPath: src.path)[.size] as? NSNumber)?.int64Value ?? -1
                if fm.fileExists(atPath: dst.path) {
                    let dstSize = (try? fm.attributesOfItem(atPath: dst.path)[.size] as? NSNumber)?.int64Value ?? -2
                    if srcSize > 0 && srcSize == dstSize {
                        skipped += 1
                        continue
                    }
                    try? fm.removeItem(at: dst)
                }

                // Atomic-ish copy via temp file so NAS watchers never see a partial WAV
                let tmpDst = destDirURL.appendingPathComponent(".\(src.lastPathComponent).tmp")
                try? fm.removeItem(at: tmpDst)
                do {
                    try copyDataOnly(from: src, to: tmpDst)
                    try fm.moveItem(at: tmpDst, to: dst)
                    copied += 1
                } catch {
                    try? fm.removeItem(at: tmpDst)
                    return UploadResult(copiedCount: copied, skippedCount: skipped, volumeUnmounted: false, errorMessage: error.localizedDescription)
                }
            }

            return UploadResult(copiedCount: copied, skippedCount: skipped, volumeUnmounted: false, errorMessage: nil)
        }.value
    }
}
