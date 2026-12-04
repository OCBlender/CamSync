import CamSyncCore
import Foundation

@main
struct CamSyncCLI {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let sub = args.first else {
            printUsage()
            exit(1)
        }

        switch sub {
        case "align":
            await runAlign(Array(args.dropFirst()))
        case "loudness":
            await runLoudness(Array(args.dropFirst()))
        case "probe":
            await runProbe(Array(args.dropFirst()))
        case "sony-meta":
            runSonyMetaBackfill(Array(args.dropFirst()))
        case "-h", "--help", "help":
            printUsage()
            exit(0)
        default:
            fputs("Unknown subcommand: \(sub)\n\n", stderr)
            printUsage()
            exit(1)
        }
    }

    static func runSonyMetaBackfill(_ args: [String]) {
        var camera: String?
        var out: String?
        var ng = "_ng"
        var i = 0
        while i < args.count {
            let next = i + 1 < args.count ? args[i + 1] : nil
            switch args[i] {
            case "--camera-dir": camera = next; i += 1
            case "--out-dir": out = next; i += 1
            case "--ng-folder": if let next { ng = next }; i += 1
            default: break
            }
            i += 1
        }
        guard let camera, let out else {
            fputs("sony-meta requires --camera-dir and --out-dir\n", stderr)
            exit(1)
        }
        let r = SonyMetadata.backfill(
            cameraDir: URL(fileURLWithPath: camera),
            outputDir: URL(fileURLWithPath: out),
            ngFolderName: ng
        )
        print("Sony metadata: added \(r.added), already present / no metadata \(r.skipped), source missing \(r.missing)")
    }

    static func printUsage() {
        let usage = """
        camsync-cli — CamSync audio-video alignment CLI

        USAGE:
          camsync-cli align [options]
          camsync-cli loudness <file>
          camsync-cli probe <file>
          camsync-cli sony-meta --camera-dir <dir> --out-dir <dir>
                                 Add Sony shooting metadata (S-Log / LUT info) to existing exports

        ALIGN OPTIONS:
          --camera-dir <dir>     Camera clip directory
          --audio-dir <dir>      Mac WAV recording directory (repeatable)
          --out-dir <dir>        Output directory for synced .MOV files
          --only <glob>          Only process clips matching filename glob
          --force                Re-process clips even if output already exists
          --dry-run              Analyze alignment without writing output videos
          --no-ng                Disable NG phrase detection
          --settings <file>      Path to settings.json (default: App Support)
          --window-min <num>     Max clock difference window in minutes
          --target-lufs <num>    Target loudness in LUFS (0 to disable)
          --max-gain-db <num>    Maximum auto-gain in dB
          --pcm24                Write 24-bit integer PCM instead of 32-bit float
          --no-camera-audio      Do not include camera audio as track 2
        """
        print(usage)
    }

    static func runAlign(_ args: [String]) async {
        var settingsPath: String?
        var cameraDir: String?
        var audioDirs: [URL] = []
        var outDir: String?
        var only: String?
        var force = false
        var dryRun = false
        var noNG = false
        var windowMin: Double?
        var targetLUFS: Double?
        var disableLUFS = false
        var maxGainDB: Double?
        var pcm24 = false
        var noCameraAudio = false

        var i = 0
        func nextValue(_ flag: String) -> String {
            i += 1
            guard i < args.count else {
                fputs("Missing value for \(flag)\n", stderr)
                exit(1)
            }
            return args[i]
        }

        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--settings":
                settingsPath = nextValue(arg)
            case "--camera-dir":
                cameraDir = nextValue(arg)
            case "--audio-dir":
                audioDirs.append(URL(fileURLWithPath: nextValue(arg)))
            case "--out-dir":
                outDir = nextValue(arg)
            case "--only":
                only = nextValue(arg)
            case "--force":
                force = true
            case "--dry-run":
                dryRun = true
            case "--no-ng":
                noNG = true
            case "--window-min":
                windowMin = Double(nextValue(arg))
            case "--target-lufs":
                let v = Double(nextValue(arg)) ?? -16.0
                if v == 0 { disableLUFS = true } else { targetLUFS = v }
            case "--max-gain-db":
                maxGainDB = Double(nextValue(arg))
            case "--pcm24":
                pcm24 = true
            case "--no-camera-audio":
                noCameraAudio = true
            case "-h", "--help":
                printUsage()
                exit(0)
            default:
                fputs("Unknown option: \(arg)\n", stderr)
                exit(1)
            }
            i += 1
        }

        var settings: CamSyncSettings
        if let settingsPath {
            settings = CamSyncSettings.load(from: URL(fileURLWithPath: settingsPath))
        } else {
            settings = CamSyncSettings.load()
        }

        if let cameraDir { settings.cameraDir = cameraDir }
        if let outDir { settings.outputDir = outDir }
        if let windowMin { settings.windowMinutes = windowMin }
        if disableLUFS { settings.targetLUFS = nil }
        else if let targetLUFS { settings.targetLUFS = targetLUFS }
        if let maxGainDB { settings.maxGainDB = maxGainDB }
        if pcm24 { settings.audioFormat = .pcm24 }
        if noCameraAudio { settings.keepCameraAudio = false }
        if noNG { settings.ngEnabled = false }

        if settings.cameraDir.isEmpty {
            fputs("Error: --camera-dir is required (or set cameraDir in settings.json)\n", stderr)
            exit(1)
        }
        if settings.outputDir.isEmpty && !dryRun {
            fputs("Error: --out-dir is required (or set outputDir in settings.json)\n", stderr)
            exit(1)
        }

        let job = AlignmentJob(
            settings: settings,
            audioDirs: audioDirs.isEmpty ? nil : audioDirs,
            ngDetector: settings.ngEnabled ? SpeechNGDetector() : nil
        )

        do {
            let results = try await job.run(only: only, force: force, dryRun: dryRun) { event in
                switch event {
                case .log(let msg):
                    print(msg)
                    fflush(stdout)
                case .started:
                    break
                case .clipStarted:
                    break
                case .clipFinished(let idx, let total, let r):
                    let peakStr = r.peak.map { String(format: "%.3f", $0) } ?? "-"
                    let fineStr = r.fine.map { String(format: "%.3f", $0) } ?? "-"
                    let offStr = r.offsetSeconds.map { String(format: "%.5fs", $0) } ?? "-"
                    var extra = ""
                    if let lufs = r.lufs, let g = r.gainDB {
                        extra += String(format: "  LUFS %.1f (%+.1fdB)", lufs, g)
                    }
                    if let t = r.transcript, !t.isEmpty {
                        extra += "  tail=\"\(t)\""
                    }
                    let nameCol = r.name.padding(toLength: 22, withPad: " ", startingAt: 0)
                    let statusCol = r.status.displayString.padding(toLength: 10, withPad: " ", startingAt: 0)
                    print(String(
                        format: "  [%d/%d] %@ %@ offset=%@  corr=%@/%@  drift=%+.1fppm  %.1fs%@",
                        idx, total, nameCol, statusCol,
                        offStr, peakStr, fineStr, r.driftPPM, r.seconds, extra
                    ))
                    fflush(stdout)
                case .finished(let ok, let ng, let failed):
                    print("== Done: ok=\(ok) ng=\(ng) failed=\(failed)")
                    fflush(stdout)
                }
            }
            let bad = results.filter { !$0.status.isSuccess }.count
            exit(bad == 0 ? 0 : 2)
        } catch {
            fputs("Error: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    static func runLoudness(_ args: [String]) async {
        guard let path = args.first else {
            fputs("Usage: camsync-cli loudness <file>\n", stderr)
            exit(1)
        }
        let url = URL(fileURLWithPath: path)
        do {
            if let lufs = try await LoudnessMeter.measureFile(url: url) {
                print(String(format: "%.2f LUFS", lufs))
                exit(0)
            } else {
                print("Silence / below -70 LUFS")
                exit(0)
            }
        } catch {
            fputs("Error: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    static func runProbe(_ args: [String]) async {
        guard let path = args.first else {
            fputs("Usage: camsync-cli probe <file>\n", stderr)
            exit(1)
        }
        let url = URL(fileURLWithPath: path)
        do {
            let info = try await ClipInfo.probe(url: url)
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime]
            print("name:          \(info.name)")
            print(String(format: "duration:      %.6f s", info.duration))
            print("creation_date: \(info.creationDate.map { iso.string(from: $0) } ?? "nil")")
            print("has_audio:     \(info.hasAudio)")
            print("video_codec:   \(info.videoCodec ?? "nil")")
            print("tc_track:      \(info.hasTimecodeTrack)")
            print("timecode:      \(info.timecodeString ?? "nil")")
            exit(0)
        } catch {
            fputs("Error: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }
}
