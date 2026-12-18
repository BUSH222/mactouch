// probe_ev.swift — check CGEventTap permission and whether synthetic events are observed
import Foundation
import CoreGraphics
import ApplicationServices

print("CGPreflightListenEventAccess=\(CGPreflightListenEventAccess())")
print("CGPreflightPostEventAccess=\(CGPreflightPostEventAccess())")
print("AXIsProcessTrusted=\(AXIsProcessTrusted())")

final class Box { var n = 0 }
let box = Box()
let mask: CGEventMask = (1 << CGEventType.mouseMoved.rawValue) | (1 << CGEventType.leftMouseDown.rawValue) | (1 << CGEventType.scrollWheel.rawValue)
let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly, eventsOfInterest: mask, callback: { _, type, event, refcon in
    if let refcon = refcon {
        let b = Unmanaged<Box>.fromOpaque(refcon).takeUnretainedValue()
        b.n += 1
        print("tap event type=\(type.rawValue) ts=\(event.timestamp) loc=\(event.location)")
    }
    return Unmanaged.passUnretained(event)
}, userInfo: Unmanaged.passUnretained(box).toOpaque())
if let tap = tap {
    let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
    CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)
    // post synthetic move + click
    let mv = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: 400, y: 400), mouseButton: .left)
    mv?.post(tap: .cghidEventTap)
    usleep(100000)
    let dn = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: CGPoint(x: 400, y: 400), mouseButton: .left)
    dn?.post(tap: .cghidEventTap); usleep(50000)
    let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: CGPoint(x: 400, y: 400), mouseButton: .left)
    up?.post(tap: .cghidEventTap); usleep(50000)
    let sc = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 10, wheel2: 0, wheel3: 0)
    sc?.post(tap: .cghidEventTap); usleep(100000)
    RunLoop.main.add(Timer(timeInterval: 1.0, repeats: false) { _ in CFRunLoopStop(CFRunLoopGetMain()) }, forMode: .common); CFRunLoopRun()
    print("tap events seen: \(box.n)")
} else {
    print("CGEventTapCreate returned nil (no permission)")
}
