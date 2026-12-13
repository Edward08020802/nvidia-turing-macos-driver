// Lists every Metal device, then on each one compiles a tiny compute shader and checks its output.
// Build: swiftc -O tools/nullmoth/metalprobe.swift -o build/nullmoth/metalprobe
import Metal

let src = """
#include <metal_stdlib>
using namespace metal;
kernel void sq(device float *d [[buffer(0)]], uint i [[thread_position_in_grid]]) { d[i] = d[i] * d[i] + 1.0; }
"""
let devs = MTLCopyAllDevices()
print("Metal devices: \(devs.count)")
for d in devs {
    print("- \(d.name)  lowPower=\(d.isLowPower) headless=\(d.isHeadless) removable=\(d.isRemovable) " +
          "registryID=0x\(String(d.registryID, radix: 16)) maxBuf=\(d.maxBufferLength >> 20) MB " +
          "recommendedWorkingSet=\(d.recommendedMaxWorkingSetSize >> 20) MB")
    do {
        let lib = try d.makeLibrary(source: src, options: nil)
        let pso = try d.makeComputePipelineState(function: lib.makeFunction(name: "sq")!)
        let n = 1 << 20
        guard let buf = d.makeBuffer(length: n * 4, options: .storageModeShared), let q = d.makeCommandQueue(),
              let cb = q.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else { print("  FAIL: object creation"); continue }
        let p = buf.contents().bindMemory(to: Float.self, capacity: n)
        for i in 0..<n { p[i] = Float(i % 1000) }
        enc.setComputePipelineState(pso); enc.setBuffer(buf, offset: 0, index: 0)
        let w = pso.threadExecutionWidth
        enc.dispatchThreads(MTLSize(width: n, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: w, height: 1, depth: 1))
        enc.endEncoding()
        let t0 = DispatchTime.now().uptimeNanoseconds
        cb.commit(); cb.waitUntilCompleted()
        let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
        var bad = 0
        for i in 0..<n { let x = Float(i % 1000); if p[i] != x * x + 1 { bad += 1 } }
        if let e = cb.error { print("  FAIL: command buffer error \(e)") }
        else { print("  compute: \(bad == 0 ? "OK" : "WRONG (\(bad) of \(n) values)") in \(String(format: "%.1f", ms)) ms") }
    } catch { print("  FAIL: \(error)") }
}
