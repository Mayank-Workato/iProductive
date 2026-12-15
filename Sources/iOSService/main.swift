import AppKit
import Foundation
import PCChannel

// iOSService: the only process that calls macOS for PersonalCoach. Every other app reaches
// macOS through the requests and streams served here (contracts/README.md).

let args = CommandLine.arguments
let home = args.firstIndex(of: "--home").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
let paths = PCPaths(home: home)
let server = PCServer(app: "iosservice", version: "0.1.0", paths: paths)
let service = IOSService(server: server, paths: paths)
service.register()

do {
    try server.start()
} catch {
    FileHandle.standardError.write("iosservice: \(error)\n".data(using: .utf8)!)
    exit(1)
}

for sig in [SIGTERM, SIGINT] {
    signal(sig, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    src.setEventHandler {
        service.shutdown()
        server.stop()
        exit(0)
    }
    src.resume()
    service.retain(src)
}

// Background agent: no Dock icon, but a main run loop for ScreenCaptureKit and AppKit callbacks.
let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
app.run()
