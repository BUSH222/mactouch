// capture.swift — mactouch capture tool (step 1 of the Mac→Windows Magic Trackpad bridge)
//
// Records, on one monotonic timeline (ns since boot, CLOCK_UPTIME_RAW == CGEvent timestamps):
//   src "hid"   raw HID input reports from every matched interface (trackpad, keyboard, vendor collections)
//   src "mt"    MultitouchSupport.framework contact frames (decoded finger data macOS itself works from)
//   src "ev"    CGEventTap ground truth: clicks, drags, scroll wheel events with phase/momentumPhase/precise deltas
//   src "mark"  keyboard key-down marks (press any key to drop a labelled bookmark into the stream)
//   src "note"  annotations typed on stdin ("note <text>") or produced by --guide
//
// Output: JSON Lines, one record per line, keys sorted.
//
// Build:  swiftc -O capture.swift -o mactouch-capture
// Usage:  ./mactouch-capture --out session.jsonl [--duration S] [--label TEXT] [--no-mt] [--no-ev] [--no-kbd] [--guide] [--list]

import Foundation
import IOKit
import IOKit.hid
import CoreGraphics
import Darwin

let TOOL_VERSION = "1.0.0"

// ─────────────────────────────── timing ───────────────────────────────
@inline(__always) func uptimeNs() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
@inline(__always) func realtimeNs() -> UInt64 { clock_gettime_nsec_np(CLOCK_REALTIME) }

// ─────────────────────────────── recorder ───────────────────────────────
final class Recorder {
    private let fh: FileHandle
    private let lock = NSLock()
    let t0: UInt64
    let w0: UInt64
    private(set) var counts: [String: Int] = [:]

    init(path: String) throws {
        FileManager.default.createFile(atPath: path, contents: nil)
        guard let h = FileHandle(forWritingAtPath: path) else {
            throw NSError(domain: "mactouch", code: 1, userInfo: [NSLocalizedDescriptionKey: "cannot open \(path)"])
        }
        fh = h
        t0 = uptimeNs()
        w0 = realtimeNs()
    }

    func emit(_ src: String, _ body: [String: Any] = [:], t: UInt64? = nil, w: UInt64? = nil) {
        var d: [String: Any] = body
        d["t"] = Int(t ?? uptimeNs())
        d["w"] = Int(w ?? realtimeNs())
        d["src"] = src
        lock.lock()
        counts[src, default: 0] += 1
        if let data = try? JSONSerialization.data(withJSONObject: d, options: [.sortedKeys]) {
            var line = data
            line.append(0x0A)
            fh.write(line)
        }
        lock.unlock()
    }

    func close() {
        lock.lock(); try? fh.synchronize(); try? fh.close(); lock.unlock()
    }
}

// global so C callbacks (CGEventTap, MultitouchSupport) can reach it without captures
var gRec: Recorder!

// ─────────────────────────────── hex helpers ───────────────────────────────
@inline(__always) func hexString(_ p: UnsafePointer<UInt8>, _ n: Int) -> String {
    var s = String()
    s.reserveCapacity(n * 2)
    let digits: [UInt8] = Array("0123456789abcdef".utf8)
    for i in 0..<n {
        s.append(Character(UnicodeScalar(digits[Int(p[i] >> 4)])))
        s.append(Character(UnicodeScalar(digits[Int(p[i] & 0x0F)])))
    }
    return s
}
@inline(__always) func hexString(_ d: Data) -> String {
    return d.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> String in
        guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return "" }
        return hexString(base, d.count)
    }
}

// ─────────────────────────────── HID capture ───────────────────────────────
struct IfaceInfo {
    let reg: UInt64
    let page: Int
    let usage: Int
    let product: String
    let transport: String
    let isKeyboard: Bool
    let key: String
}

final class HIDCapture {
    let mgr: IOHIDManager
    var ifaces: [UInt64: IfaceInfo] = [:]
    var kbdPrev: [UInt64: [UInt8]] = [:]
    let kbdEnabled: Bool

    init(pids: [Int], kbdEnabled: Bool) {
        self.kbdEnabled = kbdEnabled
        mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        var matches: [[String: Any]] = pids.map { [kIOHIDVendorIDKey: 0x004C, kIOHIDProductIDKey: $0, kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop, kIOHIDDeviceUsageKey: kHIDUsage_GD_Mouse] }
        // match by VID/PID only — a single dict per PID; the DeviceUsage keys above are only examples, drop them
        matches = pids.map { [kIOHIDVendorIDKey: 0x004C, kIOHIDProductIDKey: $0] }
        if kbdEnabled {
            matches.append([kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop, kIOHIDDeviceUsageKey: kHIDUsage_GD_Keyboard])
        }
        IOHIDManagerSetDeviceMatchingMultiple(mgr, matches as CFArray)
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(mgr, { context, _, _, device in
            guard let context = context else { return }
            Unmanaged<HIDCapture>.fromOpaque(context).takeUnretainedValue().didMatch(device)
        }, ctx)
        IOHIDManagerRegisterDeviceRemovalCallback(mgr, { context, _, _, device in
            guard let context = context else { return }
            Unmanaged<HIDCapture>.fromOpaque(context).takeUnretainedValue().didRemove(device)
        }, ctx)
        IOHIDManagerRegisterInputReportCallback(mgr, { context, _, sender, type, rid, report, length in
            guard let context = context else { return }
            Unmanaged<HIDCapture>.fromOpaque(context).takeUnretainedValue().onReport(sender: sender, type: type, rid: rid, report: report, length: length)
        }, ctx)
    }

    func start() {
        let r = IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
        gRec.emit("meta", ["event": "hid_manager_open", "result": Int(r)])
        IOHIDManagerScheduleWithRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
    }

    private func prop(_ d: IOHIDDevice, _ k: String) -> Any? { IOHIDDeviceGetProperty(d, k as CFString) }

    private func regID(_ d: IOHIDDevice) -> UInt64 {
        let svc = IOHIDDeviceGetService(d)
        var eid: UInt64 = 0
        IORegistryEntryGetRegistryEntryID(svc, &eid)
        return eid
    }

    func describe(_ device: IOHIDDevice) -> IfaceInfo {
        let page = prop(device, kIOHIDPrimaryUsagePageKey) as? Int ?? -1
        let usage = prop(device, kIOHIDPrimaryUsageKey) as? Int ?? -1
        let product = prop(device, kIOHIDProductKey) as? String ?? "?"
        let transport = prop(device, kIOHIDTransportKey) as? String ?? "?"
        let reg = regID(device)
        let isKbd = (page == kHIDPage_GenericDesktop && usage == kHIDUsage_GD_Keyboard)
        return IfaceInfo(reg: reg, page: page, usage: usage, product: product, transport: transport, isKeyboard: isKbd, key: "\(page)/\(usage)")
    }

    func didMatch(_ device: IOHIDDevice) {
        let info = describe(device)
        ifaces[info.reg] = info
        let r = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
        let maxIn = prop(device, kIOHIDMaxInputReportSizeKey) as? Int ?? -1
        var descLen = 0
        if let d = prop(device, kIOHIDReportDescriptorKey) as? Data { descLen = d.count }
        gRec.emit("iface", ["reg": Int(info.reg), "pg": info.page, "us": info.usage, "product": info.product,
                            "transport": info.transport, "isKeyboard": info.isKeyboard, "open": Int(r), "maxIn": maxIn, "descLen": descLen])
        if r != kIOReturnSuccess && !quiet {
            FileHandle.standardError.write("warn: open \(info.product) \(info.key) -> \(r)\n".data(using: .utf8)!)
        }
    }

    func didRemove(_ device: IOHIDDevice) {
        let info = describe(device)
        ifaces.removeValue(forKey: info.reg)
        kbdPrev.removeValue(forKey: info.reg)
        gRec.emit("iface_removed", ["reg": Int(info.reg), "pg": info.page, "us": info.usage])
    }

    func onReport(sender: UnsafeMutableRawPointer?, type: IOHIDReportType, rid: UInt32, report: UnsafeMutablePointer<UInt8>, length: Int) {
        guard let sender = sender else { return }
        let dev = Unmanaged<IOHIDDevice>.fromOpaque(sender).takeUnretainedValue()
        let key = regID(dev)
        let info = ifaces[key]
        let hex = hexString(report, length)
        if info?.isKeyboard == true && kbdEnabled {
            // keyboard: parse boot-protocol style report for key-down marks
            var keys: [UInt8] = []
            if length >= 8 && report[0] == 0x01 {
                for i in 2..<min(length, 8) { keys.append(report[i]) }
            }
            let prev = kbdPrev[key] ?? []
            kbdPrev[key] = keys
            for k in keys where k != 0 && !prev.contains(k) {
                gRec.emit("mark", ["k": "key", "usage": Int(k), "mods": length > 1 ? Int(report[1]) : 0, "hex": hex, "reg": Int(key)])
            }
            return
        }
        gRec.emit("hid", ["reg": Int(key), "iface": info?.key ?? "?", "rid": Int(rid), "n": length, "hex": hex])
    }
}

// ─────────────────────────────── MultitouchSupport ───────────────────────────────
// MTTouch (96 bytes): +0 i32 frame, +4 i32 pad, +8 f64 timestamp, +16 i32 pathIndex, +20 i32 state,
// +24 i32 fingerID, +28 i32 handID, +32 f32 normX, +36 f32 normY, +40 f32 velX, +44 f32 velY,
// +48 f32 zTotal(size), +52 i32 pad, +56 f32 angle, +60 f32 major, +64 f32 minor,
// +68 f32 absX(mm), +72 f32 absY(mm), +76 f32 absVelX, +80 f32 absVelY, +84 i32, +88 i32, +92 f32 zDensity
typealias MTFrameCb = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Void

final class MTCapture {
    var devs: [OpaquePointer] = []
    var running = false

    func start() -> Bool {
        let path = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
        guard let h = dlopen(path, RTLD_NOW) else {
            gRec.emit("meta", ["event": "mt_unavailable", "err": String(cString: dlerror())])
            return false
        }
        typealias CreateListFn = @convention(c) () -> CFArray?
        typealias RegFn = @convention(c) (OpaquePointer, MTFrameCb?) -> Void
        typealias StartFn = @convention(c) (OpaquePointer, Int32) -> Int32
        typealias GetIntFn = @convention(c) (OpaquePointer, UnsafeMutablePointer<Int32>) -> Int32
        guard let sCreate = dlsym(h, "MTDeviceCreateList"),
              let sReg = dlsym(h, "MTRegisterContactFrameCallback"),
              let sStart = dlsym(h, "MTDeviceStart") else {
            gRec.emit("meta", ["event": "mt_symbols_missing"])
            return false
        }
        let createList: CreateListFn = unsafeBitCast(sCreate, to: CreateListFn.self)
        let reg: RegFn = unsafeBitCast(sReg, to: RegFn.self)
        let start: StartFn = unsafeBitCast(sStart, to: StartFn.self)
        let getDevID: GetIntFn? = dlsym(h, "MTDeviceGetDeviceID").map { unsafeBitCast($0, to: GetIntFn.self) }
        let getFamily: GetIntFn? = dlsym(h, "MTDeviceGetFamilyID").map { unsafeBitCast($0, to: GetIntFn.self) }
        guard let list = createList() else { return false }
        let n = CFArrayGetCount(list)
        for i in 0..<n {
            guard let p = CFArrayGetValueAtIndex(list, i) else { continue }
            let dev = OpaquePointer(p)
            devs.append(dev)
            var did: Int32 = 0; var fam: Int32 = 0
            _ = getDevID?(dev, &did)
            _ = getFamily?(dev, &fam)
            gRec.emit("meta", ["event": "mt_device", "index": i, "id": Int(did), "family": Int(fam)])
            reg(dev, mtFrameCallback)
            let r = start(dev, 0)
            gRec.emit("meta", ["event": "mt_device_start", "index": i, "result": Int(r)])
        }
        running = true
        return !devs.isEmpty
    }
}

let mtFrameCallback: MTFrameCb = { _, touchPtr, nFingers, timestamp, frame in
    guard let rec = gRec else { return }
    var fingers: [[String: Any]] = []
    let n = Int(nFingers)
    if let base = touchPtr, n > 0 {
        for i in 0..<min(n, 32) {
            let b = base.advanced(by: i * 96)
            func f32(_ off: Int) -> Double { Double(b.loadUnaligned(fromByteOffset: off, as: Float.self)) }
            let fr = b.loadUnaligned(fromByteOffset: 0, as: Int32.self)
            let pathIndex = b.loadUnaligned(fromByteOffset: 16, as: Int32.self)
            let state = b.loadUnaligned(fromByteOffset: 20, as: Int32.self)
            let fingerID = b.loadUnaligned(fromByteOffset: 24, as: Int32.self)
            let handID = b.loadUnaligned(fromByteOffset: 28, as: Int32.self)
            fingers.append([
                "fr": Int(fr), "p": Int(pathIndex), "st": Int(state), "fid": Int(fingerID), "hand": Int(handID),
                "x": f32(32), "y": f32(36), "vx": f32(40), "vy": f32(44), "size": f32(48),
                "ang": f32(56), "maj": f32(60), "min": f32(64),
                "ax": f32(68), "ay": f32(72), "avx": f32(76), "avy": f32(80), "z": f32(92)
            ])
        }
    }
    rec.emit("mt", ["frame": Int(frame), "n": n, "ts": timestamp, "fingers": fingers], t: uptimeNs())
    return
}

// ─────────────────────────────── CGEventTap ground truth ───────────────────────────────
let evTypeNames: [Int: String] = [
    1: "ldown", 2: "lup", 3: "rdown", 4: "rup", 5: "move", 6: "ldrag", 7: "rdrag",
    8: "menter", 9: "mexit", 10: "kdown", 11: "kup", 12: "flags", 22: "scroll",
    23: "tptr", 24: "tprox", 25: "odown", 26: "oup", 27: "odrag", 18: "rotate",
    29: "gesture", 30: "magnify", 31: "swipe", 32: "gesture32"
]

var dbgEvents = 0
let evCallback: CGEventTapCallBack = { _, type, event, _ in
    if ProcessInfo.processInfo.environment["MACHTOUCH_DEBUG"] != nil {
        dbgEvents += 1
        if dbgEvents < 8 { FileHandle.standardError.write("evcb type=\(type.rawValue) t=\(uptimeNs())\n".data(using: .utf8)!) }
    }
    guard let rec = gRec else { return Unmanaged.passUnretained(event) }
    let raw = Int(type.rawValue)
    if raw == 0xFFFFFFFE || raw == 0xFFFFFFFF {
        rec.emit("meta", ["event": "ev_tap_disabled", "raw": raw])
        if let tp = gEvCap?.tap { CGEvent.tapEnable(tap: tp, enable: true) }
        return Unmanaged.passUnretained(event)
    }
    let ts = event.timestamp
    var d: [String: Any] = ["type": evTypeNames[raw] ?? "t\(raw)", "raw": raw, "ts": Int(ts)]
    switch type {
    case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp,
         .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
        let loc = event.location
        d["x"] = Double(loc.x); d["y"] = Double(loc.y)
        d["btn"] = Int(event.getIntegerValueField(.mouseEventButtonNumber))
        d["click"] = Int(event.getIntegerValueField(.mouseEventClickState))
        d["dx"] = Int(event.getIntegerValueField(.mouseEventDeltaX))
        d["dy"] = Int(event.getIntegerValueField(.mouseEventDeltaY))
        d["flags"] = Int(event.flags.rawValue)
        rec.emit("ev", d, t: UInt64(ts))
    case .scrollWheel:
        let loc = event.location
        d["x"] = Double(loc.x); d["y"] = Double(loc.y)
        d["flags"] = Int(event.flags.rawValue)
        d["dAxis1"] = Int(event.getIntegerValueField(.scrollWheelEventDeltaAxis1))
        d["dAxis2"] = Int(event.getIntegerValueField(.scrollWheelEventDeltaAxis2))
        d["ptAxis1"] = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1)
        d["ptAxis2"] = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2)
        d["fixAxis1"] = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1)
        d["fixAxis2"] = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2)
        d["cont"] = Int(event.getIntegerValueField(.scrollWheelEventIsContinuous))
        d["phase"] = Int(event.getIntegerValueField(.scrollWheelEventScrollPhase))
        d["mom"] = Int(event.getIntegerValueField(.scrollWheelEventMomentumPhase))
        d["instant"] = Int(event.getIntegerValueField(.scrollWheelEventInstantMouser))
        d["count"] = Int(event.getIntegerValueField(.scrollWheelEventScrollCount))
        rec.emit("ev", d, t: UInt64(ts))
    default:
        d["flags"] = Int(event.flags.rawValue)
        d["x"] = Double(event.location.x); d["y"] = Double(event.location.y)
        rec.emit("ev", d, t: UInt64(ts))
    }
    return Unmanaged.passUnretained(event)
}

final class EVCapture {
    var tap: CFMachPort?
    func start() -> Bool {
        var types: [CGEventType] = [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp,
                                    .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel,
                                    .tabletPointer, .tabletProximity, .flagsChanged]
        // undocumented gesture event types (no Swift enum cases): rotate 18, gesture 29, magnify 30, swipe 31, 32
        for raw: UInt32 in [18, 29, 30, 31, 32] { if let t = CGEventType(rawValue: raw) { types.append(t) } }
        var mask: CGEventMask = 0
        for t in types { mask |= (CGEventMask(1) << CGEventMask(t.rawValue)) }
        guard let tp = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                         eventsOfInterest: mask, callback: evCallback, userInfo: nil) else {
            gRec.emit("meta", ["event": "ev_tap_failed", "listen_access": CGPreflightListenEventAccess()])
            return false
        }
        tap = tp
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tp, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: tp, enable: true)
        gRec.emit("meta", ["event": "ev_tap_started"])
        return true
    }
}

// ─────────────────────────────── guided session script ───────────────────────────────
struct GuideStep { let id: String; let reps: Int; let text: String }
var gEvCap: EVCapture?
let guideSteps: [GuideStep] = [
    GuideStep(id: "idle", reps: 1, text: "Do NOTHING (hands off) for 4 seconds."),
    GuideStep(id: "move1", reps: 1, text: "ONE finger: slide slowly in a big circle on the pad for ~4 s, then lift."),
    GuideStep(id: "move1_fast", reps: 3, text: "ONE finger: fast swipe left-right across the pad (lift between swipes)."),
    GuideStep(id: "tap1", reps: 5, text: "ONE-finger TAP: quick light touch, no physical click. Pause ~1 s between taps."),
    GuideStep(id: "click1", reps: 3, text: "ONE-finger PHYSICAL CLICK: press down until you hear/feel the click, release. Pause ~1 s."),
    GuideStep(id: "click1_drag", reps: 2, text: "ONE finger: press down (physical click), keep holding, drag ~4 cm, release."),
    GuideStep(id: "drag1_tap", reps: 2, text: "ONE finger LEFT-DRAG, tap style: light touch, hold still ~0.5 s, then drag ~4 cm without a physical click, lift."),
    GuideStep(id: "tap2", reps: 5, text: "TWO-finger TAP: light two-finger touch, lift together. Pause ~1 s."),
    GuideStep(id: "click2", reps: 3, text: "TWO-finger PHYSICAL CLICK: two fingers resting, press until click, release."),
    GuideStep(id: "drag2_right", reps: 3, text: "TWO-finger RIGHT-DRAG, tap style: two light fingers down, pause ~0.2 s, drag ~4 cm, lift (no physical click)."),
    GuideStep(id: "click2_drag_right", reps: 2, text: "TWO-finger RIGHT-DRAG, click style: two fingers down, physical click, keep pressed, drag ~4 cm, release."),
    GuideStep(id: "scroll2_slow", reps: 3, text: "TWO fingers: slide slowly up then down ~3 cm each way, pause between."),
    GuideStep(id: "scroll2_flick", reps: 3, text: "TWO fingers: quick flick up, take hands off and let the momentum finish, repeat."),
    GuideStep(id: "scroll2_horiz", reps: 2, text: "TWO fingers: slow horizontal swipe left then right ~3 cm each way."),
    GuideStep(id: "scroll1", reps: 2, text: "ONE finger: slide up/down ~2 cm slowly (expected: pointer moves, no scroll)."),
    GuideStep(id: "done", reps: 1, text: "Done. Press Enter to finish.")
]

// ── ambiguous-behaviour session (2026-12-17): gestures whose macOS behaviour the gathered data
//    could not settle. Each step isolates ONE question; the CGEvent stream gives the real cursor
//    position at the same time, so "what does macOS actually do" can be read off the capture.
let guideAmbigSteps: [GuideStep] = [
    GuideStep(id: "a01_one_then_new_moves_new", reps: 3, text: "ONE finger down, slide ~2 cm. KEEP it down. Lay a SECOND finger elsewhere, then move ONLY the NEW (second) finger ~2 cm. Lift both."),
    GuideStep(id: "a02_one_then_new_moves_old", reps: 3, text: "ONE finger down, slide ~2 cm. KEEP it down. Lay a SECOND finger elsewhere. Move ONLY the OLD (first) finger ~2 cm. Lift both."),
    GuideStep(id: "a03_one_then_new_move_both", reps: 3, text: "ONE finger down, slide ~2 cm. Keep it down. Lay a SECOND finger elsewhere, then slide BOTH fingers up ~2.5 cm in parallel. Lift both."),
    GuideStep(id: "a04_one_then_new_still", reps: 2, text: "ONE finger down, slide ~2 cm. Keep it down. Lay a SECOND finger nearby and hold BOTH still ~1 s. Lift both."),
    GuideStep(id: "a05_drag1_then_new_moves_new", reps: 3, text: "ONE finger PHYSICAL CLICK and hold (dragging). Slide ~1 cm. Lay a SECOND finger elsewhere, move ONLY the NEW finger ~2 cm. Release the click, lift both."),
    GuideStep(id: "a06_drag1_then_new_moves_old", reps: 3, text: "ONE finger PHYSICAL CLICK and hold (dragging). Slide ~1 cm. Lay a SECOND finger elsewhere, move ONLY the OLD finger ~2 cm. Release the click, lift both."),
    GuideStep(id: "a07_drag1_then_new_move_both", reps: 2, text: "ONE finger PHYSICAL CLICK and hold. Slide ~1 cm. Lay a SECOND finger, slide BOTH fingers up ~2 cm. Release the click, lift both."),
    GuideStep(id: "a08_click2_add3_lift1", reps: 3, text: "TWO fingers down, PHYSICAL CLICK and hold (right-drag). Add a THIRD finger. Lift ONE of the ORIGINAL two fingers, hold the others still ~0.5 s, release the click, lift all."),
    GuideStep(id: "a09_click2_add3_lift1_move", reps: 3, text: "TWO fingers down, PHYSICAL CLICK and hold. Add a THIRD finger. Lift ONE of the ORIGINAL two fingers, then move the THIRD finger ~2 cm. Release the click, lift all."),
    GuideStep(id: "a10_scroll2_add3", reps: 3, text: "TWO-finger slow scroll up/down ~3 cm. In the middle of a scroll, lay a THIRD finger, keep scrolling ~2 s. Lift all."),
    GuideStep(id: "a11_scroll2_lift1_continue", reps: 3, text: "TWO fingers scrolling slowly. Lift ONE finger while the other keeps sliding ~2 cm, then lift it."),
    GuideStep(id: "a12_scroll_seq_250", reps: 3, text: "Lay finger 1. Pause ~0.25 s. Lay finger 2. Slide BOTH fingers up ~3 cm in parallel. Lift both."),
    GuideStep(id: "a13_scroll_seq_600", reps: 3, text: "Lay finger 1. Pause ~0.6 s. Lay finger 2. Slide BOTH fingers up ~3 cm in parallel. Lift both."),
    GuideStep(id: "a14_one_then_new_wait_then_both", reps: 2, text: "ONE finger slides ~2 cm. Keep it. Lay finger 2. Wait ~0.4 s. Then slide BOTH fingers up ~3 cm in parallel. Lift both."),
    GuideStep(id: "a15_click2_then_add3_lift1_move", reps: 2, text: "TWO-finger PHYSICAL CLICK, release quickly (a right click). Lay a THIRD finger. Lift ONE of the ORIGINAL fingers. Move the THIRD finger ~2 cm, lift all."),
    GuideStep(id: "a_done", reps: 1, text: "Done. Press Enter to finish.")
]

func runGuide(steps: [GuideStep]) {
    let out = FileHandle.standardOutput
    func say(_ s: String) { out.write((s + "\n").data(using: .utf8)!) }
    say("")
    say("═════ GUIDED CAPTURE — \(steps.count) steps ═════")
    say("For each step: read the instruction, do the gesture the stated number of times, then press Enter.")
    say("Type 'skip' + Enter to skip a step, 'quit' + Enter to abort.")
    say("")
    for (i, st) in steps.enumerated() {
        say("───── step \(i + 1)/\(steps.count)  [\(st.id)] ×\(st.reps)")
        say(st.text)
        say("Press Enter when finished …")
        while true {
            guard let line = readLine() else { return }
            let l = line.trimmingCharacters(in: .whitespaces).lowercased()
            if l == "quit" || l == "q" { gRec.emit("note", ["note": "guide_quit"]); exit(0) }
            gRec.emit("note", ["step": i, "id": st.id, "reps": st.reps, "skipped": l == "skip", "note": "step_done"])
            say("  ✓ recorded")
            break
        }
    }
    gRec.emit("note", ["note": "guide_finished"])
    say("Guide finished. Stopping capture.")
    exit(0)
}

// ─────────────────────────────── self-test event poster ───────────────────────────────
// Synthetic events posted from another process were not delivered to a session tap on this
// macOS build, so the self test posts the burst from inside the recording process.
func postTestBurst() {
    let sleepMs = 300
    usleep(useconds_t(sleepMs * 1000))
    func post(_ e: CGEvent?) { e?.post(tap: .cghidEventTap) }
    var p = CGPoint(x: 500, y: 500)
    for i in 0..<5 {
        p = CGPoint(x: 500 + Double(i) * 4, y: 500)
        post(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left))
        usleep(12000)
    }
    p = CGPoint(x: 520, y: 500)
    if let d = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: p, mouseButton: .left) { d.setIntegerValueField(.mouseEventClickState, value: 1); post(d) }
    usleep(60000)
    if let u = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: p, mouseButton: .left) { u.setIntegerValueField(.mouseEventClickState, value: 1); post(u) }
    usleep(120000)
    if let d = CGEvent(mouseEventSource: nil, mouseType: .rightMouseDown, mouseCursorPosition: p, mouseButton: .right) { d.setIntegerValueField(.mouseEventClickState, value: 1); post(d) }
    usleep(50000)
    post(CGEvent(mouseEventSource: nil, mouseType: .rightMouseUp, mouseCursorPosition: p, mouseButton: .right))
    usleep(120000)
    post(CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: p, mouseButton: .left))
    for i in 1...8 {
        let q = CGPoint(x: 520 + Double(i) * 3, y: 500 + Double(i) * 2)
        let d = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged, mouseCursorPosition: q, mouseButton: .left)
        d?.setIntegerValueField(.mouseEventDeltaX, value: 3)
        d?.setIntegerValueField(.mouseEventDeltaY, value: 2)
        post(d)
        usleep(11000)
    }
    post(CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: CGPoint(x: 544, y: 516), mouseButton: .left))
    usleep(120000)
    func scroll(_ dy: Double, phase: Int, mom: Int) {
        guard let e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32(dy), wheel2: 0, wheel3: 0) else { return }
        e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        e.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase))
        e.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(mom))
        e.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: dy)
        e.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: dy)
        post(e)
    }
    for i in 0..<10 { scroll(-4.0 - Double(i) * 1.5, phase: i == 0 ? 1 : 2, mom: 0); usleep(11000) }
    scroll(-19.0, phase: 4, mom: 0)
    usleep(30000)
    for i in 0..<6 { scroll(-14.0 + Double(i) * 2, phase: 0, mom: i == 0 ? 1 : 2); usleep(16000) }
    scroll(0, phase: 0, mom: 4)
    usleep(80000)
    if let e = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 3, wheel2: 0, wheel3: 0) { post(e) }
}

// ─────────────────────────────── main ───────────────────────────────
var outPath = ""
var duration: Double = 0
var label = ""
var enableHID = true, enableMT = true, enableEV = true, enableKBD = true
var guideMode = false
var guideAmbig = false
var listOnly = false
var quiet = false
var postTest = false
var pids: [Int] = [0x0265, 0x0266]

let args = CommandLine.arguments
var ai = 1
while ai < args.count {
    switch args[ai] {
    case "--out": ai += 1; if ai < args.count { outPath = args[ai] }
    case "--duration": ai += 1; if ai < args.count { duration = Double(args[ai]) ?? 0 }
    case "--label": ai += 1; if ai < args.count { label = args[ai] }
    case "--no-hid": enableHID = false
    case "--no-mt": enableMT = false
    case "--no-ev": enableEV = false
    case "--no-kbd": enableKBD = false
    case "--guide": guideMode = true
    case "--guide-ambiguous": guideMode = true; guideAmbig = true
    case "--list": listOnly = true
    case "--post-test": postTest = true
    case "--quiet": quiet = true
    case "--pid": ai += 1; if ai < args.count, let v = UInt32(args[ai], radix: 16) { pids = [Int(v)] }
    case "--help", "-h":
        print("""
        mactouch-capture v\(TOOL_VERSION)
        --out PATH        JSONL output file (default capture-<epoch>.jsonl in cwd)
        --duration SEC    stop after SEC seconds (default 0 = until Ctrl-C / 'quit')
        --label TEXT      free label stored in the meta record
        --guide           interactive guided gesture session (prompts on stdout, Enter to advance)
        --guide-ambiguous guided session for ambiguous finger-ownership cases (same capture, different script)
        --list            print matched HID interfaces and exit
        --no-hid | --no-mt | --no-ev | --no-kbd   disable a source
        --pid HEX         capture only this product id (default 0265,0266)
        On stdin: "note <text>", "mark <text>", "quit"
        """)
        exit(0)
    default: break
    }
    ai += 1
}
if outPath.isEmpty {
    outPath = FileManager.default.currentDirectoryPath + "/capture-\(Int(Date().timeIntervalSince1970)).jsonl"
}

do {
    gRec = try Recorder(path: outPath)
} catch {
    FileHandle.standardError.write("fatal: \(error.localizedDescription)\n".data(using: .utf8)!)
    exit(1)
}

if listOnly {
    let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    IOHIDManagerSetDeviceMatchingMultiple(mgr, pids.map { [kIOHIDVendorIDKey: 0x004C, kIOHIDProductIDKey: $0] } as CFArray)
    IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
    if let devs = IOHIDManagerCopyDevices(mgr) as? Set<IOHIDDevice> {
        print("interfaces: \(devs.count)")
        for d in devs {
            let page = IOHIDDeviceGetProperty(d, kIOHIDPrimaryUsagePageKey as CFString) as? Int ?? -1
            let usage = IOHIDDeviceGetProperty(d, kIOHIDPrimaryUsageKey as CFString) as? Int ?? -1
            let product = IOHIDDeviceGetProperty(d, kIOHIDProductKey as CFString) as? String ?? "?"
            let maxIn = IOHIDDeviceGetProperty(d, kIOHIDMaxInputReportSizeKey as CFString) as? Int ?? -1
            var eid: UInt64 = 0
            IORegistryEntryGetRegistryEntryID(IOHIDDeviceGetService(d), &eid)
            let desc = (IOHIDDeviceGetProperty(d, kIOHIDReportDescriptorKey as CFString) as? Data).map { hexString($0) } ?? "-"
            print("  reg=0x\(String(eid, radix: 16)) \(product)  page/usage=\(page)/\(usage)  maxIn=\(maxIn)  desc=\(desc)")
        }
    }
    exit(0)
}

gRec.emit("meta", ["event": "start", "ver": TOOL_VERSION, "label": label, "out": outPath,
                   "t0": Int(gRec.t0), "w0": Int(gRec.w0),
                   "sources": ["hid": enableHID, "mt": enableMT, "ev": enableEV, "kbd": enableKBD],
                   "guide": guideMode, "guide_script": guideAmbig ? "ambiguous" : (guideMode ? "fit" : ""),
                   "pids": pids.map { String(format: "0x%04x", $0) },
                   "os": ProcessInfo.processInfo.operatingSystemVersionString])

var hidCap: HIDCapture? = nil
var mtCap: MTCapture? = nil
var evCap: EVCapture? = nil

if enableHID {
    let c = HIDCapture(pids: pids, kbdEnabled: enableKBD)
    hidCap = c
    c.start()
}
if enableMT {
    let m = MTCapture()
    mtCap = m
    _ = m.start()
}
if enableEV {
    let e = EVCapture()
    evCap = e
    gEvCap = e
    _ = e.start()
}

// stdin commands
if !guideMode {
    DispatchQueue.global(qos: .userInitiated).async {
        while let line = readLine() {
            let l = line.trimmingCharacters(in: .whitespaces)
            if l.isEmpty { continue }
            if l == "quit" || l == "q" { gRec.emit("note", ["note": "quit"]); exit(0) }
            if l.hasPrefix("note ") {
                gRec.emit("note", ["note": String(l.dropFirst(5))])
            } else if l.hasPrefix("mark ") {
                gRec.emit("mark", ["k": "manual", "note": String(l.dropFirst(5))])
            } else {
                gRec.emit("note", ["note": l])
            }
        }
    }
}

// signal handling
signal(SIGINT) { _ in
    gRec.emit("note", ["note": "sigint"])
    gRec.emit("meta", ["event": "end", "reason": "sigint", "counts": gRec.counts])
    gRec.close()
    exit(0)
}
signal(SIGTERM) { _ in
    gRec.emit("meta", ["event": "end", "reason": "sigterm", "counts": gRec.counts])
    gRec.close()
    exit(0)
}

if guideMode {
    DispatchQueue.global(qos: .userInitiated).async { runGuide(steps: guideAmbig ? guideAmbigSteps : guideSteps) }
}
if postTest {
    DispatchQueue.global(qos: .userInitiated).async { postTestBurst() }
}

let startTime = Date()
let timer = Timer(timeInterval: 0.25, repeats: true) { _ in
    if duration > 0 && Date().timeIntervalSince(startTime) >= duration {
        gRec.emit("meta", ["event": "end", "reason": "duration", "counts": gRec.counts])
        gRec.close()
        exit(0)
    }
    if !quiet && duration > 0 {
        let el = Date().timeIntervalSince(startTime)
        if Int(el * 4) % 20 == 0 { // every 5 s
            FileHandle.standardError.write("t=\(Int(el))s counts=\(gRec.counts)\n".data(using: .utf8)!)
        }
    }
}
RunLoop.main.add(timer, forMode: .common)
if duration > 0 {
    DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.5) {
        gRec.emit("meta", ["event": "end", "reason": "duration", "counts": gRec.counts])
        gRec.close()
        exit(0)
    }
}
print("recording to \(outPath)  (Ctrl-C or 'quit' on stdin to stop)")
fflush(stdout)
CFRunLoopRun()
