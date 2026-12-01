import AppKit

/// Lazily built: the window and its views exist only while it is open, so the
/// menu bar app keeps no UI allocations while idle.
final class SensorWindowController: NSObject, NSWindowDelegate {
    private let engine = Engine.shared
    private var window: NSWindow?
    private var sensorRows: [(id: String, checkbox: NSButton, value: NSTextField)] = []
    private var fanRows: [Int: (title: NSTextField, popup: NSPopUpButton, slider: NSSlider)] = [:]
    private var statusLabel: NSTextField?
    private var historyView: HistoryView?
    private var criticalLabel: NSTextField?
    private var recoverLabel: NSTextField?
    private var pollPopup: NSPopUpButton?
    private var refreshTimer: Timer?

    /// Seconds a fan is given to cross its own minimum-to-maximum range; 0 applies
    /// a target immediately.
    static let rampChoices: [Double] = [0, 10, 20, 40, 90]
    static func rampTitle(_ seconds: Double) -> String {
        seconds < 1 ? "Immediate" : "\(Int(seconds)) s"
    }

    func show() {
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        build()
    }

    private func build() {
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 880, height: 560))

        let status = NSTextField(labelWithString: "")
        status.font = NSFont.systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byWordWrapping
        status.maximumNumberOfLines = 2
        status.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(status)
        statusLabel = status

        let install = NSButton(title: "Install write helper", target: self, action: #selector(installHelper))
        install.bezelStyle = .rounded
        install.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(install)

        let chart = HistoryView(frame: NSRect(x: 0, y: 0, width: 250, height: 64))
        chart.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(chart)
        historyView = chart

        let split = NSStackView()
        split.orientation = .horizontal
        split.spacing = 14
        split.alignment = .top
        split.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(split)

        split.addArrangedSubview(makeSensorPane())
        split.addArrangedSubview(makeControlPane())

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 880, height: 560),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "Fan Menu — sensors and fans"
        window.contentView = content
        window.delegate = self
        // Destroyed on close so NSApp.windows stops pinning the whole view tree.
        window.isReleasedWhenClosed = true
        window.center()
        NSLayoutConstraint.activate([
            status.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            status.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            status.trailingAnchor.constraint(equalTo: install.leadingAnchor, constant: -12),
            install.topAnchor.constraint(equalTo: content.topAnchor, constant: 8),
            install.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            chart.topAnchor.constraint(equalTo: status.bottomAnchor, constant: 6),
            chart.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            chart.widthAnchor.constraint(equalToConstant: 250),
            chart.heightAnchor.constraint(equalToConstant: 64),
            split.topAnchor.constraint(equalTo: chart.bottomAnchor, constant: 10),
            split.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            split.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            split.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
        ])
        self.window = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        updateValues()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.updateValues() }
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }

    // MARK: panes

    private func makeSensorPane() -> NSView {
        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        let stack = NSStackView(views: [])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        stack.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)

        let scroll = NSScrollView()
        scroll.documentView = document
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let shown = Set(engine.settings.menuBarKeys)
        let entries: [(id: String, label: String, detail: String)]
        if engine.settings.showAllSensors {
            entries = engine.catalog.all.map { ($0.key, $0.label, $0.key) }
        } else {
            // A core-by-core dump of 100 CPU keys is not a preview; the families are
            // already collapsed into the rows the menu bar can show.
            entries = engine.catalog.summaries.map { ($0.id, $0.title, $0.detail) }
        }
        sensorRows.removeAll()
        for entry in entries {
            let key = entry.id
            let checkbox = NSButton(checkboxWithTitle: entry.label, target: self, action: #selector(toggleSensor(_:)))
            checkbox.identifier = NSUserInterfaceItemIdentifier(key)
            checkbox.state = shown.contains(key) ? .on : .off
            checkbox.font = NSFont.systemFont(ofSize: 11)
            checkbox.translatesAutoresizingMaskIntoConstraints = false
            let keyLabel = NSTextField(labelWithString: entry.detail)
            keyLabel.font = NSFont.monospacedSystemFont(ofSize: 10, weight: .regular)
            keyLabel.textColor = .tertiaryLabelColor
            let value = NSTextField(labelWithString: "—")
            value.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
            value.alignment = .right
            let row = NSStackView(views: [checkbox, keyLabel, NSView(), value])
            row.orientation = .horizontal
            row.spacing = 8
            row.translatesAutoresizingMaskIntoConstraints = false
            row.widthAnchor.constraint(equalToConstant: 430).isActive = true
            checkbox.widthAnchor.constraint(greaterThanOrEqualToConstant: 190).isActive = true
            value.widthAnchor.constraint(equalToConstant: 52).isActive = true
            stack.addArrangedSubview(row)
            sensorRows.append((key, checkbox, value))
        }
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 6),
            stack.topAnchor.constraint(equalTo: document.topAnchor, constant: 6),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -6),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -6),
            document.widthAnchor.constraint(equalTo: scroll.widthAnchor),
        ])

        let footer = NSButton(checkboxWithTitle: "List every discovered sensor key",
                              target: self, action: #selector(toggleShowAll))
        footer.state = engine.settings.showAllSensors ? .on : .off
        footer.font = NSFont.systemFont(ofSize: 11)

        let container = NSStackView(views: [scroll, footer])
        container.orientation = .vertical
        container.alignment = .leading
        container.spacing = 6
        scroll.heightAnchor.constraint(equalToConstant: 400).isActive = true
        scroll.widthAnchor.constraint(equalToConstant: 450).isActive = true
        return container
    }

    private func makeControlPane() -> NSView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        fanRows.removeAll()

        for fan in engine.fans {
            let title = NSTextField(labelWithString: "")
            title.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
            let popup = NSPopUpButton(frame: .zero, pullsDown: false)
            popup.addItems(withTitles: ["Automatic", "Minimum", "Maximum", "Fixed RPM"])
            popup.target = self
            popup.tag = fan.index
            popup.action = #selector(fanModeChanged(_:))
            let slider = NSSlider(value: fan.actual, minValue: fan.minimum, maxValue: fan.maximum,
                                  target: self, action: #selector(fanSliderChanged(_:)))
            slider.tag = fan.index
            slider.isContinuous = false
            slider.widthAnchor.constraint(equalToConstant: 330).isActive = true
            let row = NSStackView(views: [title, popup, slider])
            row.orientation = .vertical
            row.alignment = .leading
            row.spacing = 3
            stack.addArrangedSubview(row)
            fanRows[fan.index] = (title, popup, slider)
        }

        stack.addArrangedSubview(sectionTitle("Ramp speed"))
        let ramp = NSPopUpButton(frame: .zero, pullsDown: false)
        ramp.addItems(withTitles: Self.rampChoices.map(Self.rampTitle))
        ramp.selectItem(at: Self.rampChoices.firstIndex(of: engine.settings.rampSeconds) ?? 2)
        ramp.target = self
        ramp.action = #selector(rampChanged(_:))
        ramp.widthAnchor.constraint(equalToConstant: 150).isActive = true
        let rampHint = NSTextField(labelWithString: "to cross a fan's full range")
        rampHint.font = NSFont.systemFont(ofSize: 11)
        rampHint.textColor = .tertiaryLabelColor
        stack.addArrangedSubview(horizontal([ramp, rampHint]))

        stack.addArrangedSubview(sectionTitle("Automatic fallback"))
        let thermal = NSButton(checkboxWithTitle: "Force maximum when the hottest sensor is critical",
                               target: self, action: #selector(toggleThermal))
        thermal.state = engine.settings.thermalOverrideEnabled ? .on : .off
        thermal.font = NSFont.systemFont(ofSize: 11)
        stack.addArrangedSubview(thermal)

        let critical = NSSlider(value: engine.settings.criticalTemp, minValue: 70, maxValue: 105,
                                target: self, action: #selector(criticalChanged(_:)))
        critical.isContinuous = false
        // Shares its row with the threshold label inside a 360-wide column;
        // at 330 the label clips off the window edge.
        critical.widthAnchor.constraint(equalToConstant: 230).isActive = true
        let criticalText = NSTextField(labelWithString: "")
        criticalText.font = NSFont.systemFont(ofSize: 11)
        criticalLabel = criticalText
        stack.addArrangedSubview(horizontal([critical, criticalText]))

        let recover = NSSlider(value: engine.settings.recoverTemp, minValue: 55, maxValue: 95,
                               target: self, action: #selector(recoverChanged(_:)))
        recover.isContinuous = false
        recover.widthAnchor.constraint(equalToConstant: 230).isActive = true
        let recoverText = NSTextField(labelWithString: "")
        recoverText.font = NSFont.systemFont(ofSize: 11)
        recoverLabel = recoverText
        stack.addArrangedSubview(horizontal([recover, recoverText]))

        let restore = NSButton(checkboxWithTitle: "Release fans back to firmware on quit and sleep",
                               target: self, action: #selector(toggleRestore))
        restore.state = engine.settings.restoreAutoOnQuit ? .on : .off
        restore.font = NSFont.systemFont(ofSize: 11)
        stack.addArrangedSubview(restore)

        stack.addArrangedSubview(sectionTitle("Refresh"))
        let poll = NSPopUpButton(frame: .zero, pullsDown: false)
        poll.addItems(withTitles: ["1 s", "2 s", "5 s", "10 s"])
        poll.selectItem(at: [1, 2, 5, 10].firstIndex(of: Int(engine.settings.pollSeconds)) ?? 1)
        poll.target = self
        poll.action = #selector(pollChanged(_:))
        poll.widthAnchor.constraint(equalToConstant: 90).isActive = true
        stack.addArrangedSubview(horizontal([poll]))

        stack.widthAnchor.constraint(equalToConstant: 360).isActive = true
        return stack
    }

    private func sectionTitle(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        label.textColor = .secondaryLabelColor
        return label
    }

    private func horizontal(_ views: [NSView]) -> NSStackView {
        let row = NSStackView(views: views)
        row.orientation = .horizontal
        row.spacing = 8
        return row
    }

    // MARK: live values

    @objc func updateValues() {
        statusLabel?.stringValue = [
            engine.state.title,
            engine.helper == .ready ? "helper ready" : "helper \(engine.helper == .absent ? "not installed" : "unusable")",
            engine.lastEvent,
        ].compactMap { $0 }.joined(separator: "  ·  ")
        historyView?.samples = engine.history
        historyView?.needsDisplay = true

        for row in sensorRows {
            row.value.stringValue = engine.value(for: row.id).map { engine.formatTemp($0) } ?? "—"
            row.checkbox.isEnabled = shownAllowed(row.id)
        }
        for fan in engine.fans {
            guard let row = fanRows[fan.index] else { continue }
            row.title.stringValue = "\(fan.displayName) — \(Int(fan.actual.rounded())) rpm"
                + "  (target \(Int(fan.commanded.rounded())), range \(Int(fan.minimum))–\(Int(fan.maximum)))"
            let mode = engine.mode(for: fan)
            switch mode {
            case .automatic: row.popup.selectItem(at: 0)
            case .fixed(let rpm) where abs(rpm - fan.minimum) < 1: row.popup.selectItem(at: 1)
            case .fixed(let rpm) where abs(rpm - fan.maximum) < 1: row.popup.selectItem(at: 2)
            case .fixed: row.popup.selectItem(at: 3)
            case .curve: row.popup.selectItem(at: 3)
            }
            row.slider.minValue = fan.minimum
            row.slider.maxValue = fan.maximum
            if case .fixed(let rpm) = mode { row.slider.doubleValue = rpm } else { row.slider.doubleValue = fan.actual }
        }
        criticalLabel?.stringValue = "critical ≥ \(Int(engine.settings.criticalTemp)) °C"
        recoverLabel?.stringValue = "resume ≤ \(Int(engine.settings.recoverTemp)) °C"
    }

    private func shownAllowed(_ key: String) -> Bool {
        engine.settings.menuBarKeys.contains(key) || engine.settings.menuBarKeys.count < 3
    }

    // MARK: actions

    @objc private func toggleSensor(_ sender: NSButton) {
        guard let key = sender.identifier?.rawValue else { return }
        var keys = engine.settings.menuBarKeys
        if let index = keys.firstIndex(of: key) { keys.remove(at: index) } else if keys.count < 3 { keys.append(key) }
        engine.settings.menuBarKeys = keys
        engine.recomputeTitle()
        updateValues()
    }

    @objc private func toggleShowAll() {
        engine.settings.showAllSensors.toggle()
        rebuild()
    }

    private func rebuild() {
        window?.close()
        window = nil
        show()
    }

    @objc private func fanModeChanged(_ sender: NSPopUpButton) {
        let index = sender.tag
        guard let fan = engine.fans.first(where: { $0.index == index }) else { return }
        switch sender.indexOfSelectedItem {
        case 0: engine.setOverride(.automatic, for: index)
        case 1: engine.setOverride(.fixed(fan.minimum), for: index)
        case 2: engine.setOverride(.fixed(fan.maximum), for: index)
        default: engine.setOverride(.fixed((fan.minimum + fan.maximum) / 2), for: index)
        }
        updateValues()
    }

    @objc private func fanSliderChanged(_ sender: NSSlider) {
        let rpm = (sender.doubleValue / 10).rounded() * 10
        engine.setOverride(.fixed(rpm), for: sender.tag)
        updateValues()
    }

    @objc private func toggleThermal(_ sender: NSButton) {
        engine.settings.thermalOverrideEnabled = sender.state == .on
    }

    @objc private func toggleRestore(_ sender: NSButton) {
        engine.settings.restoreAutoOnQuit = sender.state == .on
    }

    @objc private func criticalChanged(_ sender: NSSlider) {
        engine.settings.criticalTemp = (sender.doubleValue / 5).rounded() * 5
        if engine.settings.recoverTemp > engine.settings.criticalTemp - 5 {
            engine.settings.recoverTemp = engine.settings.criticalTemp - 10
        }
        updateValues()
    }

    @objc private func recoverChanged(_ sender: NSSlider) {
        engine.settings.recoverTemp = (sender.doubleValue / 5).rounded() * 5
        if engine.settings.recoverTemp > engine.settings.criticalTemp - 5 {
            engine.settings.criticalTemp = engine.settings.recoverTemp + 10
        }
        updateValues()
    }

    @objc private func pollChanged(_ sender: NSPopUpButton) {
        engine.settings.pollSeconds = Double([1, 2, 5, 10][max(0, sender.indexOfSelectedItem)])
        engine.applyPollInterval()
    }

    @objc private func rampChanged(_ sender: NSPopUpButton) {
        engine.settings.rampSeconds = Self.rampChoices[max(0, sender.indexOfSelectedItem)]
        engine.applyRampSetting()
    }

    @objc private func installHelper() {
        HelperInstaller.install()
        engine.recheckHelper()
        updateValues()
    }

    func windowWillClose(_ notification: Notification) {
        refreshTimer?.invalidate()
        refreshTimer = nil
        window = nil
        sensorRows.removeAll()
        fanRows.removeAll()
        historyView = nil
        statusLabel = nil
    }
}

final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// Minimal polyline: no layers, no images, drawn straight into the view.
final class HistoryView: NSView {
    var samples: [Double] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ dirtyRect: NSRect) {
        guard samples.count > 1 else { return }
        let low = (samples.min() ?? 0) - 1
        let high = (samples.max() ?? 1) + 1
        let span = max(high - low, 1)
        let path = NSBezierPath()
        path.lineWidth = 1.4
        for (index, value) in samples.enumerated() {
            let x = bounds.width * CGFloat(index) / CGFloat(max(samples.count - 1, 1))
            let y = bounds.height * (1 - CGFloat((value - low) / span))
            let point = NSPoint(x: x, y: y)
            if index == 0 { path.move(to: point) } else { path.line(to: point) }
        }
        NSColor.systemOrange.setStroke()
        path.stroke()
        let text = NSAttributedString(string: String(format: "%.0f–%.0f °C", low + 1, high - 1),
                                      attributes: [.font: NSFont.systemFont(ofSize: 9),
                                                   .foregroundColor: NSColor.secondaryLabelColor])
        text.draw(at: NSPoint(x: 3, y: bounds.height - 14))
    }
}

enum HelperInstaller {
    /// Runs the one-time privileged copy through the standard authorization dialog.
    static func install() {
        let bundle = Bundle.main.bundlePath.replacingOccurrences(of: "'", with: "'\\''")
        let script = "install -d -o root -g wheel /usr/local/bin; install -o root -g wheel -m 4755 "
            + "'\(bundle)/Contents/Helpers/fanmenu-helper' /usr/local/bin/fanmenu-helper"
        let escaped = script.replacingOccurrences(of: "\"", with: "\\\"")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", "do shell script \"\(escaped)\" with administrator privileges"]
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            NSSound.beep()
        }
    }
}
