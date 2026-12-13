import Metal
// Fresh render pipeline on every Metal device: unique constant so no shader cache can serve it.
let k = String(format: "%.6f", Double.random(in: 0.1...0.9))
let src = """
#include <metal_stdlib>
using namespace metal;
struct V { float4 p [[position]]; float2 uv; };
vertex V vs(uint vid [[vertex_id]]) { V o; float2 q = float2((vid << 1) & 2, vid & 2); o.p = float4(q * 2 - 1, 0, 1); o.uv = q; return o; }
fragment float4 fs(V i [[stage_in]]) { return float4(i.uv.x * \(k), i.uv.y, sin(i.uv.x * 7.0 + \(k)), 1); }
"""
for d in MTLCopyAllDevices() {
    do {
        let lib = try d.makeLibrary(source: src, options: nil)
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = lib.makeFunction(name: "vs"); desc.fragmentFunction = lib.makeFunction(name: "fs")
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        _ = try d.makeRenderPipelineState(descriptor: desc)
        print("\(d.name): render pipeline OK (k=\(k))")
    } catch { print("\(d.name): render pipeline FAILED: \(error)") }
}
