import AVFoundation
import Foundation
@preconcurrency import Speech

public protocol NGDetecting: Sendable {
    func detect(audio: [Float], sampleRate: Double, phrases: [String], locale: String) async throws -> (hit: String?, transcript: String)
}

/// On-device Apple Speech recognizer for detecting NG phrases in clip tails.
/// Returns `(nil, "")` gracefully when speech recognition is not authorized or unavailable.
public final class SpeechNGDetector: NGDetecting, @unchecked Sendable {

    public init() {}

    public func detect(
        audio: [Float],
        sampleRate: Double,
        phrases: [String],
        locale: String
    ) async throws -> (hit: String?, transcript: String) {
        let cleanPhrases = phrases.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !audio.isEmpty, !cleanPhrases.isEmpty else {
            return (nil, "")
        }

        guard SFSpeechRecognizer.authorizationStatus() == .authorized else {
            return (nil, "")
        }

        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: locale)),
              recognizer.isAvailable else {
            return (nil, "")
        }

        // Normalize audio level so quiet speech is recognized reliably
        var maxAbs: Float = 0
        for s in audio {
            let a = abs(s)
            if a > maxAbs { maxAbs = a }
        }
        guard maxAbs > 1e-5 else { return (nil, "") }

        let gain: Float = min(20.0, 0.7 / maxAbs)
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ),
        let pcmBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(audio.count)) else {
            return (nil, "")
        }
        pcmBuffer.frameLength = AVAudioFrameCount(audio.count)
        if let dst = pcmBuffer.floatChannelData?[0] {
            for i in 0..<audio.count {
                dst[i] = max(-1.0, min(1.0, audio[i] * gain))
            }
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = false
        request.contextualStrings = cleanPhrases
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        request.append(pcmBuffer)
        request.endAudio()

        let transcript: String = await withCheckedContinuation { continuation in
            let state = ResumeGuard()
            let task = recognizer.recognitionTask(with: request) { result, error in
                if let result, result.isFinal {
                    state.resumeOnce(continuation, with: result.bestTranscription.formattedString)
                } else if error != nil {
                    state.resumeOnce(continuation, with: "")
                }
            }

            // Safety timeout (15 seconds) so recognition never hangs indefinitely
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 15.0) {
                if !state.isResumed {
                    task.cancel()
                    state.resumeOnce(continuation, with: "")
                }
            }
        }

        let hit = Self.matchPhrase(in: transcript, phrases: cleanPhrases)
        return (hit, transcript)
    }

    public static func matchPhrase(in transcript: String, phrases: [String]) -> String? {
        let stripped = transcript.replacingOccurrences(
            of: #"[\s，。！？、,.!?\"'“”‘’]"#,
            with: "",
            options: .regularExpression
        )
        for p in phrases where !p.isEmpty {
            if stripped.contains(p) {
                return p
            }
        }
        return nil
    }

    private final class ResumeGuard: @unchecked Sendable {
        private let lock = NSLock()
        private var resumed = false

        var isResumed: Bool {
            lock.lock()
            defer { lock.unlock() }
            return resumed
        }

        func resumeOnce(_ cont: CheckedContinuation<String, Never>, with value: String) {
            lock.lock()
            if resumed {
                lock.unlock()
                return
            }
            resumed = true
            lock.unlock()
            cont.resume(returning: value)
        }
    }
}
