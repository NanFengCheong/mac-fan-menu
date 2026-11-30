import Foundation

/// Setuid-root fan writer. Accepts only whitelisted SMC keys, does one batch of
/// writes, and exits — no resident privileged process.
let arguments = Array(CommandLine.arguments.dropFirst())

func fail(_ message: String, _ code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data("fanmenu-helper: \(message)\n".utf8))
    exit(code)
}

guard geteuid() == 0 else { fail("must run setuid root") }
guard !arguments.isEmpty, arguments.count % 2 == 0, arguments.count <= 16 else {
    fail("usage: fanmenu-helper <KEY> <VALUE> [...]")
}

let allowed: Set<String> = ["F0Md", "F0Tg", "F1Md", "F1Tg", "F2Md", "F2Tg", "F3Md", "F3Tg"]

var pairs: [(key: String, value: Double)] = []
var index = 0
while index < arguments.count {
    let key = arguments[index]
    guard allowed.contains(key) else { fail("key \(key) is not controllable") }
    guard let raw = Double(arguments[index + 1]), raw.isFinite else { fail("bad value for \(key)") }
    if key.hasSuffix("Md") {
        guard raw == 0 || raw == 1 else { fail("mode must be 0 or 1") }
    } else {
        guard raw >= 0, raw <= 12_000 else { fail("rpm out of range") }
    }
    pairs.append((key, raw))
    index += 2
}

let smc = SMC.shared
do {
    try smc.connect()
} catch {
    fail("\(error)")
}

for pair in pairs {
    do {
        try smc.writeNumber(pair.key, pair.value)
    } catch {
        fail("\(error)")
    }
}

// Read back so the caller can log what the firmware accepted.
var echo: [String] = []
for pair in pairs where pair.key.hasSuffix("Tg") {
    let fan = pair.key.dropFirst(1).prefix(1)
    if let actual = smc.readNumber("F\(fan)Tg") { echo.append("F\(fan)Tg=\(Int(actual))") }
}
print(echo.isEmpty ? "ok" : echo.joined(separator: " "))
smc.disconnect()
exit(0)
