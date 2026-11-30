import Foundation
import IOKit
import IOKit.hid

// Private HID event-system API: the channel thermalmonitord and menu bar sensor
// apps use on Apple Silicon, reachable without root.
typealias ClientCreate = @convention(c) (CFAllocator?) -> UnsafeRawPointer?
typealias ClientCopyServices = @convention(c) (UnsafeRawPointer?) -> Unmanaged<CFArray>?
typealias ServiceCopyProperty = @convention(c) (UnsafeRawPointer?, CFString) -> Unmanaged<CFTypeRef>?
typealias ServiceCopyEvent = @convention(c) (UnsafeRawPointer?, Int32, UInt32, Int64) -> Unmanaged<CFTypeRef>?
typealias EventGetFloatValue = @convention(c) (UnsafeRawPointer?, Int32) -> Double

func symbol<T>(_ name: String, _ type: T.Type) -> T? {
    guard let address = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) else { return nil }
    return unsafeBitCast(address, to: T.self)
}

guard let create = symbol("IOHIDEventSystemClientCreate", ClientCreate.self),
      let copyServices = symbol("IOHIDEventSystemClientCopyServices", ClientCopyServices.self),
      let copyProperty = symbol("IOHIDServiceClientCopyProperty", ServiceCopyProperty.self),
      let copyEvent = symbol("IOHIDServiceClientCopyEvent", ServiceCopyEvent.self),
      let floatValue = symbol("IOHIDEventGetFloatValue", EventGetFloatValue.self)
else {
    print("private HID symbols unavailable")
    exit(1)
}

let client = create(nil)
guard let services = copyServices(client)?.takeUnretainedValue() as? [NSObject] else {
    print("no HID services")
    exit(1)
}
print("HID services: \(CFArrayGetCount(services as CFArray))")

var hits: [(String, Int32, Int32, Double)] = []
let count = CFArrayGetCount(services as CFArray)
for index in 0..<count {
    guard let service = unsafeBitCast(CFArrayGetValueAtIndex(services as CFArray, index), to: UnsafeRawPointer?.self) else { continue }
    let product = (copyProperty(service, "Product" as CFString)?.takeUnretainedValue() as? String) ?? "?"
    let matched = (copyProperty(service, "MatchedService" as CFString)?.takeUnretainedValue() as? Bool) ?? false
    let primary = (copyProperty(service, "PrimaryUsagePage" as CFString)?.takeUnretainedValue() as? NSNumber)?.intValue ?? -1
    let usage = (copyProperty(service, "PrimaryUsage" as CFString)?.takeUnretainedValue() as? NSNumber)?.intValue ?? -1
    let interesting = product.contains("PMU t") || product.contains("temp") || product.contains("Temp")
        || product.contains("NAND") || usage == 130 || primary == 0xff
    guard interesting else { continue }
    for eventType: Int32 in 0..<32 {
        for field: Int32 in 0..<4 {
            guard let eventRef = copyEvent(service, eventType, 0, 0) else { continue }
            let event = unsafeBitCast(eventRef.takeUnretainedValue(), to: UnsafeRawPointer?.self)
            let value = floatValue(event, (eventType << 16) + field)
            if value.isFinite, value != 0, abs(value) < 5000 {
                hits.append((product, eventType, field, value))
            }
        }
    }
}

print("readings: \(hits.count)")
for hit in hits {
    print(String(format: "  %@  type=%d field=%d  value=%.3f", hit.0, hit.1, hit.2, hit.3))
}
