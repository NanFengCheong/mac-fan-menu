import AppKit

let application = NSApplication.shared
let delegate = AppDelegate()
application.delegate = delegate

// A plain SIGTERM ends the process without applicationShouldTerminate, which would
// leave the fans pinned in manual mode, so route termination through AppKit.
var signalSources: [DispatchSourceSignal] = []
for signalNumber in [SIGTERM, SIGINT, SIGHUP] {
    signal(signalNumber, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
    source.setEventHandler { application.terminate(nil) }
    source.resume()
    signalSources.append(source)
}

application.run()
