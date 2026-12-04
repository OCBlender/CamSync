import Foundation
import CamSyncCore

/// Bridge between the CamSync menu bar app and CamSyncCore's `AlignmentJob`.
public enum BridgeAlignmentEvent: Sendable {
    case started(total: Int)
    case clipStarted(index: Int, total: Int, name: String)
    case clipFinished(index: Int, total: Int, name: String, summary: String)
    case finished(ok: Int, ng: Int, failed: Int)
    case log(String)
}

public final class AlignmentBridge: @unchecked Sendable {
    public enum BridgeError: Error, LocalizedError {
        case missingFolders

        public var errorDescription: String? {
            switch self {
            case .missingFolders:
                return "Camera folder and Output folder must be configured before aligning."
            }
        }
    }

    private let lock = NSLock()
    private var activeJob: AlignmentJob?

    public init() {}

    public func cancel() {
        let job = lock.withLock { activeJob }
        job?.cancel()
    }

    public func run(
        settings: CamSyncSettings,
        audioDirs: [URL]? = nil,
        liveRecording: Bool = false,
        onEvent: @escaping @Sendable (BridgeAlignmentEvent) -> Void
    ) async throws -> (ok: Int, ng: Int, failed: Int) {
        guard !settings.cameraDir.isEmpty, !settings.outputDir.isEmpty else {
            throw BridgeError.missingFolders
        }

        let job = AlignmentJob(settings: settings, audioDirs: audioDirs)
        job.liveRecording = liveRecording
        lock.withLock { activeJob = job }
        defer { lock.withLock { activeJob = nil } }

        let results = try await job.run { event in
            switch event {
            case .started(let total):
                onEvent(.started(total: total))
            case .clipStarted(let index, let total, let name):
                onEvent(.clipStarted(index: index, total: total, name: name))
            case .clipFinished(let index, let total, let result):
                onEvent(.clipFinished(index: index, total: total, name: result.name, summary: result.status.displayString))
            case .finished(let ok, let ng, let failed):
                onEvent(.finished(ok: ok, ng: ng, failed: failed))
            case .log(let line):
                onEvent(.log(line))
            }
        }

        var ok = 0
        var ng = 0
        var failed = 0
        for r in results {
            switch r.status {
            case .ok, .okCoarseOnly:
                ok += 1
            case .ng:
                ng += 1
            case .waitingForAudio:
                break
            default:
                failed += 1
            }
        }
        return (ok, ng, failed)
    }
}
