import Foundation

enum HelperError: Error, Equatable {
    case missing
    case unsafePermissions
    case transport(String)
    case rejected(String)

    var message: String {
        switch self {
        case .missing: return "helper not installed"
        case .unsafePermissions: return "helper permissions are not root-owned setuid"
        case .transport(let text): return text
        case .rejected(let text): return text
        }
    }
}

/// Fan target writes are refused with kIOReturnNotPrivileged (0xe00002c1) for
/// ordinary users, so they go through a tiny setuid-root tool that accepts only
/// whitelisted keys. Reads stay in-process: no resident privileged daemon.
enum HelperBridge {
    static let path = "/usr/local/bin/fanmenu-helper"
    static let keyPattern = try! NSRegularExpression(pattern: "^F[0-9](Md|Tg)$")

    enum Availability {
        case absent
        case unusable
        case ready
    }

    static var availability: Availability {
        var details = stat()
        guard lstat(path, &details) == 0 else { return .absent }
        let mode = details.st_mode
        // Reject anything that is not root-owned, setuid, or group/world writable.
        guard details.st_uid == 0, details.st_gid == 0, mode & S_ISUID != 0,
              mode & 0o022 == 0, mode & S_IXUSR != 0 else { return .unusable }
        return .ready
    }

    static func isAllowed(key: String, value: Double) -> Bool {
        guard keyPattern.firstMatch(in: key, range: NSRange(key.startIndex..., in: key)) != nil else { return false }
        guard value.isFinite else { return false }
        return key.hasSuffix("Md") ? (value == 0 || value == 1) : (value >= 0 && value <= 20_000)
    }

    /// Writes several keys in one short-lived process.
    static func write(_ pairs: [(key: String, value: Double)]) -> Result<Void, HelperError> {
        guard availability == .ready else {
            return availability == .absent ? .failure(.missing) : .failure(.unsafePermissions)
        }
        var arguments: [String] = []
        for pair in pairs {
            guard isAllowed(key: pair.key, value: pair.value) else {
                return .failure(.rejected("\(pair.key) is not a controllable fan key"))
            }
            arguments.append(pair.key)
            arguments.append(String(format: "%.1f", pair.value))
        }
        guard !arguments.isEmpty else { return .success(()) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        do {
            try process.run()
        } catch {
            return .failure(.transport(error.localizedDescription))
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let output = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard process.terminationStatus == 0 else {
            return .failure(.rejected(output.isEmpty ? "helper exited \(process.terminationStatus)" : output))
        }
        return .success(())
    }

    static var installHint: String {
        "Install the write helper once with:\n  sudo install -o root -g wheel -m 4755 "
            + "FanMenu.app/Contents/Helpers/fanmenu-helper /usr/local/bin/"
    }
}
