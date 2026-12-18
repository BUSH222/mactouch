// post_events.swift — posts a scripted burst of synthetic CGEvents (for testing the ev capture path)
import Foundation
import CoreGraphics
import Darwin

func ns() -> Int { Int(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) }
let mode = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "all"
let sleepMs = CommandLine.arguments.count > 2 ? (Double(CommandLine.arguments[2]) ?? 800) : 800
usleep(useconds_t(sleepMs * 1000))
print("post start t=\(ns())")

func post(_ e: CGEvent?) { e?.post(tap: .cghidEventTap) }

if mode == "all" || mode == "click" {
    // move then left click
    for i in 0..<5 {
        let p = CGPoint(x: 500 + Double(i) * 4, y: 500)
        post(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left))
        usleep(12000)
    }
    let p = CGPoint(x: 520, y: 500)
    if let d = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: p, mouseButton: .left) {
        d.setIntegerValueField(.mouseEventClickState, value: 1); post(d)
    }
    usleep(60000)
    if let u = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: p, mouseButton: .left) {
        u.setIntegerValueField(.mouseEventClickState, value: 1); post(u)
    }
    usleep(120000)
    // right click
    if let d = CGEvent(mouseEventSource: nil, mouseType: .rightMouseDown, mouseCursorPosition: p, mouseButton: .right) {
        d.setIntegerValueField(.mouseEventClickState, value: 1); post(d)
    }
    usleep(50000)
    post(CGEvent(mouseEventSource: nil, mouseType: .rightMouseUp, mouseCursorPosition: p, mouseButton: .right))
    usleep(120000)
    // left drag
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
}

if mode == "all" || mode == "scroll" {
    // continuous (trackpad-like) scroll: phase began(1), changed(2)*, ended(4), then momentum (128+…)
    func scroll(_ dy: Double, phase: Int, mom: Int) {
        guard let e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32(dy), wheel2: 0, wheel3: 0) else { return }
        e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        e.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase))
        e.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(mom))
        e.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: dy)
        e.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: dy)
        post(e)
    }
    for i in 0..<10 {
        scroll(-4.0 - Double(i) * 1.5, phase: i == 0 ? 1 : 2, mom: 0)
        usleep(11000)
    }
    scroll(-19.0, phase: 4, mom: 0)
    usleep(30000)
    for i in 0..<6 {
        scroll(-14.0 + Double(i) * 2, phase: 0, mom: i == 0 ? 1 : 2)
        usleep(16000)
    }
    scroll(0, phase: 0, mom: 4)
    usleep(80000)
    // line-based (classic mouse wheel) event
    if let e = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 3, wheel2: 0, wheel3: 0) { post(e) }
    usleep(80000)
}
print("post end t=\(ns())")
