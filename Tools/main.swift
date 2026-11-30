import Foundation

let smc = SMC.shared
do {
    try smc.connect()
} catch {
    FileHandle.standardError.write(Data("connect failed: \(error)\n".utf8))
    exit(1)
}
print("connected ok")

if CommandLine.arguments.count >= 2, CommandLine.arguments[1] == "diag" {
    for key in ["#KEY", "FNum", "TC0P", "Tp0A"] {
        for command in [SMCCommand.keyInfo, .readBytes] {
            let result = smc.rawCall(key, command)
            let hex = result.buffer.enumerated().compactMap { index, byte in
                byte == 0 ? nil : "\(index):\(String(byte, radix: 16))"
            }.joined(separator: " ")
            print("\(key)/\(command.rawValue): ret=0x" + String(UInt32(bitPattern: result.ret), radix: 16)
                  + " status=0x" + String(result.status, radix: 16) + " [" + hex + "]")
        }
    }
    exit(0)
}

print("keys: \(smc.keyCount)")

if CommandLine.arguments.count >= 2, CommandLine.arguments[1] == "all" {
    for key in smc.enumerateKeys() {
        guard let reading = smc.read(key) else { continue }
        let value = reading.number.map { String(format: "%.3f", $0) } ?? (reading.text ?? "")
        print("\(key)\t\(reading.info.type)\t\(reading.info.size)\t"
            + String(format: "%d", reading.info.attributes) + "\t" + value)
    }
    exit(0)
}

let arguments = CommandLine.arguments
if arguments.count >= 4, arguments[1] == "set" {
    let fan = Int(arguments[2])!
    let rpm = Double(arguments[3])!
    do {
        try smc.writeNumber("F\(fan)Md", 1)
        try smc.writeNumber("F\(fan)Tg", rpm)
        print("set F\(fan)Tg=\(rpm) F\(fan)Md=1 -> now \(smc.readNumber("F\(fan)Ac") ?? -1)")
    } catch {
        print("write failed: \(error)")
    }
    exit(0)
}
if arguments.count >= 3, arguments[1] == "auto" {
    let fan = Int(arguments[2])!
    do {
        try smc.writeNumber("F\(fan)Md", 0)
        print("auto F\(fan) ok -> \(smc.readNumber("F\(fan)Ac") ?? -1)")
    } catch {
        print("auto write failed: \(error)")
    }
    exit(0)
}
if arguments.count >= 3, arguments[1] == "read" {
    for key in arguments[2...].flatMap({ $0.split(separator: ",") }).map(String.init) {
        if let reading = smc.read(key) {
            print("\(key): type=\(reading.info.type) size=\(reading.info.size) attrs=0x"
                + String(reading.info.attributes, radix: 16)
                + " value=\(reading.number.map { String(format: "%.3f", $0) } ?? "nil")"
                + " raw=\(reading.bytes.map { String(format: "%02x", $0) }.joined(separator: " "))")
        } else {
            print("\(key): <missing>")
        }
    }
    exit(0)
}

if CommandLine.arguments.count >= 2, CommandLine.arguments[1] == "snap" {
    for key in smc.enumerateKeys() where key.hasPrefix("T") || key.hasPrefix("F0") || key.hasPrefix("F1") || key.hasPrefix("fR") {
        if let value = smc.readNumber(key) { print("\(key)\t\(value)") }
    }
    exit(0)
}

let fans = Int(smc.readNumber("FNum") ?? 0)
print("FNum = \(fans)")
for index in 0..<max(fans, 1) {
    for suffix in ["Ac", "Mn", "Mx", "Tg", "Md", "Tt", "Mi", "MN"] {
        let key = "F\(index)\(suffix)"
        if let reading = smc.read(key) {
            print(String(format: "  %@: %@ size=%d attrs=0x%02x value=%.2f",
                         key, reading.info.type, reading.info.size, reading.info.attributes,
                         reading.number ?? -1))
        }
    }
}

let all = smc.enumerateKeys()
let temperature = all.filter { $0.hasPrefix("T") && $0 != "TYPE" }
print("total keys: \(all.count), temperature-like: \(temperature.count)")
for key in temperature {
    guard let reading = smc.read(key), let value = reading.number else { continue }
    if value > 0, value < 130 { print(String(format: "  %@ = %.1f  (%@)", key, value, reading.info.type)) }
}
print("other interesting keys:")
for prefix in ["F", "E", "M", "H", "V", "I", "P", "C"] {
    let hits = all.filter { $0.hasPrefix(prefix) && !$0.hasPrefix("TC") && !$0.hasPrefix("TP") }.sorted()
    if !hits.isEmpty { print("  \(prefix): \(hits.joined(separator: " "))") }
}
smc.disconnect()
