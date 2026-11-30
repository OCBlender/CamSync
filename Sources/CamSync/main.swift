import Cocoa
import Foundation

// Check for headless self-test mode before launching AppKit UI:
// CamSync --selftest-record <seconds> <outdir>
let args = CommandLine.arguments
if let idx = args.firstIndex(of: "--selftest-record") {
    guard idx + 2 < args.count, let seconds = Double(args[idx + 1]) else {
        fputs("Usage: CamSync --selftest-record <seconds> <outdir>\n", stderr)
        exit(64)
    }
    let outDir = args[idx + 2]
    let code = SelfTestRunner.run(seconds: seconds, outDirPath: outDir)
    exit(code)
}

// Launch macOS menu bar app
MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
