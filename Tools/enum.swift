import Foundation
import IOKit

func keyCode(_ key: String) -> UInt32 {
    let b = Array(key.utf8)
    guard b.count == 4 else { return 0 }
    return (UInt32(b[0]) << 24) | (UInt32(b[1]) << 16) | (UInt32(b[2]) << 8) | UInt32(b[3])
}

func keyString(_ code: UInt32) -> String {
    String(decoding: [UInt8(code >> 24), UInt8((code >> 16) & 0xFF), UInt8((code >> 8) & 0xFF), UInt8(code & 0xFF)],
           as: UTF8.self)
}

guard let matching = IOServiceMatching("AppleSMCKeysEndpoint") else { exit(2) }
var iterator: io_iterator_t = 0
guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else { exit(2) }
let service = IOIteratorNext(iterator)
var conn: io_connect_t = 0
guard IOServiceOpen(service, mach_task_self_, 0, &conn) == KERN_SUCCESS else { exit(3) }

func call(key: UInt32, command: UInt8, data32: UInt32 = 0, info: (UInt32, UInt32, UInt8)? = nil)
    -> (status: UInt8, buffer: [UInt8]) {
    var input = [UInt8](repeating: 0, count: 80)
    input.writeBE32(key, at: 0)
    input[42] = command
    input.writeBE32(data32, at: 44)
    if let info {
        input.writeBE32(info.0, at: 28)
        input.writeBE32(info.1, at: 32)
        input[36] = info.2
    }
    var output = [UInt8](repeating: 0, count: 80)
    var size = 80
    let ret = input.withUnsafeBytes { inPtr in
        output.withUnsafeMutableBytes { outPtr in
            IOConnectCallStructMethod(conn, 2, inPtr.baseAddress, 80, outPtr.baseAddress, &size)
        }
    }
    return (ret == KERN_SUCCESS ? output[40] : 0xFE, output)
}

var keys: [String] = []
var failures = 0
var index: UInt32 = 0
while index < 4096, failures < 8 {
    let result = call(key: 0, command: 8, data32: index)
    if result.status == 0 {
        let code = result.buffer.readBE32(at: 0)
        let name = keyString(code)
        if !keys.contains(name) { keys.append(name) } else { failures += 1 }
    } else {
        failures += 1
    }
    index += 1
}
print("enumerated \(keys.count) keys by index scan")
print(keys.prefix(80).joined(separator: " "))

print("--- sample reads ---")
for name in keys.prefix(40) {
    let infoResult = call(key: keyCode(name), command: 9)
    let dataSize = infoResult.buffer.readBE32(at: 28)
    let dataType = infoResult.buffer.readBE32(at: 32)
    let attributes = infoResult.buffer[36]
    let type = infoResult.buffer[32..<36].map { Character(UnicodeScalar($0)) }.map(String.init).joined()
    let readResult = call(key: keyCode(name), command: 5,
                          info: (dataSize, dataType, attributes))
    let payload = readResult.buffer[48..<48 + Int(max(1, min(dataSize, 32)))].map { String(format: "%02x", $0) }
        .joined(separator: "")
    print(String(format: "%@  st=%02x type=%@ size=%u attrs=%02x bytes=%@", name, infoResult.status, type,
                 dataSize, attributes, payload))
}

extension Array where Element == UInt8 {
    func readBE32(at offset: Int) -> UInt32 {
        (UInt32(self[offset]) << 24) | (UInt32(self[offset + 1]) << 16) | (UInt32(self[offset + 2]) << 8) | UInt32(self[offset + 3])
    }
    mutating func writeBE32(_ value: UInt32, at offset: Int) {
        self[offset] = UInt8(value >> 24); self[offset + 1] = UInt8((value >> 16) & 0xFF)
        self[offset + 2] = UInt8((value >> 8) & 0xFF); self[offset + 3] = UInt8(value & 0xFF)
    }
}
