// Which GPU draws each display, and which GPU an ordinary app gets by default.
// build: swiftc -O tools/nvdpmst/whichgpu.swift -o build/nvdpmst/whichgpu
import CoreGraphics
import Metal

var ids = [CGDirectDisplayID](repeating: 0, count: 16)
var n: UInt32 = 0
CGGetOnlineDisplayList(16, &ids, &n)
for d in ids.prefix(Int(n)) {
    let dev = CGDirectDisplayCopyCurrentMetalDevice(d)
    let mode = CGDisplayCopyDisplayMode(d)
    print(String(format: "display 0x%08x  %dx%d @%.0f Hz  %@%@  composited by: %@",
                 d, mode?.pixelWidth ?? 0, mode?.pixelHeight ?? 0, mode?.refreshRate ?? 0,
                 CGDisplayIsBuiltin(d) != 0 ? "built-in" : "external", CGDisplayIsMain(d) != 0 ? " (main)" : "",
                 dev?.name ?? "no Metal device"))
}
print("default device for apps (MTLCreateSystemDefaultDevice): \(MTLCreateSystemDefaultDevice()?.name ?? "none")")
for dev in MTLCopyAllDevices() {
    print("  device: \(dev.name)  lowPower \(dev.isLowPower)  headless \(dev.isHeadless)  removable \(dev.isRemovable)")
}
