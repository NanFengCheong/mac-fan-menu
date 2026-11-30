import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let menuController = MenuBarController()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        menuController.install()
        menuController.handleLaunchFlags()
        Engine.shared.start()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        Engine.shared.shutdown()
    }
}
