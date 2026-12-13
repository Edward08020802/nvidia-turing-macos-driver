// GPU checks on every Metal device: offscreen render + pixel readback, texture round trip, blit, compute
// correctness + bandwidth, and an optional sustained load (seconds as argv[1]). Writes PNG-free results only.
import Metal
import Foundation
let soak = CommandLine.arguments.count > 1 ? Double(CommandLine.arguments[1]) ?? 0 : 0
let src = """
#include <metal_stdlib>
using namespace metal;
struct V { float4 p [[position]]; float4 c; };
vertex V vs(uint vid [[vertex_id]]) {
  float2 pos[3] = { float2(-1,-1), float2(3,-1), float2(-1,3) };   // full-screen triangle
  V o; o.p = float4(pos[vid], 0, 1); o.c = float4(1, 0.5, 0.25, 1); return o; }
fragment float4 fs(V i [[stage_in]]) { return float4(i.p.x / 256.0, i.p.y / 256.0, i.c.z, 1); }
kernel void saxpy(device const float *x [[buffer(0)]], device float *y [[buffer(1)]], constant float &a [[buffer(2)]],
                  uint id [[thread_position_in_grid]]) { y[id] = a * x[id] + y[id]; }
kernel void burn(device float *y [[buffer(0)]], uint id [[thread_position_in_grid]]) {
  float v = y[id]; for (int i = 0; i < 2000; i++) v = fma(v, 1.0001f, 0.0001f); y[id] = v; }
"""
func ms(_ t: Date) -> String { String(format: "%.1f ms", Date().timeIntervalSince(t) * 1000) }
var allOK = true
for d in MTLCopyAllDevices() {
  print("== \(d.name)")
  guard let q = d.makeCommandQueue(), let lib = try? d.makeLibrary(source: src, options: nil) else { print("  setup FAILED"); allOK = false; continue }
  // 1. render 256x256 offscreen, read back, check a few pixels
  do {
    let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 256, height: 256, mipmapped: false)
    td.usage = [.renderTarget, .shaderRead]; td.storageMode = .managed
    let tex = d.makeTexture(descriptor: td)!
    let pd = MTLRenderPipelineDescriptor(); pd.vertexFunction = lib.makeFunction(name: "vs"); pd.fragmentFunction = lib.makeFunction(name: "fs")
    pd.colorAttachments[0].pixelFormat = .rgba8Unorm
    let ps = try d.makeRenderPipelineState(descriptor: pd)
    let rp = MTLRenderPassDescriptor(); rp.colorAttachments[0].texture = tex; rp.colorAttachments[0].loadAction = .clear
    rp.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0); rp.colorAttachments[0].storeAction = .store
    let t = Date(); let cb = q.makeCommandBuffer()!; let e = cb.makeRenderCommandEncoder(descriptor: rp)!
    e.setRenderPipelineState(ps); e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3); e.endEncoding()
    let b = cb.makeBlitCommandEncoder()!; b.synchronize(resource: tex); b.endEncoding(); cb.commit(); cb.waitUntilCompleted()
    var px = [UInt8](repeating: 0, count: 256 * 256 * 4)
    tex.getBytes(&px, bytesPerRow: 1024, from: MTLRegionMake2D(0, 0, 256, 256), mipmapLevel: 0)
    var bad = 0
    for (x, y) in [(0, 0), (100, 30), (255, 255), (17, 200)] {
      let i = (y * 256 + x) * 4
      let er = Int((Float(x) + 0.5) / 256 * 255 + 0.5), eg = Int((Float(y) + 0.5) / 256 * 255 + 0.5)
      if abs(Int(px[i]) - er) > 1 || abs(Int(px[i+1]) - eg) > 1 || abs(Int(px[i+2]) - 64) > 1 || px[i+3] != 255 { bad += 1
        print("  pixel (\(x),\(y)) = \(px[i]) \(px[i+1]) \(px[i+2]) \(px[i+3]), want \(er) \(eg) 64 255") }
    }
    print("  render 256x256 + readback: \(bad == 0 ? "OK" : "WRONG PIXELS") (\(ms(t)), status \(cb.status.rawValue))"); if bad > 0 { allOK = false }
  } catch { print("  render FAILED: \(error)"); allOK = false }
  // 2. texture upload/download round trip 1024x1024
  do {
    let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 1024, height: 1024, mipmapped: false)
    td.storageMode = .managed; let tex = d.makeTexture(descriptor: td)!
    var a = [UInt8](repeating: 0, count: 1024 * 1024 * 4); for i in 0..<a.count { a[i] = UInt8(truncatingIfNeeded: i &* 2654435761 >> 7) }
    tex.replace(region: MTLRegionMake2D(0, 0, 1024, 1024), mipmapLevel: 0, withBytes: a, bytesPerRow: 4096)
    let td2 = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 1024, height: 1024, mipmapped: false)
    td2.storageMode = .private; let gpu = d.makeTexture(descriptor: td2)!
    let cb = q.makeCommandBuffer()!; let b = cb.makeBlitCommandEncoder()!
    b.copy(from: tex, to: gpu); b.copy(from: gpu, to: tex); b.synchronize(resource: tex); b.endEncoding()
    // overwrite CPU copy first so a no-op would be caught
    var z = [UInt8](repeating: 0, count: a.count); tex.replace(region: MTLRegionMake2D(0, 0, 1024, 1024), mipmapLevel: 0, withBytes: a, bytesPerRow: 4096)
    cb.commit(); cb.waitUntilCompleted()
    tex.getBytes(&z, bytesPerRow: 4096, from: MTLRegionMake2D(0, 0, 1024, 1024), mipmapLevel: 0)
    print("  texture 4 MB -> private -> back: \(z == a ? "OK" : "MISMATCH")"); if z != a { allOK = false }
  }
  // 3. compute: saxpy 64 MB correctness + bandwidth
  do {
    let n = 16 << 20
    let x = d.makeBuffer(length: n * 4, options: .storageModeShared)!, y = d.makeBuffer(length: n * 4, options: .storageModeShared)!
    let xp = x.contents().bindMemory(to: Float.self, capacity: n), yp = y.contents().bindMemory(to: Float.self, capacity: n)
    for i in 0..<n { xp[i] = Float(i % 1000); yp[i] = 1 }
    let ps = try d.makeComputePipelineState(function: lib.makeFunction(name: "saxpy")!)
    var a: Float = 2
    let t = Date(); let cb = q.makeCommandBuffer()!; let e = cb.makeComputeCommandEncoder()!
    e.setComputePipelineState(ps); e.setBuffer(x, offset: 0, index: 0); e.setBuffer(y, offset: 0, index: 1); e.setBytes(&a, length: 4, index: 2)
    e.dispatchThreads(MTLSize(width: n, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)); e.endEncoding()
    cb.commit(); cb.waitUntilCompleted()
    let gpuMs = (cb.gpuEndTime - cb.gpuStartTime) * 1000
    var bad = 0; for i in stride(from: 0, to: n, by: 4099) where yp[i] != 2 * Float(i % 1000) + 1 { bad += 1 }
    print(String(format: "  saxpy 16M floats: %@ (GPU %.2f ms = %.1f GB/s, wall %@)", bad == 0 ? "OK" : "WRONG", gpuMs, Double(n * 12) / gpuMs / 1e6, ms(t)))
    if bad > 0 || cb.status != .completed { allOK = false }
  } catch { print("  compute FAILED: \(error)"); allOK = false }
  // 4. sustained load
  if soak > 0, d.name.contains("Quadro") {
    let n = 1 << 20; let y = d.makeBuffer(length: n * 4, options: .storageModePrivate)!
    let ps = try! d.makeComputePipelineState(function: lib.makeFunction(name: "burn")!)
    let t = Date(); var k = 0; var fails = 0
    while Date().timeIntervalSince(t) < soak {
      let cb = q.makeCommandBuffer()!; let e = cb.makeComputeCommandEncoder()!
      e.setComputePipelineState(ps); e.setBuffer(y, offset: 0, index: 0)
      for _ in 0..<8 { e.dispatchThreads(MTLSize(width: n, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)) }
      e.endEncoding(); cb.commit(); cb.waitUntilCompleted(); k += 1; if cb.status != .completed { fails += 1 }
    }
    print("  soak \(Int(soak)) s: \(k) command buffers, \(fails) failed (\(String(format: "%.1f", Double(k * 8) * Double(n) * 2000 * 2 / Date().timeIntervalSince(t) / 1e9)) GFLOP/s)")
    if fails > 0 { allOK = false }
  }
}
print(allOK ? "ALL OK" : "SOMETHING FAILED")
