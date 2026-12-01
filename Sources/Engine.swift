import AppKit
import Foundation
import UserNotifications

struct Settings: Codable {
    var menuBarKeys: [String] = []
    var showFanRPM = true
    var profileID = ProfileLibrary.automaticID
    var overrides: [String: String] = [:]
    var customProfile: Profile?
    var pollSeconds = 1.0
    var rampSeconds = 20.0
    var criticalTemp = 95.0
    var recoverTemp = 82.0
    var thermalOverrideEnabled = true
    var restoreAutoOnQuit = true
    var fahrenheit = false
    var showAllSensors = false

    static let defaultsKey = "fanmenu.settings.v1"

    private enum CodingKeys: String, CodingKey {
        case menuBarKeys, showFanRPM, profileID, overrides, customProfile, pollSeconds, rampSeconds
        case criticalTemp, recoverTemp, thermalOverrideEnabled, restoreAutoOnQuit, fahrenheit, showAllSensors
    }

    init() {}

    /// Hand-rolled because the synthesized initializer refuses a blob that
    /// predates any field added since, which would silently reset every
    /// preference rather than just missing the new one.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        menuBarKeys = try container.decodeIfPresent([String].self, forKey: .menuBarKeys) ?? []
        showFanRPM = try container.decodeIfPresent(Bool.self, forKey: .showFanRPM) ?? true
        profileID = try container.decodeIfPresent(String.self, forKey: .profileID) ?? ProfileLibrary.automaticID
        overrides = try container.decodeIfPresent([String: String].self, forKey: .overrides) ?? [:]
        customProfile = try container.decodeIfPresent(Profile.self, forKey: .customProfile)
        pollSeconds = try container.decodeIfPresent(Double.self, forKey: .pollSeconds) ?? 1.0
        rampSeconds = try container.decodeIfPresent(Double.self, forKey: .rampSeconds) ?? 20.0
        criticalTemp = try container.decodeIfPresent(Double.self, forKey: .criticalTemp) ?? 95.0
        recoverTemp = try container.decodeIfPresent(Double.self, forKey: .recoverTemp) ?? 82.0
        thermalOverrideEnabled = try container.decodeIfPresent(Bool.self, forKey: .thermalOverrideEnabled) ?? true
        restoreAutoOnQuit = try container.decodeIfPresent(Bool.self, forKey: .restoreAutoOnQuit) ?? true
        fahrenheit = try container.decodeIfPresent(Bool.self, forKey: .fahrenheit) ?? false
        showAllSensors = try container.decodeIfPresent(Bool.self, forKey: .showAllSensors) ?? false
    }

    static func load() -> Settings {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(Settings.self, from: data) else { return Settings() }
        // 2.0 was the default before per-second polling; migrate it rather than
        // keeping every existing install at the old cadence.
        if decoded.pollSeconds == 2.0 {
            var migrated = decoded
            migrated.pollSeconds = 1.0
            return migrated
        }
        return decoded
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }
}

enum ControlState: Equatable {
    case automatic
    case controlled
    case thermalOverride
    case unavailable(reason: String)

    var title: String {
        switch self {
        case .automatic: return "Firmware automatic"
        case .controlled: return "Controlled by profile"
        case .thermalOverride: return "Thermal override - maximum"
        case .unavailable(let reason): return "Inactive: \(reason)"
        }
    }

    var menuLabel: String {
        switch self {
        case .automatic: return "auto"
        case .controlled: return "manual"
        case .thermalOverride: return "MAX"
        case .unavailable: return "inactive"
        }
    }
}

/// Owns polling, profile resolution, and every automatic fallback path:
/// thermal override, unreadable sensors, and refused writes.
final class Engine {
    static let shared = Engine()

    let smc = SMC.shared
    let catalog = SensorCatalog()
    var settings = Settings.load() { didSet { settings.save() } }

    private(set) var fans: [FanState] = []
    private(set) var readings: [String: Double] = [:]
    private(set) var state: ControlState = .automatic
    private(set) var history: [Double] = []
    private(set) var lastEvent: String?
    private(set) var helper: HelperBridge.Availability = .absent
    var pausedByUser = false

    var onUpdate: (() -> Void)?

    private var timer: Timer?
    private let writeQueue = DispatchQueue(label: "fanmenu.write", qos: .utility)
    private var writeInFlight = false
    private var appliedTargets: [Int: Double] = [:]
    private var desiredTargets: [Int: Double] = [:]
    private var rampClock: [Int: Date] = [:]
    private var rampPump: Timer?
    private var manualFans: Set<Int> = []
    private var consecutiveReadFailures = 0
    private var sensorFault = false
    private var forcedMaxUntil: Date?
    private var nextHelperProbe = Date.distantPast
    private var conflictPolls = 0
    private var conflictRaised = false

    // MARK: lifecycle

    func start() {
        do {
            try smc.connect()
        } catch {
            state = .unavailable(reason: "SMC unreachable")
            lastEvent = "\(error)"
            return
        }
        catalog.discover()
        helper = HelperBridge.availability
        tick()
        reschedule()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(systemWillSleep),
                           name: NSWorkspace.willSleepNotification, object: nil)
        center.addObserver(self, selector: #selector(systemDidWake),
                           name: NSWorkspace.didWakeNotification, object: nil)
    }

    @objc private func systemWillSleep() {
        guard settings.restoreAutoOnQuit else { return }
        releaseControl(reason: "system sleeping", synchronous: true)
    }

    @objc private func systemDidWake() {
        consecutiveReadFailures = 0
        nextHelperProbe = .distantPast
        tick()
    }

    func shutdown() {
        timer?.invalidate()
        timer = nil
        stopRampPump()
        guard settings.restoreAutoOnQuit else { return }
        releaseControl(reason: "app quit", synchronous: true)
    }

    private func reschedule() {
        timer?.invalidate()
        let interval = min(max(settings.pollSeconds, 0.5), 60)
        let next = Timer(timeInterval: interval, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(next, forMode: .common)
        timer = next
    }

    // MARK: polling

    func tick() {
        guard smc.connected else { return }
        refreshFans()
        detectExternalOverride()
        let fresh = catalog.refresh(polledKeys())
        if fresh.isEmpty {
            consecutiveReadFailures += 1
            if consecutiveReadFailures == 3 {
                sensorFault = true
                releaseControl(reason: "sensors unreadable")
                state = .unavailable(reason: "sensors unreadable")
                notify("Fan control inactive: no sensor readings")
            }
            publish()
            return
        }
        consecutiveReadFailures = 0
        sensorFault = false
        readings = fresh
        if let top = hotspot {
            if history.count > 180 { history.removeFirst(history.count - 180) }
            history.append(top)
        }
        evaluate()
        if let until = forcedMaxUntil, Date() >= until {
            forcedMaxUntil = nil
            evaluate()
        }
        publish()
    }

    private func polledKeys() -> [String] {
        var keys = Set(catalog.keySet)
        for id in settings.menuBarKeys { keys.formUnion(catalog.summary(for: id)?.keys ?? [id]) }
        return Array(keys)
    }

    private func refreshFans() {
        let count = Int(smc.readNumber("FNum") ?? 0)
        guard count > 0 else { return }
        if fans.count != count { fans = (0..<count).map { FanState(index: $0) } }
        for index in 0..<count {
            var fan = fans[index]
            fan.actual = smc.readNumber("F\(index)Ac") ?? fan.actual
            fan.commanded = smc.readNumber("F\(index)Tg") ?? fan.commanded
            fan.minimum = smc.readNumber("F\(index)Mn") ?? fan.minimum
            fan.maximum = smc.readNumber("F\(index)Mx") ?? fan.maximum
            fan.firmwareManual = (smc.readNumber("F\(index)Md") ?? 0) != 0
            fan.duty = smc.readNumber("F\(index)Dc")
            fan.readable = true
            fans[index] = fan
        }
    }

    /// Another controller (Macs Fan Control, a daemon) re-asserting its own
    /// targets silently wins every write, so say so instead of pretending.
    private func detectExternalOverride() {
        var mismatch = false
        for fan in fans {
            guard manualFans.contains(fan.index), let want = appliedTargets[fan.index] else { continue }
            if abs(fan.commanded - want) > max(40, (fan.maximum - fan.minimum) * 0.03) { mismatch = true }
        }
        conflictPolls = mismatch ? conflictPolls + 1 : 0
        guard conflictPolls == 3 else {
            // The warning is otherwise sticky, and would keep accusing a tool
            // that has long since stopped rewriting.
            if conflictPolls == 0 && conflictRaised {
                conflictRaised = false
                lastEvent = "Competing tool stopped; profile control resumed"
            }
            return
        }
        conflictRaised = true
        lastEvent = "Another tool is rewriting fan targets: quit competing fan apps"
        notify(lastEvent ?? "")
    }

    // MARK: reference values

    var hotspot: Double? {
        let values = catalog.keySet.compactMap { readings[$0] }.filter { $0 > 0 && $0 < 140 }
        return values.max()
    }

    func reference(for kind: CurveReference) -> Double? {
        guard kind != .hotspot else { return hotspot }
        let group: SensorGroup
        switch kind {
        case .selected:
            // Curves follow the remembered menu bar sensor; if it stops reporting,
            // degrade to the machine peak rather than freezing the ramp.
            if let id = settings.menuBarKeys.first, let value = value(for: id) { return value }
            return hotspot
        case .cpu: group = .cpu
        case .gpu: group = .gpu
        case .battery: group = .battery
        case .hotspot: return hotspot
        }
        let values = (catalog.coreKeys[group] ?? catalog.keySet).compactMap { value(for: $0) }
        return values.isEmpty ? hotspot : values.reduce(0, +) / Double(values.count)
    }

    // MARK: profiles and modes

    func profileList() -> [Profile] {
        var list = ProfileLibrary.builtIns(fanCount: max(fans.count, 1))
        if var custom = settings.customProfile,
           let index = list.firstIndex(where: { $0.id == custom.id }) {
            // Stored before curves could track the selected sensor; there is no
            // picker for references, so normalize instead of keeping a stale one.
            custom.reference = .selected
            list[index] = custom
        }
        return list
    }

    func activeProfile() -> Profile {
        profileList().first { $0.id == settings.profileID } ?? profileList()[0]
    }

    func mode(for fan: FanState) -> FanMode {
        if let raw = settings.overrides[String(fan.index)], let decoded = FanModeCodec.decode(raw) { return decoded }
        return activeProfile().modes[fan.index] ?? .automatic
    }

    func setOverride(_ mode: FanMode, for fanIndex: Int) {
        settings.overrides[String(fanIndex)] = FanModeCodec.encode(mode)
        // The ramp keeps its position on purpose: restarting it from the fan's
        // current speed would make a mid-flight retarget dip backwards first.
        evaluate()
        publish()
    }

    func select(profileID: String) {
        settings.profileID = profileID
        settings.overrides.removeAll()
        appliedTargets.removeAll()
        desiredTargets.removeAll()
        rampClock.removeAll()
        evaluate()
        publish()
    }

    func forceMaximum(seconds: Int = 60) {
        forcedMaxUntil = Date().addingTimeInterval(TimeInterval(seconds))
        for fan in fans {
            appliedTargets[fan.index] = nil
            desiredTargets[fan.index] = nil
            rampClock[fan.index] = nil
        }
        evaluate()
        publish()
    }

    func setPaused(_ paused: Bool) {
        pausedByUser = paused
        if paused {
            releaseControl(reason: "paused by user")
        } else {
            nextHelperProbe = .distantPast
            evaluate()
        }
        publish()
    }

    func recomputeTitle() { publish() }

    func applyPollInterval() { reschedule() }

    /// A slower ramp only bites at the next write, but a faster or instant one
    /// should relieve a fan already creeping upward.
    func applyRampSetting() {
        evaluate()
        publish()
    }

    func recheckHelper() {
        helper = HelperBridge.availability
        nextHelperProbe = Date().addingTimeInterval(helper == .ready ? 30 : 5)
    }

    func releaseControl(reason: String, synchronous: Bool = false) {
        guard !manualFans.isEmpty else {
            state = .automatic
            return
        }
        let pairs = manualFans.map { ("F\($0)Md", Double(0)) }
        manualFans.removeAll()
        appliedTargets.removeAll()
        desiredTargets.removeAll()
        rampClock.removeAll()
        stopRampPump()
        state = .automatic
        lastEvent = "Released control (\(reason))"
        guard helper == .ready else { return }
        // Sleep and quit can interrupt an async write, leaving fans pinned in manual mode.
        if synchronous {
            if case .failure(let error) = HelperBridge.write(pairs) { lastEvent = "release failed: \(error.message)" }
            return
        }
        guard !writeInFlight else { return }
        writeInFlight = true
        writeQueue.async { [weak self] in
            guard let self else { return }
            let outcome = HelperBridge.write(pairs)
            DispatchQueue.main.async {
                self.writeInFlight = false
                if case .failure(let error) = outcome { self.lastEvent = "release failed: \(error.message)" }
            }
        }
    }

    // MARK: control loop

    private func evaluate() {
        guard !fans.isEmpty, !pausedByUser, !sensorFault else { return }
        if writeInFlight { pumpRamp(); return }
        if helper != .ready, Date() >= nextHelperProbe {
            helper = HelperBridge.availability
            nextHelperProbe = Date().addingTimeInterval(30)
        }

        let profile = activeProfile()
        let temp = reference(for: profile.reference)

        if settings.thermalOverrideEnabled, let temp {
            if state != .thermalOverride, temp >= settings.criticalTemp {
                state = .thermalOverride
                lastEvent = "Thermal override at \(Int(temp.rounded())) °C"
                notify("Thermal override: forcing fans to maximum")
            } else if state == .thermalOverride, temp <= settings.recoverTemp {
                state = .automatic
                lastEvent = "Cooled to \(Int(temp.rounded())) °C, resuming profile"
            }
        }

        let now = Date()
        let forcing = state == .thermalOverride || (forcedMaxUntil.map { $0 > now } ?? false)
        var pairs: [(key: String, value: Double)] = []
        var toManual = Set<Int>()
        var toAuto = Set<Int>()

        for fan in fans {
            let resolved: FanMode = forcing ? .fixed(fan.maximum) : mode(for: fan)
            if case .automatic = resolved {
                if manualFans.contains(fan.index) {
                    pairs.append(("F\(fan.index)Md", 0))
                    toAuto.insert(fan.index)
                    appliedTargets[fan.index] = nil
                    desiredTargets.removeValue(forKey: fan.index)
                    rampClock.removeValue(forKey: fan.index)
                }
                continue
            }
            guard let target = resolved.targetRPM(minimum: fan.minimum, maximum: fan.maximum, referenceTemp: temp)
            else { continue }
            let desired = quantizeRPM(target)
            desiredTargets[fan.index] = desired
            switch rampStep(for: fan, desired: desired, forcing: forcing, now: now) {
            case .settled:
                desiredTargets.removeValue(forKey: fan.index)
            case .hold:
                break
            case .apply(let value):
                pairs.append(("F\(fan.index)Tg", value))
                if !manualFans.contains(fan.index) { pairs.append(("F\(fan.index)Md", 1)) }
                toManual.insert(fan.index)
                appliedTargets[fan.index] = value
                rampClock[fan.index] = now
                if abs(value - desired) <= 1 { desiredTargets.removeValue(forKey: fan.index) }
            }
        }

        guard !pairs.isEmpty else {
            if !forcing { state = manualFans.isEmpty ? .automatic : .controlled }
            pumpRamp()
            return
        }
        if helper != .ready {
            for index in toManual {
                appliedTargets[index] = nil
                desiredTargets.removeValue(forKey: index)
                rampClock.removeValue(forKey: index)
            }
            state = .unavailable(reason: helper == .absent ? "write helper not installed" : "helper unusable")
            if lastEvent == nil { lastEvent = state.title }
            return
        }
        submit(pairs: pairs, toManual: toManual, toAuto: toAuto, thermal: forcing)
        pumpRamp()
    }

    private enum RampStep {
        case apply(Double)
        case settled
        case hold
    }

    /// How far a fan may move toward `desired` this pass. The firmware slews to
    /// whatever target it is given as fast as it likes, so pacing a change —
    /// which is the whole difference between a fan that breathes and one that
    /// revs — has to happen before the write.
    private func rampStep(for fan: FanState, desired: Double, forcing: Bool, now: Date) -> RampStep {
        let written = appliedTargets[fan.index]
        if forcing { return written.map { abs($0 - desired) <= 1 ? .settled : .apply(desired) } ?? .apply(desired) }
        guard let written else {
            // Taking over from the governor: hand off at the speed the fan is
            // already turning, otherwise the first manual write is itself a rev.
            return .apply(quantizeRPM(min(max(fan.actual, fan.minimum), fan.maximum)))
        }
        let gap = desired - written
        if abs(gap) <= max(20, fan.spanLength * 0.015) { return .settled }
        guard let rate = rampRate(for: fan) else { return .apply(desired) }
        let allowance = rate * max(0, now.timeIntervalSince(rampClock[fan.index] ?? now))
        guard abs(gap) > allowance else { return .apply(desired) }
        let next = quantizeRPM(written + (gap > 0 ? allowance : -allowance))
        return next == written ? .hold : .apply(next)
    }

    /// RPM per second across a fan's own range; nil means change instantly.
    private func rampRate(for fan: FanState) -> Double? {
        guard settings.rampSeconds > 0 else { return nil }
        return fan.spanLength / settings.rampSeconds
    }

    private func quantizeRPM(_ rpm: Double) -> Double { (rpm / 5).rounded() * 5 }

    /// Ramps need sub-poll-rate pacing: at a 10 s refresh a 20 s ramp would be
    /// two steps, so nudge once a second until the target is reached.
    private func pumpRamp() {
        guard !desiredTargets.isEmpty, helper == .ready, rampPump == nil else { return }
        let next = Timer(timeInterval: 1, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.rampPump = nil
            self.evaluate()
            self.publish()
        }
        RunLoop.main.add(next, forMode: .common)
        rampPump = next
    }

    private func stopRampPump() {
        rampPump?.invalidate()
        rampPump = nil
    }

    private func submit(pairs: [(key: String, value: Double)], toManual: Set<Int>, toAuto: Set<Int>, thermal: Bool) {
        writeInFlight = true
        writeQueue.async { [weak self] in
            guard let self else { return }
            let outcome = HelperBridge.write(pairs)
            DispatchQueue.main.async {
                self.writeInFlight = false
                switch outcome {
                case .success:
                    self.manualFans.formUnion(toManual)
                    self.manualFans.subtract(toAuto)
                    if !thermal { self.state = self.manualFans.isEmpty ? .automatic : .controlled }
                case .failure(let error):
                    for index in toManual {
                        self.appliedTargets[index] = nil
                        self.desiredTargets.removeValue(forKey: index)
                        self.rampClock.removeValue(forKey: index)
                    }
                    self.stopRampPump()
                    self.helper = .unusable
                    self.lastEvent = error.message
                    self.state = .unavailable(reason: error.message)
                    self.notify("Fan write failed: \(error.message)")
                }
                self.publish()
            }
        }
    }

    // MARK: presentation helpers

    func formatTemp(_ value: Double) -> String {
        settings.fahrenheit ? "\(Int((value * 9 / 5 + 32).rounded()))°F" : "\(Int(value.rounded()))°"
    }

    /// Accepts a collapsed row id ("g:0:max") or a raw SMC key. Parked blocks report
    /// exactly 0, which is not a temperature anyone can act on.
    func value(for id: String) -> Double? {
        if let summary = catalog.summary(for: id) { return catalog.liveValue(of: summary, readings: readings) }
        guard let raw = readings[id], raw > 0, raw < 140 else { return nil }
        return raw
    }

    func displayTitle(for id: String) -> String {
        if let summary = catalog.summary(for: id) { return summary.title }
        return catalog.sensor(for: id)?.label ?? id
    }

    func menuBarTitle() -> String {
        var parts: [String] = []
        if settings.menuBarKeys.isEmpty {
            if let top = hotspot { parts.append(formatTemp(top)) }
        } else {
            for key in settings.menuBarKeys.prefix(3) {
                if let value = value(for: key) { parts.append(formatTemp(value)) }
            }
        }
        if settings.showFanRPM, let fan = fans.first {
            parts.append(String(format: "%.1fk", fan.actual / 1000))
        }
        if state == .thermalOverride { parts.insert("MAX", at: 0) }
        return parts.isEmpty ? "—" : parts.joined(separator: " ")
    }

    private func publish() { onUpdate?() }

    private func notify(_ text: String) { Notifier.shared.post(text) }
}

enum FanModeCodec {
    static func encode(_ mode: FanMode) -> String {
        guard let data = try? JSONEncoder().encode(mode) else { return "automatic" }
        return String(decoding: data, as: UTF8.self)
    }

    static func decode(_ raw: String) -> FanMode? {
        guard let data = raw.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(FanMode.self, from: data)
    }
}

final class Notifier {
    static let shared = Notifier()
    private var authorized = false
    private var attempted = false

    func post(_ text: String) {
        if !attempted {
            attempted = true
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { granted, _ in
                DispatchQueue.main.async {
                    self.authorized = granted
                    if granted { self.deliver(text) }
                }
            }
            return
        }
        guard authorized else { return }
        deliver(text)
    }

    private func deliver(_ text: String) {
        let content = UNMutableNotificationContent()
        content.title = "Fan Menu"
        content.body = text
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}
