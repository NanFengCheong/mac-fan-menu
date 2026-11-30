import Foundation
import IOKit

func keyCode(_ key: String) -> UInt32 {
    let b = Array(key.utf8)
    return (UInt32(b[0]) << 24) | (UInt32(b[1]) << 16) | (UInt32(b[2]) << 8) | UInt32(b[3])
}

guard let matching = IOServiceMatching("AppleSMCKeysEndpoint") else { exit(2) }
var iterator: io_iterator_t = 0
guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else { exit(3) }
let service = IOIteratorNext(iterator)
guard service != 0 else { exit(4) }

var conn: io_connect_t = 0
guard IOServiceOpen(service, mach_task_self_, 0, &conn) == KERN_SUCCESS else { exit(5) }
print("opened conn, testing (size, command, methodIndex) for key FNum")

for size in [80, 84, 88, 96] {
    for command: UInt8 in [5, 8, 9, 10, 11, 12] {
        var line = "size=\(size) cmd=\(command): "
        for methodIndex: UInt32 in 0..<14 {
            var input = [UInt8](repeating: 0, count: size)
            let code = keyCode("FNum")
            input[0] = UInt8(code >> 24); input[1] = UInt8((code >> 16) & 0xFF)
            input[2] = UInt8((code >> 8) & 0xFF); input[3] = UInt8(code & 0xFF)
            input[42] = command
            var output = [UInt8](repeating: 0, count: size)
            var outSize = size
            let ret = input.withUnsafeBytes { inPtr in
                output.withUnsafeMutableBytes { outPtr in
                    IOConnectCallStructMethod(conn, methodIndex, inPtr.baseAddress, size, outPtr.baseAddress, &outSize)
                }
            }
            if ret != KERN_SUCCESS {
                line += "- "
                continue
            }
            let status = outSize > 40 ? output[40] : 0xFF
            let nonzero = output.dropFirst(44).contains { $0 != 0 } || output[28..<36].contains { $0 != 0 }
            line += (status == 0 ? "OK" : "\(String(status, radix: 16))") + (nonzero ? "*" : " ")
        }
        print(line)
    }
}
IOServiceClose(conn)
