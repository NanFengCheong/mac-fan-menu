import Foundation

enum SensorGroup: Int, CaseIterable {
    case cpu, gpu, neural, storage, memory, battery, ambient, power, display, system, other

    var title: String {
        switch self {
        case .cpu: return "CPU"
        case .gpu: return "GPU"
        case .neural: return "Neural engine"
        case .storage: return "Storage"
        case .memory: return "Memory"
        case .battery: return "Battery"
        case .ambient: return "Air / enclosure"
        case .power: return "Power / VR"
        case .display: return "Display"
        case .system: return "System"
        case .other: return "Other"
        }
    }
}

struct Sensor {
    let key: String
    let label: String
    let group: SensorGroup
}

enum Aggregation: String {
    case average = "avg"
    case maximum = "max"
}

/// One row of the sensor list: a family of keys collapsed into a single number.
struct SensorSummary {
    let id: String
    let title: String
    let detail: String
    let keys: [String]
    let aggregation: Aggregation
}

/// Discovers the temperature keys that are populated on this machine and collapses
/// keys that describe the same thing into averaged rows, so the list stays around
/// ten meaningful entries instead of a per-core dump.
final class SensorCatalog {
    private let smc = SMC.shared

    private(set) var all: [Sensor] = []
    private(set) var keys: [String] = []
    private(set) var summaries: [SensorSummary] = []
    private(set) var coreKeys: [SensorGroup: [String]] = [:]
    private(set) var failedReads = 0
    private(set) var lastSuccess = Date.distantPast

    static let temperatureTypes: Set<String> = ["flt ", "sp78", "fpe2"]
    static let rowLimit = 10

    var keySet: [String] { keys }

    func discover() {
        // Filtering on the leading byte keeps the 3464-key walk from naming the
        // ~3100 keys it is going to discard anyway.
        let enumerated = smc.enumerateKeys(include: { ($0 & 0xFF00_0000) == 0x5400_0000 })
        let candidates = enumerated.isEmpty ? Self.probeKeys : enumerated
        var live: [(sensor: Sensor, value: Double)] = []
        for key in candidates {
            guard let info = smc.info(for: key), Self.temperatureTypes.contains(info.type) else { continue }
            guard let value = smc.readNumber(key), Self.isLive(value) else { continue }
            live.append((Self.describe(key), value))
        }

        all = live.map(\.sensor).sorted {
            if $0.group != $1.group { return $0.group.rawValue < $1.group.rawValue }
            return $0.key < $1.key
        }
        keys = all.map(\.key)

        var rows: [SensorSummary] = []
        for group in SensorGroup.allCases {
            let members = live.filter { $0.sensor.group == group }
                .sorted { $0.value > $1.value }
                .map(\.sensor.key)
            guard !members.isEmpty else { continue }
            // The CPU group mixes core thermistors with package, VR and trickle
            // keys that sit far cooler, so an average over the whole group reads
            // tens of degrees below the cores it is supposed to represent.
            let cores = Self.coreFamily(of: members)
            // TCMb is the firmware's own CPU average: individual core keys
            // occasionally blip to ~2° for a tick, which would crash any family
            // mean, while TCMb rides through it smoothly.
            let averageKeys = (group == .cpu && members.contains("TCMb")) ? ["TCMb"] : cores
            coreKeys[group] = averageKeys
            if group == .cpu || group == .gpu {
                rows.append(Self.summary(group: group, keys: members, aggregation: .maximum))
                rows.append(Self.summary(group: group, keys: averageKeys, aggregation: .average))
            } else {
                rows.append(Self.summary(group: group, keys: averageKeys, aggregation: .average))
            }
            if rows.count >= Self.rowLimit { break }
        }
        summaries = Array(rows.prefix(Self.rowLimit))
    }

    /// The 2-char key family the hottest members belong to: on a 125-key CPU group
    /// that is the core thermistors, and it is what a CPU average should mean.
    private static func coreFamily(of sortedMembers: [String]) -> [String] {
        guard sortedMembers.count > 1 else { return sortedMembers }
        var tallies: [String: Int] = [:]
        for key in sortedMembers.prefix(5) { tallies[String(key.prefix(2)), default: 0] += 1 }
        guard let winner = tallies.max(by: { $0.value < $1.value })?.key else { return sortedMembers }
        let family = sortedMembers.filter { $0.hasPrefix(winner) }
        return family.count > 1 ? family : sortedMembers
    }

    private static func summary(group: SensorGroup, keys: [String], aggregation: Aggregation) -> SensorSummary {
        let name: String
        switch (aggregation, keys.count) {
        case (.maximum, _): name = "\(group.title) hottest"
        case (.average, 1): name = group.title
        case (.average, _): name = "\(group.title) avg"
        }
        let detail = keys.count == 1 ? keys[0] : "\(keys.count) × \(String(keys[0].prefix(2))) · peak \(keys[0])"
        return SensorSummary(id: "g:\(group.rawValue):\(aggregation.rawValue)",
                             title: name,
                             detail: detail,
                             keys: keys,
                             aggregation: aggregation)
    }

    func summary(for id: String) -> SensorSummary? {
        summaries.first { $0.id == id }
    }

    /// Recomputed from the live readings every tick, so a collapsed row tracks the
    /// family it stands for instead of freezing on its discovery value.
    func liveValue(of summary: SensorSummary, readings: [String: Double]) -> Double? {
        // Averages additionally drop sub-10° readings: core keys blip to ~2° for
        // a tick, and a family mean that trusts them crashes tens of degrees.
        let floor = summary.aggregation == .average ? 10.0 : 0.0
        let values = summary.keys.compactMap { readings[$0] }.filter { $0 > floor && $0 < 140 }
        guard !values.isEmpty else { return nil }
        switch summary.aggregation {
        case .maximum: return values.max()
        case .average: return values.reduce(0, +) / Double(values.count)
        }
    }

    /// Empty key slots read 0 and parked blocks report a sentinel, so a reading
    /// outside this band means there is nothing worth showing behind the key.
    static func isLive(_ value: Double) -> Bool { value > 0 && value < 125 }

    func refresh(_ keys: [String]) -> [String: Double] {
        var values: [String: Double] = [:]
        var failures = 0
        for key in keys {
            if let value = smc.readNumber(key) {
                values[key] = value
            } else {
                failures += 1
            }
        }
        failedReads = failures
        if failures < keys.count, !keys.isEmpty { lastSuccess = Date() }
        return values
    }

    func sensor(for key: String) -> Sensor? {
        if let known = all.first(where: { $0.key == key }) { return known }
        return Self.describe(key)
    }

    static func describe(_ key: String) -> Sensor {
        let pair = String(key.prefix(2))
        let group: SensorGroup
        switch pair {
        case "TC", "Tp", "TP", "TN", "Tn": group = .cpu
        case "Tg", "TG": group = .gpu
        case "Tq": group = .neural
        case "TS", "Ts": group = .storage
        case "Tm", "TM": group = .memory
        case "Tb", "TB": group = .battery
        case "Ta", "TA": group = .ambient
        case "Tv", "TV", "Tw", "TW": group = .power
        case "Td", "TD": group = .display
        default: group = .system
        }
        // Keys within a family are indistinguishable duplicates, which is exactly
        // why the catalog reports the family instead of the key.
        return Sensor(key: key, label: group.title, group: group)
    }

    /// Used when key enumeration is unavailable on an unknown platform.
    static let probeKeys: [String] = [
        "TC0P", "TC0D", "TC0E", "TC0F", "TC0H", "TC1P", "TC2P", "TC3P", "TCAD", "TCAX",
        "TG0P", "TG0D", "TG0H", "TG1D", "Tq0d", "Tq0t", "TP01", "TP02", "TP03", "TP04",
        "TN0D", "TN0H", "Ts0P", "Ts0S", "TM0P", "TM0S", "TB0T", "TB1T", "TB2T", "TaLP",
        "TaLT", "TAmb", "Th0H", "Th1H", "Th2H", "Tu0H", "Tz0T", "TZ0T", "TL0T", "TCMz",
        "TPD0", "Tp1o", "Tg04", "Ts00", "TD00", "TdgC", "TdgG", "TC4G", "TAXP", "TCMb",
    ]
}
