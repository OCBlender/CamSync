import Foundation
import CamSyncCore

/// Headless self-test runner invoked via:
/// `CamSync --selftest-record <seconds> <outdir>`
/// Optional env vars:
/// - `CAMSYNC_TEST_DEVICE`: device UID or name substring
/// - `CAMSYNC_TEST_CH_L`: 1-based left channel (default: 1)
/// - `CAMSYNC_TEST_CH_R`: 1-based right channel (empty / "none" / "mono" = mono; omit = 2 if available)
/// - `CAMSYNC_TEST_SEG_SEC`: segment rollover duration in seconds (default: 1800)
/// - `CAMSYNC_TEST_SR`: sample rate (default: 48000)
public enum SelfTestRunner {
    public static func run(seconds: Double, outDirPath: String) -> Int32 {
        let env = ProcessInfo.processInfo.environment
        let devices = AudioDeviceManager.enumerateInputDevices()

        if devices.isEmpty {
            fputs("ERROR: No CoreAudio input devices found.\n", stderr)
            return 1
        }

        let selectedDevice: AudioDeviceInfo
        if let devQuery = env["CAMSYNC_TEST_DEVICE"], !devQuery.isEmpty {
            if let match = devices.first(where: { $0.uid == devQuery || $0.name.localizedCaseInsensitiveContains(devQuery) }) {
                selectedDevice = match
            } else {
                fputs("ERROR: Device matching '\(devQuery)' not found. Available devices:\n", stderr)
                for d in devices {
                    fputs("  - \(d.name) (uid=\(d.uid), ch=\(d.inputChannels), sr=\(Int(d.sampleRate)))\n", stderr)
                }
                return 1
            }
        } else if let def = AudioDeviceManager.resolveDevice(uid: nil) {
            selectedDevice = def
        } else {
            selectedDevice = devices[0]
        }

        let chL = Int(env["CAMSYNC_TEST_CH_L"] ?? "") ?? 1
        let chR: Int?
        if let rawR = env["CAMSYNC_TEST_CH_R"] {
            let lower = rawR.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lower.isEmpty || lower == "none" || lower == "mono" || lower == "nil" {
                chR = nil
            } else {
                chR = Int(lower)
            }
        } else {
            chR = selectedDevice.inputChannels >= 2 ? 2 : nil
        }

        let segSec = Double(env["CAMSYNC_TEST_SEG_SEC"] ?? "") ?? 1800.0
        let sampleRate = Int(env["CAMSYNC_TEST_SR"] ?? "") ?? 48000

        let outDirURL = URL(fileURLWithPath: (outDirPath as NSString).expandingTildeInPath, isDirectory: true)
        let recorder = AudioRecorder()

        var maxPeakDB: [Float] = chR == nil ? [-96.0] : [-96.0, -96.0]
        let peakLock = NSLock()
        recorder.onMeterUpdate = { snap in
            peakLock.lock()
            for i in 0..<min(maxPeakDB.count, snap.peakDB.count) {
                if snap.peakDB[i] > maxPeakDB[i] {
                    maxPeakDB[i] = snap.peakDB[i]
                }
            }
            peakLock.unlock()
        }
        recorder.onError = { err in
            fputs("RECORDER ERROR: \(err.localizedDescription)\n", stderr)
        }

        let chDesc = chR == nil
            ? "mono ch\(chL) (\(selectedDevice.channelDisplayName(for: chL)))"
            : "stereo ch\(chL)/ch\(chR!) (\(selectedDevice.channelDisplayName(for: chL)) / \(selectedDevice.channelDisplayName(for: chR!)))"

        print("SELFTEST: device='\(selectedDevice.name)' inputs=\(selectedDevice.inputChannels) \(chDesc) sr=\(sampleRate) seg=\(segSec)s dur=\(seconds)s")
        fflush(stdout)

        let config = AudioRecorderConfig(
            deviceID: selectedDevice.id,
            channelLeft: chL,
            channelRight: chR,
            targetSampleRate: sampleRate,
            segmentSeconds: segSec,
            outputDirectory: outDirURL
        )

        do {
            try recorder.start(config: config)
        } catch {
            fputs("ERROR: Failed to start recorder: \(error.localizedDescription)\n", stderr)
            return 2
        }

        // Sleep for requested duration
        Thread.sleep(forTimeInterval: max(0.1, seconds))

        let urls = recorder.stop()
        peakLock.lock()
        let peaks = maxPeakDB
        peakLock.unlock()

        for url in urls {
            print("WAV: \(url.path)")
        }
        let peakStr = peaks.enumerated().map { idx, db in
            String(format: "ch%d=%.2f dBFS", idx + 1, db)
        }.joined(separator: ", ")
        print("PEAK: \(peakStr)")
        fflush(stdout)
        return urls.isEmpty ? 3 : 0
    }
}
