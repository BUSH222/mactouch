// probe.swift — list HID interfaces of Apple BT devices, try opening them, report permissions
import Foundation
import IOKit
import IOKit.hid

let targetVID: Int = 0x004C
let targetPIDs: Set<Int> = [0x0265, 0x0266, 0x0267]

func prop(_ d: IOHIDDevice, _ k: String) -> Any? {
    return IOHIDDeviceGetProperty(d, k as CFString)
}

let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
let matches: [[String: Any]] = targetPIDs.map { [kIOHIDVendorIDKey: targetVID, kIOHIDProductIDKey: $0] }
IOHIDManagerSetDeviceMatchingMultiple(mgr, matches as CFArray)
IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone))

guard let devs = IOHIDManagerCopyDevices(mgr) as? Set<IOHIDDevice> else {
    print("no devices copy"); exit(1)
}
print("device count: \(devs.count)")
for d in devs.sorted(by: { (IOHIDDeviceGetService($0).hashValue) < (IOHIDDeviceGetService($1).hashValue) }) {
    let vp = prop(d, kIOHIDPrimaryUsagePageKey) as? Int ?? -1
    let u = prop(d, kIOHIDPrimaryUsageKey) as? Int ?? -1
    let prod = prop(d, kIOHIDProductKey) as? String ?? "?"
    let trans = prop(d, kIOHIDTransportKey) as? String ?? "?"
    let maxIn = prop(d, kIOHIDMaxInputReportSizeKey) as? Int ?? -1
    let maxOut = prop(d, kIOHIDMaxOutputReportSizeKey) as? Int ?? -1
    let regID = IOHIDDeviceGetService(d)
    var entryID: UInt64 = 0
    IORegistryEntryGetRegistryEntryID(regID, &entryID)
    let descData = prop(d, kIOHIDReportDescriptorKey) as? Data
    let descHex = descData.map { $0.prefix(120).map { String(format: "%02x", $0) }.joined() } ?? "-"
    let descLen = descData?.count ?? 0
    print("iface reg=0x\(String(entryID, radix: 16)) page=0x\(String(vp, radix: 16)) usage=0x\(String(u, radix: 16)) product=\(prod) transport=\(trans) maxIn=\(maxIn) maxOut=\(maxOut) descLen=\(descLen)\n  desc=\(descHex)")
    let r = IOHIDDeviceOpen(d, IOOptionBits(kIOHIDOptionsTypeNone))
    print("  open(none) -> \(r) name=\(String(cString: mach_error_string(r)))")
    if r == kIOReturnSuccess { IOHIDDeviceClose(d, IOOptionBits(kIOHIDOptionsTypeNone)) }
}
