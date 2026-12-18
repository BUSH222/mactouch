// probe_mt.swift — check private MultitouchSupport.framework: device list + contact frames
import Foundation

typealias MTDeviceRef = OpaquePointer
typealias MTContactCallback = @convention(c) (Int32, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32
typealias CreateListFn = @convention(c) () -> CFArray?
typealias RegisterCbFn = @convention(c) (MTDeviceRef, MTContactCallback?) -> Void
typealias StartFn = @convention(c) (MTDeviceRef, Int32) -> Int32
typealias StopFn = @convention(c) (MTDeviceRef) -> Int32
typealias GetIntFn = @convention(c) (MTDeviceRef, UnsafeMutablePointer<Int32>) -> Int32
typealias GetStrFn = @convention(c) (MTDeviceRef) -> Unmanaged<CFString>?

let path = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
guard let h = dlopen(path, RTLD_NOW) else {
    print("dlopen failed: \(String(cString: dlerror()))"); exit(1)
}
func sym<T>(_ name: String) -> T? {
    guard let p = dlsym(h, name) else { print("missing symbol \(name)"); return nil }
    return unsafeBitCast(p, to: T.self)
}
guard let createList: CreateListFn = sym("MTDeviceCreateList"),
      let registerCb: RegisterCbFn = sym("MTRegisterContactFrameCallback"),
      let start: StartFn = sym("MTDeviceStart"),
      let stop: StopFn = sym("MTDeviceStop") else { exit(1) }
let getType: GetStrFn? = sym("MTDeviceGetDriverType")
let getDevID: GetIntFn? = sym("MTDeviceGetDeviceID")
let isBuiltIn: GetIntFn? = sym("MTDeviceIsBuiltIn")

var frameCount = 0
let cb: MTContactCallback = { dev, dataPtr, nFingers, ts, frame in
    frameCount += 1
    if frameCount <= 5 || nFingers > 0 {
        print("FRAME dev=\(dev) n=\(nFingers) ts=\(ts) frame=\(frame)")
        if let data = dataPtr, nFingers > 0 {
            // Finger struct: int frameNum; uint64 ts; int identifier; int state; int fingerID; float normalized; float blur; pos(x,y) vel(x,y); float size; int zero1; float angle; float majorAxis; float minorAxis; vel(x,y); float density
            let stride = 96
            for i in 0..<Int(min(nFingers, 15)) {
                let base = data.advanced(by: i * stride)
                let frameNum = base.load(fromByteOffset: 0, as: Int32.self)
                let ts = base.load(fromByteOffset: 8, as: UInt64.self)
                let identifier = base.load(fromByteOffset: 16, as: Int32.self)
                let state = base.load(fromByteOffset: 20, as: Int32.self)
                let fingerID = base.load(fromByteOffset: 24, as: Int32.self)
                let normalized = base.load(fromByteOffset: 28, as: Float.self)
                let blur = base.load(fromByteOffset: 32, as: Float.self)
                let px = base.load(fromByteOffset: 36, as: Float.self)
                let py = base.load(fromByteOffset: 40, as: Float.self)
                let size = base.load(fromByteOffset: 52, as: Float.self)
                let pressure = base.load(fromByteOffset: 80, as: Float.self)
                print(String(format: "  f%d frameNum=%d ts=%llu id=%d state=%d finger=%d norm=%.3f blur=%.3f pos=(%.4f,%.4f) size=%.3f w80=%.3f", i, Int(frameNum), ts, Int(identifier), Int(state), Int(fingerID), normalized, blur, px, py, size, pressure))
            }
        }
    }
    return 0
}

guard let list = createList() else { print("MTDeviceCreateList returned nil"); exit(1) }
let n = CFArrayGetCount(list)
print("MT devices: \(n)")
var devs: [MTDeviceRef] = []
for i in 0..<n {
    guard let p = CFArrayGetValueAtIndex(list, i) else { continue }
    let dev = OpaquePointer(p)
    devs.append(dev)
    var did: Int32 = 0
    _ = getDevID?(dev, &did)
    var b: Int32 = -1
    _ = isBuiltIn?(dev, &b)
    let t = getType?(dev).map { $0.takeRetainedValue() as String } ?? "?"
    print("dev[\(i)] id=\(did) builtIn=\(b) driver=\(t)")
}
for d in devs {
    registerCb(d, cb)
    _ = start(d, 0)
}
print("started, waiting 3s ...")
RunLoop.current.run(until: Date().addingTimeInterval(3))
for d in devs { _ = stop(d) }
print("frames observed: \(frameCount)")
