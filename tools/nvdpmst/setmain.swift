// Make the external monitor (or the built-in panel again) the main display, keeping the arrangement.
// The main display is the one whose origin is (0,0); every display is shifted by the new main's old origin.
//   setmain external | builtin [--permanent]
// Default is for this login session only: logging out or restarting puts the old arrangement back.
// build: swiftc -O tools/nvdpmst/setmain.swift -o build/nvdpmst/setmain
import CoreGraphics
import Foundation

let args = CommandLine.arguments.dropFirst()
guard let what = args.first, what == "external" || what == "builtin" else {
    print("usage: setmain external|builtin [--permanent]"); exit(2)
}
let permanent = args.contains("--permanent")

var ids = [CGDirectDisplayID](repeating: 0, count: 16)
var n: UInt32 = 0
CGGetOnlineDisplayList(16, &ids, &n)
let displays = Array(ids.prefix(Int(n)))
for d in displays {
    let b = CGDisplayBounds(d)
    print(String(format: "before: 0x%08x %@ origin (%.0f,%.0f) size %.0fx%.0f%@", d,
                 CGDisplayIsBuiltin(d) != 0 ? "built-in" : "external", b.origin.x, b.origin.y, b.width, b.height,
                 CGDisplayIsMain(d) != 0 ? "  MAIN" : ""))
}
guard let target = displays.first(where: { (CGDisplayIsBuiltin($0) != 0) == (what == "builtin") }) else {
    print("no \(what) display online"); exit(1)
}
if CGDisplayIsMain(target) != 0 { print("the \(what) display is already the main display"); exit(0) }

let shift = CGDisplayBounds(target).origin
var cfg: CGDisplayConfigRef?
guard CGBeginDisplayConfiguration(&cfg) == .success else { print("CGBeginDisplayConfiguration failed"); exit(1) }
for d in displays {
    let o = CGDisplayBounds(d).origin
    CGConfigureDisplayOrigin(cfg, d, Int32(o.x - shift.x), Int32(o.y - shift.y))
}
let err = CGCompleteDisplayConfiguration(cfg, permanent ? .permanently : .forSession)
print("CGCompleteDisplayConfiguration (\(permanent ? "permanent" : "this session")): \(err == .success ? "ok" : "error \(err.rawValue)")")
usleep(1_500_000)
for d in displays {
    let b = CGDisplayBounds(d)
    print(String(format: "after:  0x%08x %@ origin (%.0f,%.0f)%@", d, CGDisplayIsBuiltin(d) != 0 ? "built-in" : "external",
                 b.origin.x, b.origin.y, CGDisplayIsMain(d) != 0 ? "  MAIN" : ""))
}
exit(err == .success ? 0 : 1)
