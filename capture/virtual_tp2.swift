// virtual_tp2.swift — virtual Magic Trackpad 2 (Bluetooth report 0x31) that emits scripted gestures.
// Purpose: conformance/ground-truth vectors for the decoder, without human hands on the pad.
// The report layout follows the Linux hid-magicmouse driver (drivers/hid/hid-magicmouse.c):
//   report 0x31 (BT, TP2): 4-byte prefix [0x31, clicks|ts[1:0]<<6, ts[7:2], ts[17:10]], then N * 9-byte touches:
//   t0  x[7:0]
//   t1  x[12:8] (bits 0-4) | ybits[2:0] (bits 5-7)
//   t2  ybits[10:3]
//   t3  ybits[12:11] (bits 0-1) | state (bits 6-7: 0x80 = touching, 0xC0 = lift/end)
//   t4  touch_major, t5 touch_minor, t6 size, t7 pressure
//   t8  finger id (bits 0-3) | (orientation + 4) (bits 5-7)
//   decoded: x = sign_extend_13(xbits), y = -sign_extend_13(ybits)
//
// Build: swiftc -O virtual_tp2.swift -o virtual-tp2

import Foundation
import IOKit
import IOKit.hid
import IOKit.hidsystem

struct F {
    var id: Int
    var st: UInt8
    var x: Int      // decoded coordinate (device units, 47.58 units/mm in X)
    var y: Int      // decoded coordinate (44.08 units/mm in Y, up positive)
    var major: UInt8 = 20
    var minor: UInt8 = 18
    var size: UInt8 = 12
    var press: UInt8 = 60
    var orient: Int = 4
}

struct Frame { var ms: Double; var clicks: UInt8; var fingers: [F] }

let RATE = 90.0
let FRAME_MS = 1000.0 / RATE
let EMPTY = F(id: 0, st: 0, x: 0, y: 0)

// ───────────── encoding ─────────────
func encodeReport(clicks: UInt8, ts: Int, fingers: [F]) -> [UInt8] {
    var r: [UInt8] = [0x31]
    r.append((clicks & 0x0F) | UInt8((ts & 0x03) << 6))
    r.append(UInt8((ts >> 2) & 0xFF))
    r.append(UInt8((ts >> 10) & 0xFF))
    for f in fingers {
        let xb = f.x & 0x1FFF
        let yb = (-f.y) & 0x1FFF
        r.append(UInt8(xb & 0xFF))
        r.append(UInt8(((xb >> 8) & 0x1F) | ((yb & 0x07) << 5)))
        r.append(UInt8((yb >> 3) & 0xFF))
        r.append(UInt8(((yb >> 11) & 0x03) | (Int(f.st) & 0xC0)))
        r.append(f.major)
        r.append(f.minor)
        r.append(f.size)
        r.append(f.press)
        r.append(UInt8((f.id & 0x0F) | ((f.orient & 0x07) << 5)))
    }
    return r
}

func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined() }

// ───────────── scenario builder ─────────────
final class Script {
    var frames: [Frame] = []
    var notes: [[String: Any]] = []
    var now = 0.0

    func frame(_ clicks: UInt8 = 0, _ fs: [F] = []) {
        let rounded = (now / FRAME_MS).rounded() * FRAME_MS
        frames.append(Frame(ms: rounded, clicks: clicks, fingers: fs))
    }
    func hold(_ ms: Double, _ clicks: UInt8 = 0, _ fs: [F]) {
        let end = now + ms
        while now < end {
            frame(clicks, fs); now += FRAME_MS
        }
    }
    func note(_ type: String, _ extra: [String: Any] = [:]) {
        var d = extra; d["type"] = type; d["t_ms"] = now.rounded(); notes.append(d)
    }
    func gap(_ ms: Double) { now += ms }
    func finish() -> (frames: [Frame], labels: [String: Any]) {
        var t = 0.0, prev = -1
        var ev: [[String: Any]] = []
        for fr in frames {
            var x = fr.fingers
            let f0 = x.first ?? EMPTY
            x[0] = f0
            _ = x
            ev.append(["t_ms": Int(fr.ms.rounded()), "clicks": Int(fr.clicks), "n": fr.fingers.count,
                       "f": fr.fingers.map { ["id": $0.id, "st": Int($0.st), "x": $0.x, "y": $0.y] }])
        }
        _ = t; _ = prev
        return (frames, ["events": ev])
    }
}

func mm(_ v: Double) -> Int { Int(v.rounded()) }

// ───────────── scenarios ─────────────
func build(_ name: String) -> (frames: [Frame], memory: [[String: Any]], expect: String)? {
    let s = Script()
    func finger(_ id: Int, _ st: UInt8, _ x: Int, _ y: Int) -> F { F(id: id, st: st, x: x, y: y) }

    switch name {
    case "idle":
        s.hold(1500, 0, [])
        return (s.frames, s.notes, "no fingers, no clicks")

    case "move1":
        // one finger tracing a circle, radius 800 units (~17 mm)
        let n = Int(2.5 * RATE)
        for i in 0..<n {
            let a = Double(i) / Double(n) * 2 * Double.pi
            s.frame(0, [finger(1, 0x80, mm(800 * cos(a)), mm(800 * sin(a)))])
            s.now += FRAME_MS
        }
        s.frame(0, [finger(1, 0xC0, 800, 0)]); s.now += FRAME_MS
        s.frame(0, []); s.now += FRAME_MS
        return (s.frames, s.notes, "pointer move, no click, no tap (motion > tap slop and duration > tap timeout)")

    case "tap1":
        for _ in 0..<3 {
            s.note("touch_down", ["fingers": 1, "x": 0, "y": 0])
            s.hold(70, 0, [finger(1, 0x80, 0, 0)])
            s.note("lift", ["fingers": 1])
            s.frame(0, [finger(1, 0xC0, 0, 0)]); s.now += FRAME_MS
            s.hold(600, 0, [])
        }
        return (s.frames, s.notes, "tap-to-click left click on lift (single finger, <150 ms, no movement)")

    case "click1":
        for _ in 0..<2 {
            s.note("touch_down", ["fingers": 1])
            s.hold(100, 0, [finger(1, 0x80, 0, 0)])
            s.note("click_down", ["fingers": 1])
            s.hold(150, 1, [finger(1, 0x80, 0, 0)])
            s.note("click_up", ["fingers": 1])
            s.hold(100, 0, [finger(1, 0x80, 0, 0)])
            s.note("lift", ["fingers": 1])
            s.frame(0, [finger(1, 0xC0, 0, 0)]); s.now += FRAME_MS
            s.hold(500, 0, [])
        }
        return (s.frames, s.notes, "left button down at click_down, up at click_up (physical click)")

    case "click1_drag":
        s.note("touch_down", ["fingers": 1, "x": -400, "y": 0])
        s.hold(60, 0, [finger(1, 0x80, -400, 0)])
        s.note("click_down", ["fingers": 1])
        s.hold(50, 1, [finger(1, 0x80, -400, 0)])
        s.note("drag_begin", ["x0": -400])
        for i in 1...32 {
            let x = -400 + i * 25
            s.frame(1, [finger(1, 0x80, x, 0)])
            s.now += FRAME_MS
        }
        s.note("drag_end", ["x1": 400, "dx_units": 800, "dx_mm": 800.0 / 47.58])
        s.note("click_up", [:])
        s.hold(60, 0, [finger(1, 0x80, 400, 0)])
        s.frame(0, [finger(1, 0xC0, 400, 0)]); s.now += FRAME_MS
        s.hold(600, 0, [])
        return (s.frames, s.notes, "left drag: button held while x moves -400 -> +400 (16.8 mm)")

    case "tap2":
        for _ in 0..<3 {
            s.note("touch_down", ["fingers": 2])
            s.hold(70, 0, [finger(1, 0x80, -180, 0), finger(2, 0x80, 180, 0)])
            s.note("lift", ["fingers": 2])
            s.frame(0, [finger(1, 0xC0, -180, 0), finger(2, 0xC0, 180, 0)]); s.now += FRAME_MS
            s.hold(600, 0, [])
        }
        return (s.frames, s.notes, "two-finger tap -> secondary (right) click on lift")

    case "click2":
        for _ in 0..<2 {
            s.note("touch_down", ["fingers": 2])
            s.hold(80, 0, [finger(1, 0x80, -180, 0), finger(2, 0x80, 180, 0)])
            s.note("click_down", ["fingers": 2])
            s.hold(140, 1, [finger(1, 0x80, -180, 0), finger(2, 0x80, 180, 0)])
            s.note("click_up", ["fingers": 2])
            s.hold(80, 0, [finger(1, 0x80, -180, 0), finger(2, 0x80, 180, 0)])
            s.note("lift", ["fingers": 2])
            s.frame(0, [finger(1, 0xC0, -180, 0), finger(2, 0xC0, 180, 0)]); s.now += FRAME_MS
            s.hold(500, 0, [])
        }
        return (s.frames, s.notes, "two-finger physical click -> secondary (right) click at click_down")

    case "right_drag_tap":
        // two fingers down, ordinary tap-then-drag without physical click
        s.note("touch_down", ["fingers": 2])
        s.hold(160, 0, [finger(1, 0x80, -180, -100), finger(2, 0x80, 180, -100)])
        for i in 1...36 {
            let dy = i * 8
            let dx = i * 11
            s.frame(0, [finger(1, 0x80, -180 + dx, -100 + dy), finger(2, 0x80, 180 + dx, -100 + dy)])
            s.now += FRAME_MS
        }
        s.note("drag_end", ["dx_units": 36 * 11, "dy_units": 36 * 8])
        s.note("lift", ["fingers": 2])
        s.frame(0, [finger(1, 0xC0, -180 + 396, -100 + 288), finger(2, 0xC0, 180 + 396, -100 + 288)]); s.now += FRAME_MS
        s.hold(500, 0, [])
        return (s.frames, s.notes, "two-finger tap-hold-drag, no physical click: macOS right-drag (to be verified on real hardware)")

    case "right_drag_click":
        s.note("touch_down", ["fingers": 2])
        s.hold(60, 0, [finger(1, 0x80, -180, -100), finger(2, 0x80, 180, -100)])
        s.note("click_down", ["fingers": 2])
        s.hold(50, 1, [finger(1, 0x80, -180, -100), finger(2, 0x80, 180, -100)])
        for i in 1...36 {
            let dy = i * 8
            let dx = i * 11
            s.frame(1, [finger(1, 0x80, -180 + dx, -100 + dy), finger(2, 0x80, 180 + dx, -100 + dy)])
            s.now += FRAME_MS
        }
        s.note("drag_end", ["dx_units": 36 * 11, "dy_units": 36 * 8])
        s.note("click_up", [:])
        s.hold(50, 0, [finger(1, 0x80, -180 + 396, -100 + 288), finger(2, 0x80, 180 + 396, -100 + 288)])
        s.note("lift", ["fingers": 2])
        s.frame(0, [finger(1, 0xC0, -180 + 396, -100 + 288), finger(2, 0xC0, 180 + 396, -100 + 288)]); s.now += FRAME_MS
        s.hold(500, 0, [])
        return (s.frames, s.notes, "two-finger physical click + drag: macOS right-drag")

    case "scroll2_slow":
        s.note("touch_down", ["fingers": 2])
        for i in 0..<60 {
            let y = -300 + i * 10
            s.frame(0, [finger(1, 0x80, -180, y), finger(2, 0x80, 180, y)])
            s.now += FRAME_MS
        }
        for i in 0..<60 {
            let y = 300 - i * 10
            s.frame(0, [finger(1, 0x80, -180, y), finger(2, 0x80, 180, y)])
            s.now += FRAME_MS
        }
        s.note("lift", ["fingers": 2])
        s.frame(0, [finger(1, 0xC0, -180, -300), finger(2, 0xC0, 180, -300)]); s.now += FRAME_MS
        s.hold(500, 0, [])
        return (s.frames, s.notes, "two-finger vertical scroll +600/-600 units (13.6 mm each way) in 60 frames (~10.2 mm/s)")

    case "scroll2_flick":
        for _ in 0..<2 {
            s.note("touch_down", ["fingers": 2])
            for i in 0..<9 {
                let y = -300 + i * 100
                s.frame(0, [finger(1, 0x80, -180, y), finger(2, 0x80, 180, y)])
                s.now += FRAME_MS
            }
            s.note("lift", ["fingers": 2, "note": "flick velocity ~ 100 units/frame = 9000 units/s = 204 mm/s"])
            s.frame(0, [finger(1, 0xC0, -180, 500), finger(2, 0xC0, 180, 500)]); s.now += FRAME_MS
            s.hold(900, 0, [])   // let momentum run out on the OS side
        }
        return (s.frames, s.notes, "two-finger flick (204 mm/s at lift) then fingers off: scroll with momentum")

    case "scroll2_horiz":
        for i in 0..<50 {
            let x = -500 + i * 20
            s.frame(0, [finger(1, 0x80, x - 180, 0), finger(2, 0x80, x + 180, 0)])
            s.now += FRAME_MS
        }
        for i in 0..<50 {
            let x = 500 - i * 20
            s.frame(0, [finger(1, 0x80, x - 180, 0), finger(2, 0x80, x + 180, 0)])
            s.now += FRAME_MS
        }
        s.note("lift", ["fingers": 2])
        s.frame(0, [finger(1, 0xC0, -680, 0), finger(2, 0xC0, -320, 0)]); s.now += FRAME_MS
        s.hold(500, 0, [])
        return (s.frames, s.notes, "two-finger horizontal scroll +-1000 units (+-21 mm)")

    case "left_drag_tap":
        // one finger down, no physical click, hold, drag: macOS tap-to-drag (left)
        s.note("touch_down", ["fingers": 1])
        s.hold(450, 0, [finger(1, 0x80, -400, 0)])
        for i in 1...36 {
            s.frame(0, [finger(1, 0x80, -400 + i * 22, i * 7)])
            s.now += FRAME_MS
        }
        s.note("drag_end", ["dx_units": 36 * 22, "dy_units": 36 * 7])
        s.note("lift", ["fingers": 1])
        s.frame(0, [finger(1, 0xC0, -400 + 792, 252)]); s.now += FRAME_MS
        s.hold(500, 0, [])
        return (s.frames, s.notes, "one-finger tap-hold-drag, no physical click: left drag (tap-to-drag)")

    case "edge_codes":
        // sign-extension / boundary vectors: 13-bit signed coordinates at extremes plus zero
        // representable decoded range: x in [-4096, 4095]; y in [-4095, 4096] (y is stored negated)
        let pts: [(Int, Int)] = [(0, 0), (-1, -1), (1, 1), (-4096, 4096), (4095, -4095),
                                 (-3678, -2479), (3934, 2586), (-2048, 2047), (2048, -2048), (-4096, 4095), (4095, -4095)]
        for p in pts {
            s.frame(0, [finger(1, 0x80, p.0, p.1)]); s.now += FRAME_MS
            s.note("point", ["x": p.0, "y": p.1])
        }
        s.frame(0, [finger(1, 0xC0, 0, 0)]); s.now += FRAME_MS
        s.hold(200, 0, [])
        return (s.frames, s.notes, "decoder boundary test: each frame holds one touch at a boundary coordinate")

    default:
        return nil
    }
}

// ───────────── HID virtual device ─────────────
func makeDescriptor() -> [UInt8] {
    // vendor page 0xFF00 / usage 0x0B collection, input report 0x31 of 140 bytes
    return [0x06, 0x00, 0xFF, 0x09, 0x0B, 0xA1, 0x01,
            0x85, 0x31,
            0x06, 0x00, 0xFF, 0x09, 0x0B,
            0x15, 0x00, 0x26, 0xFF, 0x00,
            0x75, 0x08, 0x96, 0x8C, 0x00,
            0x81, 0x02,
            0xC0]
}

func hexToData(_ bytes: [UInt8]) -> Data { Data(bytes) }

var scenario = "tap1"
var outDir = "."
var leadMs = 1500.0
let a = CommandLine.arguments
var i = 1
while i < a.count {
    switch a[i] {
    case "--scenario": i += 1; if i < a.count { scenario = a[i] }
    case "--out": i += 1; if i < a.count { outDir = a[i] }
    case "--lead": i += 1; if i < a.count { leadMs = Double(a[i]) ?? 1500 }
    default: break
    }
    i += 1
}
guard let built = build(scenario) else { print("unknown scenario \(scenario)"); exit(2) }
let frames = built.frames


let live = CommandLine.arguments.contains("--live")

// encode everything first (works offline: the vectors are the deliverable)
var reportLog: [String] = []
var ts = 0
for fr in frames {
    let rep = encodeReport(clicks: fr.clicks, ts: ts, fingers: fr.fingers)
    reportLog.append("{\"t_ms\":\(Int(fr.ms.rounded())),\"hex\":\"\(hex(rep))\"}")
    ts = (ts + 111) & 0x3FFFF   // device timestamp tick, unit unknown (assumed 100 us -> 11.1 ms/frame)
}

var labels: [String: Any] = [
    "scenario": scenario, "rate_hz": RATE, "frame_ms": FRAME_MS,
    "generated_at": ISO8601DateFormatter().string(from: Date()),
    "report_format": "0x31 prefix4 + N*9 (hid-magicmouse TP2 BT)",
    "units": ["x_units_per_mm": 47.575, "y_units_per_mm": 44.08,
              "x_min": -3678, "x_max": 3934, "y_min": -2479, "y_max": 2586],
    "notes": built.memory,
    "expectation": built.expect,
    "frames": frames.map { fr in
        ["t_ms": Int(fr.ms.rounded()), "clicks": Int(fr.clicks),
         "f": fr.fingers.map { ["id": $0.id, "st": Int($0.st), "x": $0.x, "y": $0.y, "maj": Int($0.major), "min": Int($0.minor), "size": Int($0.size), "press": Int($0.press), "orient": $0.orient - 4] }]
    },
]
if let d = try? JSONSerialization.data(withJSONObject: labels, options: [.sortedKeys, .prettyPrinted]) {
    try? d.write(to: URL(fileURLWithPath: "\(outDir)/LABELS-\(scenario).json"))
}
try? (reportLog.joined(separator: "\n") + "\n").write(toFile: "\(outDir)/reports-\(scenario).jsonl", atomically: true, encoding: .utf8)
print("offline vectors written: scenario=\(scenario) frames=\(frames.count) -> \(outDir)/{LABELS,reports}-\(scenario).*")

if live {
    // NOTE: IOHIDUserDeviceCreateWithProperties returns NULL on this macOS 15 install without a
    // virtual-HID entitlement, so live emission is best-effort only.
    let props: [String: Any] = [
        kIOHIDReportDescriptorKey as String: Data(makeDescriptor()),
        kIOHIDVendorIDKey as String: 0x004C,
        kIOHIDProductIDKey as String: 0x0265,
        kIOHIDProductKey as String: "Magic Trackpad 2 (virtual)",
        kIOHIDManufacturerKey as String: "Apple Inc.",
        kIOHIDTransportKey as String: "Virtual",
        kIOHIDSerialNumberKey as String: "MACTOUCH-VIRTUAL-0001",
        kIOHIDVersionNumberKey as String: 0x0130,
        kIOHIDPrimaryUsagePageKey as String: 0xFF00,
        kIOHIDPrimaryUsageKey as String: 0x0B,
    ]
    guard let dev = IOHIDUserDeviceCreateWithProperties(kCFAllocatorDefault, props as CFDictionary, 0) else {
        FileHandle.standardError.write("IOHIDUserDeviceCreateWithProperties failed (no virtual HID entitlement) — offline vectors are still written\n".data(using: .utf8)!)
        exit(1)
    }
    let t0 = Date()
    let leading = max(leadMs / 1000.0, 0.0)
    if leading > 0 { usleep(useconds_t(leading * 1e6)) }
    var sent = 0
    var ts2 = 0
    for fr in frames {
        let target = t0.addingTimeInterval(leading + fr.ms / 1000.0)
        let wait = target.timeIntervalSinceNow
        if wait > 0 { usleep(useconds_t(wait * 1e6)) }
        let rep = encodeReport(clicks: fr.clicks, ts: ts2, fingers: fr.fingers)
        let r = rep.withUnsafeBufferPointer { buf in
            IOHIDUserDeviceHandleReportWithTimeStamp(dev, 0, buf.baseAddress!, buf.count)
        }
        if r != kIOReturnSuccess && sent < 3 {
            FileHandle.standardError.write("handleReport -> \(String(format: "0x%x", r))\n".data(using: .utf8)!)
        }
        if sent == 0 { labels["first_frame_uptime_ns"] = Int(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) }
        sent += 1
        ts2 = (ts2 + 111) & 0x3FFFF
    }
    labels["sent"] = sent
    labels["end_uptime_ns"] = Int(clock_gettime_nsec_np(CLOCK_UPTIME_RAW))
    if let d = try? JSONSerialization.data(withJSONObject: labels, options: [.sortedKeys, .prettyPrinted]) {
        try? d.write(to: URL(fileURLWithPath: "\(outDir)/LABELS-\(scenario).json"))
    }
    print("live: sent \(sent) reports")
}
exit(0)
