import Foundation
import IOKit

/// Thin bridge to the Apple System Management Controller user client.
///
/// On Apple Silicon the platform exposes no `AppleSMC` IOService class; the key
/// store lives behind `AppleSMCKeysEndpoint` instances, only one of which owns
/// the general SMC key space (`role == "SMC"`).
enum SMCCommand: UInt8 {
    case readBytes = 5
    case writeBytes = 6
    case keyFromIndex = 8
    case keyInfo = 9
    case readVers = 12
}

/// Layout of the 80 byte `SMCKeyData_t` exchanged with the kernel.
/// Offsets follow natural C alignment: key 0, vers 4, pLimit 12, info 28,
/// result 40, status 41, data8 42, data32 44, bytes 48.
private enum SMCLayout {
    static let size = 80
    static let key = 0
    static let infoDataSize = 28
    static let infoDataType = 32
    static let infoAttributes = 36
    static let result = 40
    static let data8 = 42
    static let data32 = 44
    static let bytes = 48
}

struct SMCKeyInfo: Hashable {
    var size: Int
    var type: String
    var attributes: UInt8
}

struct SMCReading {
    var key: String
    var info: SMCKeyInfo
    var bytes: [UInt8]

    var number: Double? { SMC.decode(type: info.type, size: info.size, bytes: bytes) }

    var text: String? {
        guard info.type.hasPrefix("ch8") else { return nil }
        return String(bytes: bytes.prefix(info.size), encoding: .utf8)?
            .trimmingCharacters(in: CharacterSet(charactersIn: "\0 "))
    }
}

enum SMCError: Error, CustomStringConvertible {
    case serviceUnavailable
    case openFailed(Int32)
    case callFailed(String, Int32)
    case kernelRejected(String, UInt8)
    case keyMissing(String)
    case readOnly(String)

    var description: String {
        switch self {
        case .serviceUnavailable: return "AppleSMC key endpoint not found"
        case .openFailed(let e): return "IOServiceOpen failed (0x" + String(UInt32(bitPattern: e), radix: 16) + ")"
        case .callFailed(let k, let e): return "SMC call for \(k) failed (0x" + String(UInt32(bitPattern: e), radix: 16) + ")"
        case .kernelRejected(let k, let r): return "SMC rejected request for \(k) (kern_err 0x" + String(r, radix: 16) + ")"
        case .keyMissing(let k): return "key \(k) not present"
        case .readOnly(let k): return "key \(k) is not writable"
        }
    }
}

func smcKeyCode(_ key: String) -> UInt32? {
    let bytes = Array(key.utf8)
    guard bytes.count == 4 else { return nil }
    return (UInt32(bytes[0]) << 24) | (UInt32(bytes[1]) << 16) | (UInt32(bytes[2]) << 8) | UInt32(bytes[3])
}

func smcKeyString(_ code: UInt32) -> String {
    let bytes: [UInt8] = [
        UInt8((code >> 24) & 0xFF), UInt8((code >> 16) & 0xFF),
        UInt8((code >> 8) & 0xFF), UInt8(code & 0xFF),
    ]
    return String(decoding: bytes, as: UTF8.self)
}

final class SMC {
    static let shared = SMC()

    private(set) var connected = false
    private(set) var lastError: String?
    private var conn: io_connect_t = 0
    private var infoCache: [UInt32: SMCKeyInfo] = [:]
    private var request = [UInt8](repeating: 0, count: SMCLayout.size)
    private var reply = [UInt8](repeating: 0, count: SMCLayout.size)

    // MARK: connection

    func connect() throws {
        guard !connected else { return }
        let service = try Self.matchService()
        defer { IOObjectRelease(service) }
        var handle: io_connect_t = 0
        let result = IOServiceOpen(service, mach_task_self_, 0, &handle)
        guard result == KERN_SUCCESS else { throw SMCError.openFailed(result) }
        conn = handle
        connected = true
    }

    func disconnect() {
        guard connected else { return }
        IOServiceClose(conn)
        conn = 0
        connected = false
        infoCache.removeAll()
    }

    private static func matchService() throws -> io_service_t {
        for className in ["AppleSMCKeysEndpoint", "AppleSMC"] {
            guard let matching = IOServiceMatching(className) else { continue }
            var iterator: io_iterator_t = 0
            guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(iterator) }
            var candidate = IOIteratorNext(iterator)
            while candidate != 0 {
                var propertiesRef: Unmanaged<CFMutableDictionary>?
                let lookup = IORegistryEntryCreateCFProperties(candidate, &propertiesRef, kCFAllocatorDefault, 0)
                let properties = (lookup == KERN_SUCCESS) ? (propertiesRef?.takeRetainedValue() as? [String: Any]) : nil
                let isMainRole = (properties?["role"] as? String) == "SMC"
                if isMainRole || className == "AppleSMC" { return candidate }
                IOObjectRelease(candidate)
                candidate = IOIteratorNext(iterator)
            }
        }
        throw SMCError.serviceUnavailable
    }

    // MARK: transport

    /// Results stay in `reply` until the next call; readers copy out what they keep.
    private func transact(_ key: String, _ command: SMCCommand, mutate: (inout [UInt8]) -> Void = { _ in }) throws -> Void {
        guard connected else { throw SMCError.serviceUnavailable }
        guard let code = smcKeyCode(key) else { throw SMCError.keyMissing(key) }
        request.reset()
        request.writeLE(code, at: SMCLayout.key)
        request[SMCLayout.data8] = command.rawValue
        mutate(&request)

        var outputSize = SMCLayout.size
        let result = request.withUnsafeBytes { inputPtr -> kern_return_t in
            reply.withUnsafeMutableBytes { outputPtr in
                IOConnectCallStructMethod(conn, 2, inputPtr.baseAddress, SMCLayout.size,
                                          outputPtr.baseAddress, &outputSize)
            }
        }
        guard result == KERN_SUCCESS else { throw SMCError.callFailed(key, result) }
        let status = reply[SMCLayout.result]
        guard status == 0 else { throw SMCError.kernelRejected(key, status) }
    }

    // MARK: keys

    /// Diagnostics: raw kernel reply for a key-info request, including the full buffer.
    func rawCall(_ key: String, _ command: SMCCommand, data32: UInt32 = 0) -> (ret: Int32, status: UInt8, buffer: [UInt8]) {
        guard connected, let code = smcKeyCode(key) else { return (-1, 0, []) }
        request.reset()
        request.writeLE(code, at: SMCLayout.key)
        request[SMCLayout.data8] = command.rawValue
        request.writeLE(data32, at: SMCLayout.data32)
        var size = SMCLayout.size
        let ret = request.withUnsafeBytes { inPtr -> kern_return_t in
            reply.withUnsafeMutableBytes { outPtr in
                IOConnectCallStructMethod(conn, 2, inPtr.baseAddress, SMCLayout.size, outPtr.baseAddress, &size)
            }
        }
        return (ret, size >= 41 ? reply[SMCLayout.result] : 0xFF, reply)
    }

    func info(for key: String) -> SMCKeyInfo? {
        guard let code = smcKeyCode(key) else { return nil }
        if let cached = infoCache[code] { return cached }
        guard (try? transact(key, .keyInfo)) != nil else { return nil }
        let type = smcKeyString(reply.readLE(UInt32.self, at: SMCLayout.infoDataType))
        let resolved = SMCKeyInfo(size: Int(reply.readLE(UInt32.self, at: SMCLayout.infoDataSize)),
                                  type: type,
                                  attributes: reply[SMCLayout.infoAttributes])
        infoCache[code] = resolved
        return resolved
    }

    func read(_ key: String) -> SMCReading? {
        guard let info = info(for: key) else { return nil }
        guard (try? transact(key, .readBytes, mutate: { buffer in
            buffer.writeLE(UInt32(info.size), at: SMCLayout.infoDataSize)
            buffer.writeLE(smcKeyCode(info.type) ?? 0, at: SMCLayout.infoDataType)
            buffer[SMCLayout.infoAttributes] = info.attributes
        })) != nil else { return nil }
        return SMCReading(key: key, info: info,
                          bytes: Array(reply[SMCLayout.bytes..<SMCLayout.bytes + min(max(info.size, 1), 32)]))
    }

    func readNumber(_ key: String) -> Double? { read(key)?.number }

    var keyCount: Int {
        guard let reading = read("#KEY") else { return 0 }
        if reading.info.type.hasPrefix("ui8") { return Int(reading.bytes[0]) }
        return Int(reading.number ?? 0)
    }

    func key(at index: Int) -> String? {
        guard (try? transact("IDX0", .keyFromIndex, mutate: { buffer in
            buffer.writeLE(UInt32(truncatingIfNeeded: index), at: SMCLayout.data32)
        })) != nil else { return nil }
        let code = reply.readLE(UInt32.self, at: SMCLayout.key)
        guard code != 0 else { return nil }
        return smcKeyString(code)
    }

    /// Walks the key table without naming keys the caller would discard: on a
    /// 3464-key machine only a few hundred are ever interesting.
    func enumerateKeys(limit: Int = 4096, include: (UInt32) -> Bool = { _ in true }) -> [String] {
        let count = min(keyCount, limit)
        var keys: [String] = []
        for index in 0..<count {
            guard (try? transact("IDX0", .keyFromIndex, mutate: { buffer in
                buffer.writeLE(UInt32(truncatingIfNeeded: index), at: SMCLayout.data32)
            })) != nil else { continue }
            let code = reply.readLE(UInt32.self, at: SMCLayout.key)
            guard code != 0, include(code) else { continue }
            keys.append(smcKeyString(code))
        }
        return keys
    }

    // MARK: writing

    /// Write a scalar, encoding it for the key's declared type.
    /// - Parameter assumeType: override for keys the firmware reports with a stale type.
    func writeNumber(_ key: String, _ value: Double, assumeType: String? = nil) throws {
        guard let reported = info(for: key) else { throw SMCError.keyMissing(key) }
        let info = SMCKeyInfo(size: reported.size, type: assumeType ?? reported.type, attributes: reported.attributes)
        guard let payload = SMC.encode(type: info.type, size: info.size, value: value) else {
            throw SMCError.readOnly(key)
        }
        try transact(key, .writeBytes, mutate: { buffer in
            buffer.writeLE(UInt32(info.size), at: SMCLayout.infoDataSize)
            buffer.writeLE(smcKeyCode(info.type) ?? 0, at: SMCLayout.infoDataType)
            buffer[SMCLayout.infoAttributes] = info.attributes
            for (offset, byte) in payload.enumerated() { buffer[SMCLayout.bytes + offset] = byte }
        })
        infoCache.removeValue(forKey: smcKeyCode(key) ?? 0)
    }

    func isWritable(_ key: String) -> Bool { info(for: key).map { $0.attributes & 0x40 != 0 } ?? false }

    // MARK: value codec

    private static func bigEndian<T: FixedWidthInteger & UnsignedInteger>(
        _ bytes: [UInt8], _ width: Int, as type: T.Type) -> T? {
        guard bytes.count >= width else { return nil }
        var value: T = 0
        for index in 0..<width { value = (value << 8) | T(bytes[index]) }
        return value
    }

    static func decode(type: String, size: Int, bytes: [UInt8]) -> Double? {
        guard size > 0, bytes.count >= size else { return nil }
        switch type {
        case "flt ":
            guard size >= 4 else { return nil }
            let bits = UInt32(bytes[0]) | (UInt32(bytes[1]) << 8) | (UInt32(bytes[2]) << 16) | (UInt32(bytes[3]) << 24)
            return Double(Float(bitPattern: bits))
        case "sp78":
            guard let raw = bigEndian(bytes, 2, as: UInt16.self) else { return nil }
            return Double(Int16(bitPattern: raw)) / 256.0
        case "fpe2":
            guard let raw = bigEndian(bytes, 2, as: UInt16.self) else { return nil }
            return Double(raw) / 4.0
        case "ioft":
            guard let raw = bigEndian(bytes, 8, as: UInt64.self) else { return nil }
            return Double(Int64(bitPattern: raw >> 16)) / 65536.0
        case "ui8 ", "ui8":
            return Double(bytes[0])
        case "ui16": return bigEndian(bytes, 2, as: UInt16.self).map(Double.init)
        case "ui32": return bigEndian(bytes, 4, as: UInt32.self).map(Double.init)
        case "ui64": return bigEndian(bytes, 8, as: UInt64.self).map(Double.init)
        case "si8 ": return Double(Int8(bitPattern: bytes[0]))
        case "si16": return bigEndian(bytes, 2, as: UInt16.self).map { Double(Int16(bitPattern: $0)) }
        case "si32": return bigEndian(bytes, 4, as: UInt32.self).map { Double(Int32(bitPattern: $0)) }
        default:
            if type.hasPrefix("hex") || type.hasPrefix("ch8") { return nil }
            return bigEndian(bytes, min(size, 8), as: UInt64.self).map(Double.init)
        }
    }

    static func encode(type: String, size: Int, value: Double) -> [UInt8]? {
        var out = [UInt8](repeating: 0, count: max(size, 1))
        func be<T: FixedWidthInteger & UnsignedInteger>(_ raw: T, _ width: Int) {
            for index in 0..<width { out[out.count - 1 - index] = UInt8(truncatingIfNeeded: raw >> (8 * index)) }
        }
        switch type {
        case "flt ":
            guard size >= 4 else { return nil }
            let bits = Float(value).bitPattern
            out[0] = UInt8(bits & 0xFF); out[1] = UInt8((bits >> 8) & 0xFF)
            out[2] = UInt8((bits >> 16) & 0xFF); out[3] = UInt8((bits >> 24) & 0xFF)
            return out
        case "sp78":
            guard size >= 2 else { return nil }
            let raw = UInt16(bitPattern: Int16((value * 256).rounded()))
            out[out.count - 2] = UInt8(raw >> 8); out[out.count - 1] = UInt8(raw & 0xFF)
            return out
        case "fpe2":
            guard size >= 2 else { return nil }
            let raw = UInt16(max(0, (value * 4).rounded()))
            out[out.count - 2] = UInt8(raw >> 8); out[out.count - 1] = UInt8(raw & 0xFF)
            return out
        case "ui8 ", "ui8":
            return [UInt8(max(0, min(255, value.rounded())))]
        case "ui16": be(UInt16(max(0, value.rounded())), 2); return out
        case "ui32": be(UInt32(max(0, value.rounded())), 4); return out
        default: return nil
        }
    }
}

private extension Array where Element == UInt8 {
    mutating func reset() {
        for index in indices { self[index] = 0 }
    }

    func readBE<T: FixedWidthInteger>(_ type: T.Type, at offset: Int) -> T {
        var value: T = 0
        for index in 0..<MemoryLayout<T>.size { value = (value << 8) | T(self[offset + index]) }
        return value
    }

    mutating func writeBE<T: FixedWidthInteger>(_ value: T, at offset: Int) {
        let width = MemoryLayout<T>.size
        for index in 0..<width { self[offset + index] = UInt8(truncatingIfNeeded: value >> (8 * (width - 1 - index))) }
    }

    func readLE<T: FixedWidthInteger>(_ type: T.Type, at offset: Int) -> T {
        var value: T = 0
        for index in stride(from: MemoryLayout<T>.size - 1, through: 0, by: -1) {
            value = (value << 8) | T(self[offset + index])
        }
        return value
    }

    mutating func writeLE<T: FixedWidthInteger>(_ value: T, at offset: Int) {
        let width = MemoryLayout<T>.size
        for index in 0..<width { self[offset + index] = UInt8(truncatingIfNeeded: value >> (8 * index)) }
    }
}
