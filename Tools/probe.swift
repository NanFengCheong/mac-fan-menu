import Foundation
import IOKit

func keyBytes(_ key: String) -> UInt32 {
    let b = Array(key.utf8)
    return (UInt32(b[0]) << 24) | (UInt32(b[1]) << 16) | (UInt32(b[2]) << 8) | UInt32(b[3])
}

func query(_ conn: io_connect_t, _ key: String, _ command: UInt8) -> String {
    var input = [UInt8](repeating: 0, count: 80)
    let code = keyBytes(key)
    input[0] = UInt8(code >> 24); input[1] = UInt8((code >> 16) & 0xFF)
    input[2] = UInt8((code >> 8) & 0xFF); input[3] = UInt8(code & 0xFF)
    input[42] = command
    var output = [UInt8](repeating: 0, count: 80)
    var size = 80
    let ret = input.withUnsafeBytes { inPtr in
        output.withUnsafeMutableBytes { outPtr in
            IOConnectCallStructMethod(conn, 2, inPtr.baseAddress, 80, outPtr.baseAddress, &size)
        }
    }
    if ret != KERN_SUCCESS { return "call ret 0x" + String(UInt32(bitPattern: ret), radix: 16) }
    let status = output[40]
    let dataSize = (UInt32(output[28]) << 24) | (UInt32(output[29]) << 16) | (UInt32(output[30]) << 8) | UInt32(output[31])
    var type = ""
    for offset in 32..<36 { type.append(Character(UnicodeScalar(output[offset]))) }
    return "status 0x" + String(status, radix: 16) + " size=" + String(dataSize) + " type=" + type
        + " bytes=" + output[48..<56].map { String(format: "%02x", $0) }.joined(separator: "")
}

func stringProperty(_ service: io_service_t, _ name: String) -> String? {
    guard let property = IORegistryEntryCreateCFProperty(service, name as CFString, kCFAllocatorDefault, 0) else { return nil }
    return property.takeRetainedValue() as? String
}

func describe(_ service: io_service_t) -> String {
    var nameBuffer = [UInt8](repeating: 0, count: 128)
    IORegistryEntryGetName(service, &nameBuffer)
    let name = String(cString: nameBuffer)
    let role = stringProperty(service, "role") ?? "-"
    let matched = stringProperty(service, "IONameMatched") ?? "-"
    return "\(name) role=\(role) matched=\(matched)"
}

for className in ["AppleSMCKeysEndpoint", "AppleSMC", "AppleSMCClient"] {
    guard let matching = IOServiceMatching(className) else { continue }
    var iterator: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
        print("\(className): no iterator")
        continue
    }
    var service = IOIteratorNext(iterator)
    print("== \(className) ==")
    while service != 0 {
        print("  \(describe(service))")
        for type: UInt32 in [0, 1, 2, 3, 4] {
            var conn: io_connect_t = 0
            let openResult = IOServiceOpen(service, mach_task_self_, type, &conn)
            if openResult != KERN_SUCCESS {
                if type == 0 { print("    open type0 failed 0x" + String(UInt32(bitPattern: openResult), radix: 16)) }
                continue
            }
            let result = query(conn, "#KEY", 9)
            print("    open type\(type): #KEY info -> \(result)")
            IOServiceClose(conn)
        }
        IOObjectRelease(service)
        service = IOIteratorNext(iterator)
    }
    IOObjectRelease(iterator)
}
