import Foundation

enum CurveReference: String, Codable, CaseIterable {
    /// The sensor the user picked for the menu bar; when none is selected this
    /// resolves to the hottest sensor, which is what the menu bar then shows.
    case selected
    case hotspot
    case cpu
    case gpu
    case battery

    var title: String {
        switch self {
        case .selected: return "Selected sensor"
        case .hotspot: return "Hottest sensor"
        case .cpu: return "CPU average"
        case .gpu: return "GPU average"
        case .battery: return "Battery"
        }
    }
}

struct CurvePoint: Codable, Equatable {
    var temp: Double
    /// Fraction of the fan's own min..max span, so one profile scales to any fan.
    var level: Double
}

enum FanMode: Codable, Equatable {
    case automatic
    case fixed(Double)
    case curve([CurvePoint])

    var title: String {
        switch self {
        case .automatic: return "Automatic"
        case .fixed(let rpm): return String(format: "Fixed %d RPM", Int(rpm))
        case .curve: return "Temperature curve"
        }
    }

    func targetRPM(minimum: Double, maximum: Double, referenceTemp: Double?) -> Double? {
        switch self {
        case .automatic:
            return nil
        case .fixed(let rpm):
            return min(max(rpm, minimum), maximum)
        case .curve(let points):
            guard let temp = referenceTemp else { return nil }
            guard let first = points.first, let last = points.last else { return nil }
            if temp <= first.temp { return mix(minimum, maximum, first.level) }
            if temp >= last.temp { return mix(minimum, maximum, last.level) }
            for index in 1..<points.count {
                let a = points[index - 1]
                let b = points[index]
                guard temp <= b.temp else { continue }
                let span = b.temp - a.temp
                let step = span > 0 ? (temp - a.temp) / span : 1
                return mix(minimum, maximum, a.level + (b.level - a.level) * step)
            }
            return mix(minimum, maximum, last.level)
        }
    }

    private func mix(_ low: Double, _ high: Double, _ level: Double) -> Double {
        low + (high - low) * min(max(level, 0), 1)
    }
}

struct Profile: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    var detail: String
    var reference: CurveReference
    /// Fan index to mode; an absent entry means automatic.
    var modes: [Int: FanMode]
    var builtIn: Bool

    /// Applies when the profile is selected without a per-fan override.
    func mode(for fan: Int, overrides: [Int: FanMode]) -> FanMode {
        overrides[fan] ?? modes[fan] ?? .automatic
    }
}

enum ProfileLibrary {
    static let automaticID = "automatic"
    static let customID = "custom"

    static func builtIns(fanCount: Int) -> [Profile] {
        var profiles: [Profile] = [
            Profile(id: automaticID, name: "Firmware automatic",
                    detail: "Hand control back to the SMC governor (F*Md = 0).",
                    reference: .hotspot, modes: [:], builtIn: true),
            Profile(id: "silent", name: "Silent",
                    detail: "Hold every fan at its minimum until a thermal override kicks in.",
                    reference: .selected,
                    modes: fanModeMap(fanCount) { .fixed(0) }, builtIn: true),
            Profile(id: "balanced", name: "Balanced",
                    detail: "Gentle ramp: fans start moving around 60 °C.",
                    reference: .selected,
                    modes: fanModeMap(fanCount) {
                        .curve([CurvePoint(temp: 52, level: 0), CurvePoint(temp: 62, level: 0.12),
                                CurvePoint(temp: 72, level: 0.32), CurvePoint(temp: 82, level: 0.58),
                                CurvePoint(temp: 92, level: 0.85), CurvePoint(temp: 99, level: 1)])
                    }, builtIn: true),
            Profile(id: "cool", name: "Cool",
                    detail: "Keeps the chassis cool, audible sooner.",
                    reference: .selected,
                    modes: fanModeMap(fanCount) {
                        .curve([CurvePoint(temp: 45, level: 0.08), CurvePoint(temp: 58, level: 0.28),
                                CurvePoint(temp: 70, level: 0.55), CurvePoint(temp: 82, level: 0.85),
                                CurvePoint(temp: 92, level: 1)])
                    }, builtIn: true),
            Profile(id: "maximum", name: "Maximum",
                    detail: "Full rated speed for every fan.",
                    reference: .hotspot,
                    modes: fanModeMap(fanCount) { .fixed(9_999) }, builtIn: true),
        ]
        profiles.append(Profile(id: customID, name: "Custom curve",
                                detail: "Your own ramp, edited in the Sensors window.",
                                reference: .selected,
                                modes: fanModeMap(fanCount) {
                                    .curve([CurvePoint(temp: 50, level: 0), CurvePoint(temp: 70, level: 0.4),
                                            CurvePoint(temp: 90, level: 1)])
                                }, builtIn: true))
        return profiles
    }

    private static func fanModeMap(_ count: Int, _ make: () -> FanMode) -> [Int: FanMode] {
        var map: [Int: FanMode] = [:]
        for index in 0..<max(count, 1) { map[index] = make() }
        return map
    }
}

struct FanState {
    var index: Int
    var actual: Double = 0
    var commanded: Double = 0
    var minimum: Double = 0
    var maximum: Double = 5_000
    var firmwareManual: Bool = false
    var duty: Double?
    var readable = false
    var appliedTarget: Double?

    var displayName: String { index == 0 ? "Fan 1" : "Fan \(index + 1)" }
    var span: ClosedRange<Double> { minimum...(max(maximum, minimum + 100)) }
    var spanLength: Double { max(maximum - minimum, 100) }

    func clamped(_ rpm: Double) -> Double { min(max(rpm, minimum), maximum) }
}
