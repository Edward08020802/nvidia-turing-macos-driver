// A real on-screen app path: an NSWindow with a CAMetalLayer whose frames are rendered on the chosen GPU
// (default: the NVIDIA one) and composited by WindowServer on the Intel GPU. Animates for N seconds, counts
// presented frames, prints which device drew them. Usage: windowtest [seconds] [intel]
import AppKit
import Metal
import QuartzCore
let secs = CommandLine.arguments.count > 1 ? Double(CommandLine.arguments[1]) ?? 8 : 8
let wantIntel = CommandLine.arguments.contains("intel")
let dev = MTLCopyAllDevices().first { wantIntel ? $0.name.contains("Intel") : $0.name.contains("Quadro") }!
let src = """
#include <metal_stdlib>
using namespace metal;
struct V { float4 p [[position]]; float2 uv; };
vertex V vs(uint vid [[vertex_id]]) { float2 q = float2((vid << 1) & 2, vid & 2); V o; o.p = float4(q * 2 - 1, 0, 1); o.uv = q; return o; }
fragment float4 fs(V i [[stage_in]], constant float &t [[buffer(0)]]) {
  float2 c = i.uv * 6.0; float v = sin(c.x + t) + sin(c.y * 1.3 + t * 1.7) + sin((c.x + c.y) * 0.7 + t * 0.6);
  return float4(0.5 + 0.5 * sin(v), 0.5 + 0.5 * sin(v + 2.1), 0.5 + 0.5 * sin(v + 4.2), 1); }
"""
let lib = try! dev.makeLibrary(source: src, options: nil)
let pd = MTLRenderPipelineDescriptor(); pd.vertexFunction = lib.makeFunction(name: "vs"); pd.fragmentFunction = lib.makeFunction(name: "fs")
pd.colorAttachments[0].pixelFormat = .bgra8Unorm
let ps = try! dev.makeRenderPipelineState(descriptor: pd)
let q = dev.makeCommandQueue()!
let app = NSApplication.shared; app.setActivationPolicy(.regular)
let win = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 640, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
win.title = "Rendered on \(dev.name)"
let layer = CAMetalLayer(); layer.device = dev; layer.pixelFormat = .bgra8Unorm; layer.framebufferOnly = true
win.contentView!.wantsLayer = true; win.contentView!.layer = layer
layer.drawableSize = CGSize(width: 1280, height: 800)
win.makeKeyAndOrderFront(nil); app.activate(ignoringOtherApps: true)
let start = Date(); var frames = 0, failed = 0, nilDrawables = 0
Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { tm in
  var t = Float(Date().timeIntervalSince(start))
  if Double(t) > secs {
    tm.invalidate()
    print("device: \(dev.name)\nframes presented: \(frames) in \(Int(secs)) s (\(String(format: "%.1f", Double(frames) / secs)) fps), failed command buffers: \(failed), no drawable: \(nilDrawables)")
    app.terminate(nil); return
  }
  guard let dr = layer.nextDrawable() else { nilDrawables += 1; return }
  let rp = MTLRenderPassDescriptor(); rp.colorAttachments[0].texture = dr.texture; rp.colorAttachments[0].loadAction = .dontCare; rp.colorAttachments[0].storeAction = .store
  let cb = q.makeCommandBuffer()!; let e = cb.makeRenderCommandEncoder(descriptor: rp)!
  e.setRenderPipelineState(ps); e.setFragmentBytes(&t, length: 4, index: 0); e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3); e.endEncoding()
  cb.addCompletedHandler { c in if c.status != .completed { failed += 1 } }
  cb.present(dr); cb.commit(); frames += 1
}
app.run()
