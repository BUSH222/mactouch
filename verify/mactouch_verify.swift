// mactouch_verify.swift — fullscreen black canvas that shows where the recognised pointer
// would be, driven only by MultitouchSupport contact frames (the "packets" macOS gives us for
// the Magic Trackpad 2) and the fitted recognizer/gains of MAPPING.md §3.3.
//
//   white dot   = predicted cursor position (recognizer + pointer gain g(v); screen convention:
//                 +dx right, +dy down — the MT contact y axis is up-positive and is negated)
//                 colour = button state: white = released, yellow = LEFT button held down
//                 (one-finger physical click), red = RIGHT button held down (two-finger click);
//                 returns to white on mouse-up
//   space       = resync the dot to the real OS cursor (reports the error that had accumulated)
//   c           = toggle visibility of the real OS cursor (NSCursor.hide/unhide)
//   q           = spawn a random target; click (physical click) while the dot is inside it -> hit,
//                 the target vanishes; a click elsewhere counts as a miss
//   [ / ]       = gain scale ×0.9 / ×1.1 (live tuning aid, shown in the HUD)
//   esc         = quit
//
// Build:  swiftc -O mactouch_verify.swift -o mactouch-verify
// Run:    ./mactouch-verify
//
// Two-finger drags are recognised as right-drags (same as macOS with Tap to click off): a click
// while two fingers are down also counts for the target. Tap gestures are disabled (the project
// decision: Tap to click off).
//
// The HUD shows the live distance between dot and real cursor (err now), the error at the last
// resync, the resync count, and hit/miss counters.

import AppKit
import CoreGraphics
import Darwin

let PAD_W_MM: Float = 160.0
let PAD_H_MM: Float = 114.9

@inline(__always) func nowNs() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

// ───────────────────────────── recognizer (port of analysis/recognizer.py, tap_to_click = False) ─────────────────────────────
final class PointerRecognizer {
    struct T { let id: Int; let x: Float; let y: Float }      // x,y in mm on the pad (normalised * 160 x 114.9)

    // fitted pointer gain g(v) px/mm, knots (speed mm/s, px/mm) from MAPPING.md §3.3
    static let gainTable: [(Float, Float)] = [
        (7.5, 3.61), (22.5, 4.75), (40.0, 5.61), (65.0, 6.84), (100.0, 8.17),
        (150.0, 11.77), (225.0, 15.78), (335.0, 21.31), (500.0, 26.02)
    ]
    static let sTap: Float = 0.85          // pointer deadband (fitted)
    static let sScroll: Float = 1.0        // tap-class thresholds (not used here; tap_to_click off)
    static let vScroll: Float = 5.0        // scroll gate: finger EMA speed (mm/s) ...
    static let sScrollLand: Float = 0.5    // ... and moved at least this far from its landing (mm)
    static let tJoinNs: UInt64 = 150_000_000   // join window for the tap/click class only

    var mode = 0          // 0 idle | 1 pending | 2 move | 3 scroll | 4 other
    var nStart = 0
    var owners = Set<Int>()
    var tFirstDown: UInt64? = nil
    var land: [Int: (UInt64, Float, Float)] = [:]      // id -> (landing t, x, y) while down
    var track: Int? = nil     // DRIVER = the TOPMOST finger (largest y = closest to the top edge)
    var anchor: (Float, Float)? = nil                  // driver position when it became the driver
    var lastMove: (Float, Float)? = nil
    var prevTpos: (Float, Float)? = nil
    var tDown: UInt64 = 0
    var origin: (Float, Float)? = nil
    var disp: Float = 0
    var d1: Float = 0
    var armed = false
    var held = false
    var prevClick = false
    var scrollIds = Set<Int>()
    var lastC: (Float, Float)? = nil
    var accX: Float = 0, accY: Float = 0
    var vtx: Float = 0, vty: Float = 0
    var vcx: Float = 0, vcy: Float = 0
    var speed: [Int: Float] = [:]
    var prevPos: [Int: (Float, Float)]? = nil
    var prevT: UInt64? = nil
    var gainScale: Float = 1.0

    static func gain(_ v: Float) -> Float {
        let tab = gainTable
        if v <= tab[0].0 { return tab[0].1 }
        if v >= tab[tab.count - 1].0 { return tab[tab.count - 1].1 }
        for i in 0..<(tab.count - 1) {
            let (v0, g0) = tab[i], (v1, g1) = tab[i + 1]
            if v0 <= v && v <= v1 {
                let w = (logf(v) - logf(v0)) / (logf(v1) - logf(v0))
                return expf(logf(g0) + w * (logf(g1) - logf(g0)))
            }
        }
        return tab[tab.count - 1].1
    }

    private func centroid(_ pos: [Int: (Float, Float)], _ ids: Set<Int>) -> (Float, Float)? {
        if ids.isEmpty { return nil }
        var sx: Float = 0, sy: Float = 0
        for i in ids { sx += pos[i]!.0; sy += pos[i]!.1 }
        let k = Float(ids.count)
        return (sx / k, sy / k)
    }

    private func begin(_ t: UInt64, _ n: Int, _ c: (Float, Float)?) {
        mode = 1
        nStart = n
        tDown = t
        origin = (n == 1) ? anchor : c
        disp = 0; d1 = 0; armed = false
        scrollIds = []
        lastC = nil
        vcx = 0; vcy = 0; vtx = 0; vty = 0
    }

    /// Feed one contact frame. Returns integer pointer deltas (as the Windows layer would emit)
    /// and whether a click-press edge was recognised in this frame.
    func feed(t: UInt64, touches allt: [T], click: Bool) -> (dx: Int, dy: Int, pressed: Bool) {
        var pos: [Int: (Float, Float)] = [:]
        for x in allt { pos[x.id] = (x.x, x.y) }
        let ids = Set(pos.keys)
        let dt: Float = prevT.map { Float(t &- $0) / 1e9 } ?? 0
        prevT = t

        // landing table + displacement from landing
        for i in ids where land[i] == nil { land[i] = (t, pos[i]!.0, pos[i]!.1) }
        for i in Array(land.keys) where !ids.contains(i) { land.removeValue(forKey: i) }
        var dispBy: [Int: Float] = [:]
        for i in ids { let p = pos[i]!, l = land[i]!; dispBy[i] = hypotf(p.0 - l.1, p.1 - l.2) }

        // per-finger EMA speed (0.75/0.25 per frame) and the "scrolling" set
        for i in Array(speed.keys) where !ids.contains(i) { speed.removeValue(forKey: i) }
        if let pp = prevPos, dt > 0 {
            for i in ids {
                if let q = pp[i] {
                    let v = hypotf(pos[i]!.0 - q.0, pos[i]!.1 - q.1) / dt
                    speed[i] = speed[i] != nil ? 0.75 * speed[i]! + 0.25 * v : v
                } else { speed[i] = 0 }
            }
        }
        prevPos = pos
        var moved = Set<Int>()
        for i in ids where (speed[i] ?? 0) > PointerRecognizer.vScroll && dispBy[i]! > PointerRecognizer.sScrollLand {
            moved.insert(i)
        }

        // owners (tap / click class only)
        if tFirstDown == nil && !allt.isEmpty {
            owners = ids
            tFirstDown = t
        } else if !owners.isEmpty, let tfd = tFirstDown {
            let joiners = ids.subtracting(owners)
            if !joiners.isEmpty && (t &- tfd) <= PointerRecognizer.tJoinNs { owners.formUnion(joiners) }
            owners.formIntersection(ids)
        }
        let owned = allt.filter { owners.contains($0.id) }
        let n = owned.count
        let nAll = allt.count
        let cAll = centroid(pos, ids)

        // driver = the TOPMOST finger (largest MT y); ties: the one that landed first, then
        // the smaller id (sorted iteration => deterministic, same as the Python reference)
        var driver: Int? = nil
        for i in ids.sorted() {
            if driver == nil { driver = i; continue }
            let a = (pos[i]!.1, land[i]!.0), b = (pos[driver!]!.1, land[driver!]!.0)
            if a.0 > b.0 || (a.0 == b.0 && a.1 < b.1) { driver = i }
        }
        if driver != track {
            track = driver
            vtx = 0; vty = 0
            prevTpos = nil                 // no cross-finger velocity spike
            if let d = driver {
                anchor = pos[d]
                lastMove = anchor          // anchored: the switch never moves the pointer
                d1 = 0
                if mode == 1 && nStart == 1 { origin = anchor }
            } else {
                anchor = nil
                lastMove = nil
            }
        }

        // click edges (physical button down/up, from the CGEventTap)
        var pressed = false
        if nAll > 0 && click && !prevClick {
            if mode == 3 { mode = 0; scrollIds = [] }
            pressed = true
            held = true
            mode = 2
            lastMove = track.flatMap { pos[$0] }
            armed = false
        } else if !click && prevClick {
            held = false
            if nAll > 0 {
                mode = 2
                lastMove = track.flatMap { pos[$0] }
            }
        }

        if nAll == 0 {
            mode = 0
            nStart = 0
            owners = []
            tFirstDown = nil
            land = [:]
            track = nil
            anchor = nil
            lastMove = nil
            prevTpos = nil
            origin = nil
            disp = 0; d1 = 0
            armed = false
            scrollIds = []
            lastC = nil
            vtx = 0; vty = 0; vcx = 0; vcy = 0
            speed = [:]
            prevPos = nil
            prevClick = click
            return (0, 0, pressed)
        }

        if mode == 0 {
            if n > 2 { mode = 4; nStart = n } else { begin(t, n, cAll) }
        }
        if mode == 4 {
            if n > 2 {
                prevClick = click
                return (0, 0, pressed)
            }
            begin(t, n, cAll)
        }

        // pending: driver displacement from the anchor > deadband => move
        if mode == 1 {
            if let tr = track, let tp = pos[tr], let an = anchor {
                d1 = hypotf(tp.0 - an.0, tp.1 - an.1)
            } else { d1 = 0 }
            if mode == 1 && d1 > PointerRecognizer.sTap {
                mode = 2
                lastMove = anchor
            }
        }

        // scroll gate: >= 2 fingers moving concurrently, no button held
        if (mode == 1 || mode == 2) && !held && !armed && nAll >= 2 && moved.count >= 2 {
            mode = 3
            scrollIds = moved
            lastC = centroid(pos, scrollIds.intersection(ids))
            vcx = 0; vcy = 0
        }

        // scroll exit: fewer than two scroll fingers left -> pointer restarts anchored
        if mode == 3 && scrollIds.intersection(ids).count < 2 {
            begin(t, 1, nil)
            origin = anchor
        }

        // smoothed velocities (mm/s)
        let tp = track.flatMap { pos[$0] }
        if let tp = tp, let pp = prevTpos, dt > 0 {
            let vx = (tp.0 - pp.0) / dt, vy = (tp.1 - pp.1) / dt
            if vtx != 0 || vty != 0 {
                vtx = 0.75 * vtx + 0.25 * vx
                vty = 0.75 * vty + 0.25 * vy
            } else {
                vtx = vx; vty = vy
            }
        }
        prevTpos = tp
        let cs: (Float, Float)? = mode == 3 ? centroid(pos, scrollIds.intersection(ids)) : nil
        if let cs = cs, let lc = lastC, dt > 0 {
            let vx = (cs.0 - lc.0) / dt, vy = (cs.1 - lc.1) / dt
            if vcx != 0 || vcy != 0 {
                vcx = 0.75 * vcx + 0.25 * vx
                vcy = 0.75 * vcy + 0.25 * vy
            } else {
                vcx = vx; vcy = vy
            }
        }

        // move emission (driver finger only)
        var dx = 0, dy = 0
        if mode == 2, let p = tp {
            if let lm = lastMove {
                if p.0 != lm.0 || p.1 != lm.1 {
                    let speed = hypotf(vtx, vty)
                    let g = PointerRecognizer.gain(speed) * gainScale
                    accX += g * (p.0 - lm.0)
                    accY += -g * (p.1 - lm.1)     // MT y is up-positive, screen y is down-positive
                    lastMove = p
                    dx = Int(accX)
                    dy = Int(accY)
                    if dx != 0 { accX -= Float(dx) }
                    if dy != 0 { accY -= Float(dy) }
                }
            } else {
                lastMove = p
            }
        }
        if mode == 3 { lastC = cs }

        prevClick = click
        return (dx, dy, pressed)
    }
}

// ───────────────────────────── model ─────────────────────────────
final class Model {
    let lock = NSLock()
    let rec = PointerRecognizer()
    var dot = CGPoint(x: 600, y: 400)
    var leftDown = false
    var rightDown = false
    var target: CGPoint? = nil
    let targetRadius: CGFloat = 22
    var targetBorn: UInt64 = 0
    var hits = 0, misses = 0
    var resyncs = 0
    var lastResyncErr: CGFloat = -1
    var lastResyncDX: CGFloat = 0, lastResyncDY: CGFloat = 0
    var liveErr: CGFloat = 0
    var flashText = ""
    var flashIsHit = false
    var flashUntil: UInt64 = 0
    var gainScale: Float = 1.0

    static func osCursor() -> CGPoint { CGEvent(source: nil)?.location ?? .zero }

    func onFrame(_ t: UInt64, _ touches: [PointerRecognizer.T]) {
        lock.lock()
        let r = rec.feed(t: t, touches: touches, click: leftDown || rightDown)
        if r.dx != 0 || r.dy != 0 {
            dot.x += CGFloat(r.dx)
            dot.y += CGFloat(r.dy)
        }
        if r.pressed { doClickLocked() }
        let c = Model.osCursor()
        liveErr = hypot(dot.x - c.x, dot.y - c.y)
        lock.unlock()
    }

    private func doClickLocked() {
        guard let tg = target else { return }
        let d = hypot(dot.x - tg.x, dot.y - tg.y)
        if d <= targetRadius {
            hits += 1
            flashText = "HIT   (dot \(Int(d)) px from centre)"
            flashIsHit = true
            target = nil
        } else {
            misses += 1
            flashText = "MISS  (dot \(Int(d)) px from target centre, radius \(Int(targetRadius)))"
            flashIsHit = false
        }
        flashUntil = nowNs() + 900_000_000
    }

    func setButton(left: Bool? = nil, right: Bool? = nil) {
        lock.lock()
        if let l = left { leftDown = l }
        if let r = right { rightDown = r }
        lock.unlock()
    }

    func resync() {
        lock.lock()
        let c = Model.osCursor()
        lastResyncDX = c.x - dot.x
        lastResyncDY = c.y - dot.y
        lastResyncErr = hypot(lastResyncDX, lastResyncDY)
        dot = c
        resyncs += 1
        lock.unlock()
    }

    func spawnTarget() {
        lock.lock()
        let scr = NSScreen.screens.first?.frame ?? NSRect(x: 0, y: 0, width: 1280, height: 720)
        let w = scr.width, h = scr.height
        var p = CGPoint.zero
        for _ in 0..<50 {
            p = CGPoint(x: CGFloat.random(in: 90...(w - 90)), y: CGFloat.random(in: 170...(h - 90)))
            let cur = Model.osCursor()
            if hypot(p.x - cur.x, p.y - cur.y) > 60 { break }
        }
        target = p
        targetBorn = nowNs()
        flashText = "target spawned"
        flashIsHit = true
        flashUntil = nowNs() + 600_000_000
        lock.unlock()
    }

    func bumpGain(_ dir: Float) {
        lock.lock()
        gainScale = min(3.0, max(0.3, gainScale * (dir > 0 ? 1.1 : 0.9)))
        rec.gainScale = gainScale
        lock.unlock()
    }
}

// ───────────────────────────── MultitouchSupport input ─────────────────────────────
typealias MTFrameCb = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Void

var gModel: Model!

let mtCallback: MTFrameCb = { _, touchPtr, nFingers, _, _ in
    guard let model = gModel else { return }
    let t = nowNs()
    var touches: [PointerRecognizer.T] = []
    let n = Int(nFingers)
    if let base = touchPtr, n > 0 {
        for i in 0..<min(n, 32) {
            let b = base.advanced(by: i * 96)
            let st = b.loadUnaligned(fromByteOffset: 20, as: Int32.self)
            if st != 3 && st != 4 && st != 5 { continue }              // make / touch / break only
            // pathIndex (offset 16) is the stable tracking id; MTTouch.fingerID (offset 24) was
            // observed to change between frames in the guided capture and is NOT usable as key
            let fid = Int(b.loadUnaligned(fromByteOffset: 16, as: Int32.self))
            let nx = b.loadUnaligned(fromByteOffset: 32, as: Float.self)
            let ny = b.loadUnaligned(fromByteOffset: 36, as: Float.self)
            touches.append(PointerRecognizer.T(id: fid, x: nx * PAD_W_MM, y: ny * PAD_H_MM))
        }
    }
    model.onFrame(t, touches)
}

func startMultitouch() -> Bool {
    let path = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
    guard let h = dlopen(path, RTLD_NOW) else { return false }
    typealias CreateListFn = @convention(c) () -> CFArray?
    typealias RegFn = @convention(c) (OpaquePointer, MTFrameCb?) -> Void
    typealias StartFn = @convention(c) (OpaquePointer, Int32) -> Int32
    guard let sCreate = dlsym(h, "MTDeviceCreateList"),
          let sReg = dlsym(h, "MTRegisterContactFrameCallback"),
          let sStart = dlsym(h, "MTDeviceStart") else { return false }
    let createList: CreateListFn = unsafeBitCast(sCreate, to: CreateListFn.self)
    let reg: RegFn = unsafeBitCast(sReg, to: RegFn.self)
    let start: StartFn = unsafeBitCast(sStart, to: StartFn.self)
    guard let list = createList() else { return false }
    var any = false
    for i in 0..<CFArrayGetCount(list) {
        guard let p = CFArrayGetValueAtIndex(list, i) else { continue }
        let dev = OpaquePointer(p)
        reg(dev, mtCallback)
        _ = start(dev, 0)
        any = true
    }
    return any
}

// ───────────────────────────── click input (CGEventTap) ─────────────────────────────
var gTap: CFMachPort?

let evCallback: CGEventTapCallBack = { _, type, event, _ in
    if let m = gModel {
        switch type {
        case .leftMouseDown: m.setButton(left: true)
        case .leftMouseUp: m.setButton(left: false)
        case .rightMouseDown: m.setButton(right: true)
        case .rightMouseUp: m.setButton(right: false)
        default: break
        }
    }
    return Unmanaged.passUnretained(event)
}

func startEventTap() -> Bool {
    let types: [CGEventType] = [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp]
    var mask: CGEventMask = 0
    for t in types { mask |= (CGEventMask(1) << CGEventMask(t.rawValue)) }
    guard let tp = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                     eventsOfInterest: mask, callback: evCallback, userInfo: nil) else { return false }
    gTap = tp
    let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tp, 0)
    CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
    CGEvent.tapEnable(tap: tp, enable: true)
    return true
}

// ───────────────────────────── view / window / app ─────────────────────────────
final class CanvasView: NSView {
    let model: Model
    var status = ""

    init(frame: NSRect, model: Model) {
        self.model = model
        super.init(frame: frame)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }          // view coords == CGEvent global coords on the primary screen
    override var acceptsFirstResponder: Bool { true }

    private func text(_ s: String, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat = 14, _ alpha: CGFloat = 0.9) {
        let font = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor(white: 1.0, alpha: alpha)]
        (s as NSString).draw(at: NSPoint(x: x, y: y), withAttributes: attrs)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.setFill()
        bounds.fill()
        let t = nowNs()

        model.lock.lock()
        let dot = model.dot
        let target = model.target
        let tr = model.targetRadius
        let hits = model.hits, misses = model.misses, resyncs = model.resyncs
        let liveErr = model.liveErr
        let lastErr = model.lastResyncErr
        let ldx = model.lastResyncDX, ldy = model.lastResyncDY
        let flash = model.flashText, flashHit = model.flashIsHit, flashOn = t < model.flashUntil
        let leftDown = model.leftDown, rightDown = model.rightDown
        let gs = model.gainScale
        let targetAge = target != nil ? Double(t &- model.targetBorn) / 1e6 : -1
        model.lock.unlock()

        // target
        if let tg = target {
            let r = tr
            NSColor(calibratedRed: 1.0, green: 0.58, blue: 0.10, alpha: 0.95).setFill()
            NSBezierPath(ovalIn: NSRect(x: tg.x - r, y: tg.y - r, width: 2 * r, height: 2 * r)).fill()
            NSColor(white: 1.0, alpha: 0.9).setStroke()
            let ring = NSBezierPath(ovalIn: NSRect(x: tg.x - r - 1.5, y: tg.y - r - 1.5, width: 2 * r + 3, height: 2 * r + 3))
            ring.lineWidth = 1.2
            ring.stroke()
            NSColor(white: 0, alpha: 0.85).setFill()
            NSBezierPath(ovalIn: NSRect(x: tg.x - 1.5, y: tg.y - 1.5, width: 3, height: 3)).fill()
        }

        // predicted cursor dot: white = released, yellow = left button held, red = right button held
        let dotColor: NSColor
        if rightDown {
            dotColor = NSColor(calibratedRed: 1.0, green: 0.15, blue: 0.15, alpha: 1.0)
        } else if leftDown {
            dotColor = NSColor(calibratedRed: 1.0, green: 0.9, blue: 0.2, alpha: 1.0)
        } else {
            dotColor = .white
        }
        dotColor.setFill()
        NSBezierPath(ovalIn: NSRect(x: dot.x - 6, y: dot.y - 6, width: 12, height: 12)).fill()
        // thin crosshair so small moves are visible
        NSColor(white: 1.0, alpha: 0.35).setStroke()
        let ch = NSBezierPath()
        ch.move(to: NSPoint(x: dot.x - 16, y: dot.y)); ch.line(to: NSPoint(x: dot.x - 9, y: dot.y))
        ch.move(to: NSPoint(x: dot.x + 9, y: dot.y)); ch.line(to: NSPoint(x: dot.x + 16, y: dot.y))
        ch.move(to: NSPoint(x: dot.x, y: dot.y - 16)); ch.line(to: NSPoint(x: dot.x, y: dot.y - 9))
        ch.move(to: NSPoint(x: dot.x, y: dot.y + 9)); ch.line(to: NSPoint(x: dot.x, y: dot.y + 16))
        ch.lineWidth = 1
        ch.stroke()

        // HUD
        var y: CGFloat = 22
        text("mactouch verify — predicted dot from trackpad contact frames (fitted recognizer)", 24, y, 15, 1.0); y += 26
        text("dot: white=up, yellow=left held, red=right held   space=resync   c=real cursor   q=target   [ / ]=gain scale   esc=quit", 24, y, 13, 0.8); y += 22
        text(String(format: "err now %6.1f px    last resync %6.1f px (dx %+.0f, dy %+.0f)    resyncs %d    gain scale x%.2f", liveErr, max(lastErr, 0), ldx, ldy, resyncs, gs), 24, y, 14); y += 22
        text("buttons: \(rightDown ? "RIGHT held (red)" : (leftDown ? "LEFT held (yellow)" : "none (white)"))", 24, y, 14); y += 22
        if let tg = target {
            text(String(format: "target active: centre (%.0f, %.0f)  radius %.0f px  age %.2f s    hits %d / misses %d", tg.x, tg.y, tr, targetAge / 1000, hits, misses), 24, y, 14); y += 22
        } else {
            text(String(format: "no target — press q to spawn    hits %d / misses %d", hits, misses), 24, y, 14); y += 22
        }
        text(status, 24, y, 13, 0.75)

        if flashOn {
            let col: NSColor = flashHit ? NSColor(calibratedRed: 0.35, green: 1.0, blue: 0.45, alpha: 1)
                                        : NSColor(calibratedRed: 1.0, green: 0.35, blue: 0.3, alpha: 1)
            let font = NSFont.monospacedSystemFont(ofSize: 26, weight: .bold)
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: col]
            let s = flash as NSString
            let sz = s.size(withAttributes: attrs)
            s.draw(at: NSPoint(x: (bounds.width - sz.width) / 2, y: 150), withAttributes: attrs)
        }
    }
}

final class KeyWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = Model()
    var view: CanvasView!
    var window: KeyWindow!
    var cursorHidden = false
    var timer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        gModel = model
        let scr = NSScreen.screens.first!
        let f = scr.frame
        model.dot = Model.osCursor()

        window = KeyWindow(contentRect: f, styleMask: .borderless, backing: .buffered, defer: false)
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)))
        window.backgroundColor = .black
        window.isOpaque = true
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        window.ignoresMouseEvents = false

        view = CanvasView(frame: NSRect(x: 0, y: 0, width: f.width, height: f.height), model: model)
        window.contentView = view
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(view)
        NSApp.activate(ignoringOtherApps: true)

        let mtOK = startMultitouch()
        let tapOK = startEventTap()

        model.lock.lock()
        let c0 = Model.osCursor()
        model.dot = c0
        model.lock.unlock()

        view.status = "MT \(mtOK ? "ok" : "FAILED")   event tap \(tapOK ? "ok" : "FAILED (grant Input Monitoring / Accessibility)")"
        if !mtOK { view.status += "  — no trackpad frames; check that the Magic Trackpad is connected" }

        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] ev in
            guard let self = self else { return ev }
            let s = (ev.charactersIgnoringModifiers ?? "").lowercased()
            switch s {
            case " ":
                self.model.resync()
            case "c":
                if self.cursorHidden { NSCursor.unhide() } else { NSCursor.hide() }
                self.cursorHidden.toggle()
            case "q":
                self.model.spawnTarget()
            case "[":
                self.model.bumpGain(-1)
            case "]":
                self.model.bumpGain(1)
            case "\u{1b}":
                NSApp.terminate(nil)
            default:
                return ev
            }
            return nil
        }

        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            self?.view.needsDisplay = true
        }
        RunLoop.main.add(timer!, forMode: .common)
    }

    func applicationWillTerminate(_ notification: Notification) {
        if cursorHidden { NSCursor.unhide() }
    }
}

// ───────────────────────────── self test (port check against the Python reference recognizer) ─────────────────────────────
// usage: mactouch-verify --selftest <frames.txt>
// frames.txt lines:  scenario <TAB> t_ms <TAB> click <TAB> id,x_mm,y_mm[;id,x_mm,y_mm...]
func runSelfTest(_ path: String) {
    guard let txt = try? String(contentsOfFile: path, encoding: .utf8) else {
        FileHandle.standardError.write("cannot read \(path)\n".data(using: .utf8)!)
        exit(1)
    }
    var curSc = ""
    var rec = PointerRecognizer()
    var totX = 0, totY = 0, nMoves = 0, nPress = 0
    func flush() {
        if !curSc.isEmpty {
            print("\(curSc)\t\(totX)\t\(totY)\t\(nMoves)\t\(nPress)")
        }
    }
    for line in txt.split(separator: "\n") {
        let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
        if parts.count < 4 { continue }
        let sc = String(parts[0])
        if sc != curSc {
            flush()
            curSc = sc
            rec = PointerRecognizer()
            totX = 0; totY = 0; nMoves = 0; nPress = 0
        }
        let tMs = Double(parts[1]) ?? 0
        let click = (parts[2] == "1")
        var touches: [PointerRecognizer.T] = []
        let rest = String(parts[3]).trimmingCharacters(in: .whitespaces)
        if !rest.isEmpty {
            for item in rest.split(separator: ";") {
                let f = item.split(separator: ",")
                if f.count >= 3, let id = Int(f[0]), let x = Float(f[1]), let y = Float(f[2]) {
                    touches.append(PointerRecognizer.T(id: id, x: x, y: y))
                }
            }
        }
        let r = rec.feed(t: UInt64(tMs * 1e6), touches: touches, click: click)
        if r.dx != 0 || r.dy != 0 { totX += r.dx; totY += r.dy; nMoves += 1 }
        if r.pressed { nPress += 1 }
        if ProcessInfo.processInfo.environment["MACHTOUCH_SELFTEST_VERBOSE"] != nil {
            print("   \(sc) t=\(parts[1]) n=\(touches.count) mode=\(rec.mode) track=\(rec.track.map(String.init) ?? "-") d1=\(rec.d1) disp=\(rec.disp) held=\(rec.held) r=(\(r.dx),\(r.dy))")
        }
    }
    flush()
}

if let idx = CommandLine.arguments.firstIndex(of: "--selftest"), idx + 1 < CommandLine.arguments.count {
    runSelfTest(CommandLine.arguments[idx + 1])
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
