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
    RunLoop.main.add(Timer(timeInterval: 3.5, repeats: false) { _ in CFRunLoopStop(CFRunLoopGetMain()) }, forMode: .common)
    CFRunLoopRun()
    print("tap events seen: \(box.n)")
} else { print("nil") }
