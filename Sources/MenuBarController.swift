import AppKit
import ServiceManagement

final class MenuBarController: NSObject, NSMenuDelegate {
    private let engine = Engine.shared
    private var statusItem: NSStatusItem?
    private let root = NSMenu()
    private let window = SensorWindowController()
    private var liveRows: [(item: NSMenuItem, make: () -> String)] = []
    private var sensorsSubmenu: NSMenu?
    private var sensorsOpen = false
    private var rootOpen = false

    func install() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "…"
        item.button?.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        root.delegate = self
        root.autoenablesItems = false
        item.menu = root
        statusItem = item
        engine.onUpdate = { [weak self] in self?.refreshTitle() }
        refreshTitle()
    }

    /// Synthetic clicks from other processes cannot open a status-item menu,
    /// so the app can be asked to open its own UI (screenshots, demos).
    private var demoRestoreAccessory = false

    func handleLaunchFlags() {
        let args = CommandLine.arguments
        if args.contains("--open-menu") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self, let button = self.statusItem?.button else { return }
                self.demoRestoreAccessory = true
                NSApp.setActivationPolicy(.regular)
                NSApp.activate(ignoringOtherApps: true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    button.performClick(nil)
                }
            }
        }
        if args.contains("--open-window") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                self?.openWindow()
            }
        }
        if args.contains("--open-sensors") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self else { return }
                self.demoRestoreAccessory = true
                NSApp.setActivationPolicy(.regular)
                NSApp.activate(ignoringOtherApps: true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    self?.popSensorsForDemo()
                }
            }
        }
    }

    /// The tracked root menu closes on any focus change and ignores synthetic
    /// presses, so screenshots pop the Sensors submenu directly, anchored at
    /// the status item.
    private func popSensorsForDemo() {
        guard let button = statusItem?.button else { return }
        let location = NSPoint(x: button.bounds.midX, y: button.bounds.midY)
        let event = NSEvent.mouseEvent(with: .leftMouseDown, location: location, modifierFlags: [],
                                       timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: button.window?.windowNumber ?? 0, context: nil,
                                       eventNumber: 0, clickCount: 1, pressure: 1)
        guard let event else { return }
        let submenu = makeSensorsSubmenu()
        let started = Date()
        NSMenu.popUpContextMenu(submenu, with: event, for: button)
        if Date().timeIntervalSince(started) < 0.2 {
            guard let frame = button.window.map({ $0.convertToScreen(button.convert(button.bounds, to: nil)) }) else { return }
            submenu.popUp(positioning: nil, at: NSPoint(x: frame.minX, y: frame.minY - 4), in: nil)
        }
    }

    func refreshTitle() {
        // The title would re-resolve under an open menu for no benefit; the rows
        // below it are the live readout.
        if !rootOpen { statusItem?.button?.title = engine.menuBarTitle() }
        let fanText = engine.fans.map { "\($0.displayName) \(Int($0.actual.rounded())) rpm" }.joined(separator: "\n")
        statusItem?.button?.toolTip = (["Fan Menu — " + engine.state.title, fanText]
            + [engine.lastEvent ?? ""]).filter { !$0.isEmpty }.joined(separator: "\n")
        refreshVisibleRows()
    }

    /// An open menu shows a frozen snapshot: walk the registered rows so numbers
    /// keep ticking while the user is still reading the list.
    private func refreshVisibleRows() {
        guard root.items.contains(where: { $0.hasSubmenu }) || sensorsOpen else { return }
        for row in liveRows {
            let text = row.make()
            if !text.isEmpty, row.item.title != text { row.item.title = text }
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        if menu === root { rootOpen = true }
        if menu === sensorsSubmenu { sensorsOpen = true }
    }

    func menuDidClose(_ menu: NSMenu) {
        if menu === root {
            rootOpen = false
            if demoRestoreAccessory {
                demoRestoreAccessory = false
                NSApp.setActivationPolicy(.accessory)
            }
        }
        if menu === sensorsSubmenu {
            sensorsOpen = false
            if demoRestoreAccessory {
                demoRestoreAccessory = false
                NSApp.setActivationPolicy(.accessory)
            }
        }
    }

    // MARK: menu construction

    func menuNeedsUpdate(_ menu: NSMenu) {
        // The Sensors submenu shares this delegate; only the root is rebuilt.
        guard menu === root else { return }
        liveRows.removeAll()
        menu.removeAllItems()
        addStateHeader(to: menu)
        menu.addItem(.separator())
        addProfiles(to: menu)
        addFans(to: menu)
        addSensors(to: menu)
        menu.addItem(.separator())
        addControls(to: menu)
    }

    private func addStateHeader(to menu: NSMenu) {
        let header = NSMenuItem(title: engine.state.title, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        liveRows.append((header, { [weak self] in self?.engine.state.title ?? "" }))
        if let event = engine.lastEvent {
            let detail = NSMenuItem(title: event, action: nil, keyEquivalent: "")
            detail.isEnabled = false
            menu.addItem(detail)
            liveRows.append((detail, { [weak self] in self?.engine.lastEvent ?? "" }))
        }
        if engine.helper != .ready {
            let warn = NSMenuItem(title: "Fan writes need the helper", action: #selector(installHelper), keyEquivalent: "")
            warn.target = self
            menu.addItem(warn)
        }
    }

    private func addProfiles(to menu: NSMenu) {
        let container = NSMenuItem(title: "Profile", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        let active = engine.settings.profileID
        for profile in engine.profileList() {
            let item = NSMenuItem(title: profile.name, action: #selector(chooseProfile(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = profile.id
            item.state = profile.id == active ? .on : .off
            if profile.reference == .selected, let id = engine.settings.menuBarKeys.first {
                let value = engine.value(for: id).map { " \(engine.formatTemp($0))" } ?? ""
                item.toolTip = "\(profile.detail) Tracking \(engine.displayTitle(for: id))\(value)."
            } else {
                item.toolTip = profile.detail
            }
            submenu.addItem(item)
        }
        container.submenu = submenu
        menu.addItem(container)
    }

    private func addFans(to menu: NSMenu) {
        guard !engine.fans.isEmpty else {
            let none = NSMenuItem(title: "No fans detected", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
            return
        }
        for fan in engine.fans {
            let container = NSMenuItem(title: "\(fan.displayName) — \(Int(fan.actual.rounded())) rpm",
                                       action: nil, keyEquivalent: "")
            let submenu = NSMenu()
            submenu.autoenablesItems = false
            let mode = engine.mode(for: fan)
            liveRows.append((container, { [weak self] in
                guard let self, let fan = self.engine.fans.first(where: { $0.index == fan.index }) else { return "" }
                return "\(fan.displayName) — \(Int(fan.actual.rounded())) rpm"
            }))
            let automatic = NSMenuItem(title: "Automatic (firmware)", action: #selector(fanAutomatic(_:)), keyEquivalent: "")
            automatic.target = self
            automatic.representedObject = fan.index
            automatic.state = mode == .automatic ? .on : .off
            submenu.addItem(automatic)
            submenu.addItem(.separator())

            let minimum = NSMenuItem(title: String(format: "Minimum  %d rpm", Int(fan.minimum)),
                                     action: #selector(fanFixed(_:)), keyEquivalent: "")
            minimum.target = self
            minimum.representedObject = [String(fan.index): fan.minimum]
            minimum.state = fixedValue(mode).map { abs($0 - fan.minimum) < 1 } == true ? .on : .off
            submenu.addItem(minimum)

            let steps = stride(from: fan.minimum, through: fan.maximum, by: max(250, (fan.maximum - fan.minimum) / 12))
            for rpm in steps {
                if abs(rpm - fan.minimum) < 1 { continue }
                let item = NSMenuItem(title: String(format: "%d rpm", Int(rpm)),
                                      action: #selector(fanFixed(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = [String(fan.index): rpm]
                item.state = fixedValue(mode).map { abs($0 - rpm) < 125 } == true ? .on : .off
                submenu.addItem(item)
            }
            let maximum = NSMenuItem(title: String(format: "Maximum  %d rpm", Int(fan.maximum)),
                                     action: #selector(fanFixed(_:)), keyEquivalent: "")
            maximum.target = self
            maximum.representedObject = [String(fan.index): fan.maximum]
            maximum.state = fixedValue(mode).map { abs($0 - fan.maximum) < 1 } == true ? .on : .off
            submenu.addItem(maximum)

            container.submenu = submenu
            menu.addItem(container)
        }
    }

    private func fixedValue(_ mode: FanMode) -> Double? {
        if case .fixed(let rpm) = mode { return rpm }
        return nil
    }

    private func addSensors(to menu: NSMenu) {
        let container = NSMenuItem(title: "Sensors", action: nil, keyEquivalent: "")
        container.submenu = makeSensorsSubmenu()
        menu.addItem(container)
    }

    private func makeSensorsSubmenu() -> NSMenu {
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        submenu.delegate = self
        sensorsSubmenu = submenu

        let automatic = NSMenuItem(title: "Menu bar: hottest sensor", action: #selector(useHotspot), keyEquivalent: "")
        automatic.target = self
        automatic.state = engine.settings.menuBarKeys.isEmpty ? .on : .off
        submenu.addItem(automatic)
        submenu.addItem(.separator())

        let shown = Set(engine.settings.menuBarKeys)
        let entries: [(id: String, label: String, detail: String)]
        if engine.settings.showAllSensors {
            entries = engine.catalog.all.map { ($0.key, $0.label, $0.key) }
        } else {
            entries = engine.catalog.summaries.map { ($0.id, $0.title, $0.detail) }
        }
        for entry in entries {
            let value = engine.value(for: entry.id).map { engine.formatTemp($0) } ?? "—"
            let item = NSMenuItem(title: "\(value)  \(entry.label)",
                                  action: #selector(toggleMenuBarSensor(_:)), keyEquivalent: "")
            item.target = self
            item.toolTip = entry.detail
            item.representedObject = entry.id
            item.state = shown.contains(entry.id) ? .on : .off
            item.isEnabled = shown.contains(entry.id) || shown.count < 3
            submenu.addItem(item)
            liveRows.append((item, { [weak self] in
                guard let self else { return "" }
                let value = self.engine.value(for: entry.id).map { self.engine.formatTemp($0) } ?? "—"
                return "\(value)  \(entry.label)"
            }))
        }
        submenu.addItem(.separator())
        let expand = NSMenuItem(title: engine.settings.showAllSensors ? "Show only polled sensors" : "Show all sensor keys",
                                action: #selector(toggleShowAll), keyEquivalent: "")
        expand.target = self
        submenu.addItem(expand)
        let open = NSMenuItem(title: "Sensors window…", action: #selector(openWindow), keyEquivalent: "s")
        open.target = self
        submenu.addItem(open)
        return submenu
    }

    private func addControls(to menu: NSMenu) {
        let force = NSMenuItem(title: "Force maximum for 60 s", action: #selector(forceMax), keyEquivalent: "")
        force.target = self
        menu.addItem(force)

        let pause = NSMenuItem(title: engine.pausedByUser ? "Resume control" : "Pause control",
                               action: #selector(togglePause), keyEquivalent: "")
        pause.target = self
        menu.addItem(pause)

        let fallback = NSMenuItem(title: "Automatic fallback: \(engine.settings.thermalOverrideEnabled ? "on" : "off")",
                                  action: #selector(toggleThermal), keyEquivalent: "")
        fallback.target = self
        fallback.state = engine.settings.thermalOverrideEnabled ? .on : .off
        menu.addItem(fallback)

        let unit = NSMenuItem(title: engine.settings.fahrenheit ? "Show °C" : "Show °F",
                              action: #selector(toggleUnit), keyEquivalent: "")
        unit.target = self
        menu.addItem(unit)

        let restore = NSMenuItem(title: "Release fans on quit/sleep", action: #selector(toggleRestore), keyEquivalent: "")
        restore.target = self
        restore.state = engine.settings.restoreAutoOnQuit ? .on : .off
        menu.addItem(restore)

        let login = NSMenuItem(title: "Launch at login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)

        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit Fan Menu", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
    }

    // MARK: actions

    @objc private func chooseProfile(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        engine.select(profileID: id)
    }

    @objc private func fanAutomatic(_ sender: NSMenuItem) {
        guard let index = sender.representedObject as? Int else { return }
        engine.setOverride(.automatic, for: index)
    }

    @objc private func fanFixed(_ sender: NSMenuItem) {
        guard let map = sender.representedObject as? [String: Double], let pair = map.first,
              let index = Int(pair.key) else { return }
        engine.setOverride(.fixed(pair.value), for: index)
    }

    @objc private func toggleMenuBarSensor(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        var keys = engine.settings.menuBarKeys
        if let index = keys.firstIndex(of: key) {
            keys.remove(at: index)
        } else if keys.count < 3 {
            keys.append(key)
        }
        engine.settings.menuBarKeys = keys
        refreshTitle()
    }

    @objc private func useHotspot() {
        engine.settings.menuBarKeys = []
        refreshTitle()
    }

    @objc private func toggleShowAll() {
        engine.settings.showAllSensors.toggle()
    }

    @objc private func toggleUnit() {
        engine.settings.fahrenheit.toggle()
        refreshTitle()
    }

    @objc private func toggleRestore() {
        engine.settings.restoreAutoOnQuit.toggle()
    }

    @objc private func toggleThermal() {
        engine.settings.thermalOverrideEnabled.toggle()
    }

    @objc private func togglePause() {
        engine.setPaused(!engine.pausedByUser)
    }

    @objc private func forceMax() {
        engine.forceMaximum(seconds: 60)
    }

    @objc private func toggleLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled { try service.unregister() } else { try service.register() }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Could not change the login item"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    @objc private func openWindow() {
        window.show()
    }

    @objc private func installHelper() {
        let bundle = Bundle.main.bundlePath.replacingOccurrences(of: "'", with: "'\\''")
        let source = "'\(bundle)/Contents/Helpers/fanmenu-helper'"
        let script = "install -o root -g wheel -m 4755 \(source) /usr/local/bin/fanmenu-helper"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", "do shell script \"\(script)\" with administrator privileges"]
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            NSSound.beep()
        }
        Engine.shared.recheckHelper()
    }
}
