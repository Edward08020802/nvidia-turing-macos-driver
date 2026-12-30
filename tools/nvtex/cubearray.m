// texprobe <intel|nvidia> <first> : one line per case; the runner restarts after a crash
#import <Metal/Metal.h>
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <objc/message.h>
static id<MTLDevice> pickdev(int nv) { const char *b = getenv("TEXBUNDLE"); if (nv && b) { NSBundle *u = [NSBundle bundleWithPath:@(b)]; NSError *e = nil; if (![u loadAndReturnError:&e]) { printf("LOADFAIL %s\n", e.description.UTF8String); exit(3); }
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("NVAccel")); Class dc = NSClassFromString(@"NVMTLDevice"); return ((id (*)(id, SEL, mach_port_t))objc_msgSend)([dc alloc], NSSelectorFromString(@"initWithAcceleratorPort:"), svc); }
  id<MTLDevice> r = nil; for (id<MTLDevice> d in MTLCopyAllDevices()) { int isI = [d.name containsString:@"Intel"]; if (isI != nv) r = d; } return r; }
static id<MTLDevice> D; static id<MTLCommandQueue> Q;
typedef struct { const char *n; int f; char k; int bpb, bw; } Fmt;   // k: f/u/s
static const Fmt F[] = {
{"A8Unorm",1,'f',1,1},{"R8Unorm",10,'f',1,1},{"R8Unorm_sRGB",11,'f',1,1},{"R8Snorm",12,'f',1,1},{"R8Uint",13,'u',1,1},{"R8Sint",14,'s',1,1},
{"R16Unorm",20,'f',2,1},{"R16Snorm",22,'f',2,1},{"R16Uint",23,'u',2,1},{"R16Sint",24,'s',2,1},{"R16Float",25,'f',2,1},
{"RG8Unorm",30,'f',2,1},{"RG8Unorm_sRGB",31,'f',2,1},{"RG8Snorm",32,'f',2,1},{"RG8Uint",33,'u',2,1},{"RG8Sint",34,'s',2,1},
{"B5G6R5Unorm",40,'f',2,1},{"A1BGR5Unorm",41,'f',2,1},{"ABGR4Unorm",42,'f',2,1},{"BGR5A1Unorm",43,'f',2,1},
{"R32Uint",53,'u',4,1},{"R32Sint",54,'s',4,1},{"R32Float",55,'f',4,1},{"RG16Unorm",60,'f',4,1},{"RG16Snorm",62,'f',4,1},{"RG16Uint",63,'u',4,1},{"RG16Sint",64,'s',4,1},{"RG16Float",65,'f',4,1},
{"RGBA8Unorm",70,'f',4,1},{"RGBA8Unorm_sRGB",71,'f',4,1},{"RGBA8Snorm",72,'f',4,1},{"RGBA8Uint",73,'u',4,1},{"RGBA8Sint",74,'s',4,1},
{"BGRA8Unorm",80,'f',4,1},{"BGRA8Unorm_sRGB",81,'f',4,1},{"RGB10A2Unorm",90,'f',4,1},{"RGB10A2Uint",91,'u',4,1},{"RG11B10Float",92,'f',4,1},{"RGB9E5Float",93,'f',4,1},{"BGR10A2Unorm",94,'f',4,1},
{"RG32Uint",103,'u',8,1},{"RG32Sint",104,'s',8,1},{"RG32Float",105,'f',8,1},{"RGBA16Unorm",110,'f',8,1},{"RGBA16Snorm",112,'f',8,1},{"RGBA16Uint",113,'u',8,1},{"RGBA16Sint",114,'s',8,1},{"RGBA16Float",115,'f',8,1},
{"RGBA32Uint",123,'u',16,1},{"RGBA32Sint",124,'s',16,1},{"RGBA32Float",125,'f',16,1},
{"BC1",130,'f',8,4},{"BC1_sRGB",131,'f',8,4},{"BC2",132,'f',16,4},{"BC2_sRGB",133,'f',16,4},{"BC3",134,'f',16,4},{"BC3_sRGB",135,'f',16,4},{"BC4U",140,'f',8,4},{"BC4S",141,'f',8,4},{"BC5U",142,'f',16,4},{"BC5S",143,'f',16,4},{"BC6HF",150,'f',16,4},{"BC6HU",151,'f',16,4},{"BC7",152,'f',16,4},{"BC7_sRGB",153,'f',16,4},
{"EAC_R11U",170,'f',8,4},{"ETC2_RGB8",180,'f',8,4},{"ASTC_4x4_sRGB",186,'f',16,4},{"ASTC_4x4_LDR",204,'f',16,4},{"ASTC_4x4_HDR",222,'f',16,4},
{"GBGR422",240,'f',4,2},{"BGRG422",241,'f',4,2}};
enum { NF = sizeof F / sizeof *F };
static uint32_t rs = 1; static uint32_t rnd(void) { rs = rs * 1664525u + 1013904223u; return rs >> 8; }
static void pat(uint8_t *b, size_t n, const Fmt *f) { rs = 7 + f->f;
  if (f->f == 25 || f->f == 65 || f->f == 115) { uint16_t *h = (void *)b; for (size_t i = 0; i < n / 2; i++) h[i] = 0x3000 + rnd() % 0x0c00; return; }
  if (f->f == 55 || f->f == 105 || f->f == 125) { float *h = (void *)b; for (size_t i = 0; i < n / 4; i++) h[i] = (rnd() % 1000) / 1000.f; return; }
  if (f->f == 92) { uint32_t *h = (void *)b; for (size_t i = 0; i < n / 4; i++) h[i] = (0x300 + rnd() % 0xc0) | (0x300 + rnd() % 0xc0) << 11 | (0x180 + rnd() % 0x60) << 22; return; }
  for (size_t i = 0; i < n; i++) b[i] = rnd();
  if (f->bw == 4 && (f->f >= 130 && f->f <= 135) ) return; }
static id<MTLLibrary> lib(NSString *s) { NSError *e = nil; MTLCompileOptions *o = [MTLCompileOptions new]; o.languageVersion = MTLLanguageVersion2_4;
  id<MTLLibrary> l = [D newLibraryWithSource:[@"#include <metal_stdlib>\nusing namespace metal;\n" stringByAppendingString:s] options:o error:&e]; if (!l) printf("LIBFAIL %s", [[e.localizedDescription componentsSeparatedByString:@"\n"][0] UTF8String]); return l; }
static id<MTLComputePipelineState> cps(NSString *s) { NSError *e = nil; id<MTLLibrary> l = lib(s); if (!l) return nil; id p = [D newComputePipelineStateWithFunction:[l newFunctionWithName:@"k"] error:&e];
  if (!p) printf("PSOFAIL %.160s", e.localizedDescription.UTF8String ?: "?"); return p; }
static int go(id<MTLCommandBuffer> c) { dispatch_semaphore_t s = dispatch_semaphore_create(0); [c addCompletedHandler:^(id<MTLCommandBuffer> x) { dispatch_semaphore_signal(s); }]; [c commit];
  if (dispatch_semaphore_wait(s, dispatch_time(DISPATCH_TIME_NOW, 5000000000ll))) { printf("TIMEOUT"); return 1; } if (c.status == MTLCommandBufferStatusError) { printf("CBERROR %.120s", c.error.localizedDescription.UTF8String); return 1; } return 0; }
static MTLTextureDescriptor *td(MTLTextureType t, int f, int w, int h, int u) { MTLTextureDescriptor *d = [MTLTextureDescriptor new]; d.textureType = t; d.pixelFormat = f; d.width = w; d.height = h; d.usage = u; d.storageMode = MTLStorageModePrivate; return d; }
static void upload(id<MTLTexture> t, int slice, int lvl, int w, int h, int dep, int bpp, const void *p) { id<MTLBuffer> b = [D newBufferWithBytes:p length:(size_t)w * h * dep * bpp options:MTLResourceStorageModeShared]; id c = [Q commandBuffer]; id<MTLBlitCommandEncoder> e = [c blitCommandEncoder];
  [e copyFromBuffer:b sourceOffset:0 sourceBytesPerRow:w * bpp sourceBytesPerImage:w * h * bpp sourceSize:MTLSizeMake(w, h, dep) toTexture:t destinationSlice:slice destinationLevel:lvl destinationOrigin:MTLOriginMake(0, 0, 0)]; [e endEncoding]; go(c); }
static NSData *readback(id<MTLTexture> t, int slice, int w, int h, int dep, int bpp) { id<MTLBuffer> b = [D newBufferWithLength:(size_t)w * h * dep * bpp + 256 * h * dep options:MTLResourceStorageModeShared]; memset(b.contents, 0xEE, b.length); id c = [Q commandBuffer]; id<MTLBlitCommandEncoder> e = [c blitCommandEncoder];
  int row = (w * bpp + 255) & ~255; b = [D newBufferWithLength:(size_t)row * h * dep options:MTLResourceStorageModeShared]; memset(b.contents, 0xEE, b.length);
  [e copyFromTexture:t sourceSlice:slice sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, dep) toBuffer:b destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:row * h]; [e endEncoding]; if (go(c)) return nil;
  NSMutableData *r = [NSMutableData data]; for (int y = 0; y < h * dep; y++) [r appendBytes:(char *)b.contents + y * row length:w * bpp]; return r; }
static void hex(NSData *d, int n) { const uint8_t *b = d.bytes; for (int i = 0; d && i < n && i < (int)d.length; i++) printf("%02x", b[i]); }
static void floats(id<MTLBuffer> b, int n) { const float *f = b.contents; for (int i = 0; i < n; i++) printf(" %.4f", f[i]); }
static const char *ty(char k) { return k == 'u' ? "uint" : k == 's' ? "int" : "float"; }
static void fmtcase(int i, int part) { const Fmt *f = &F[i]; const int S = 8; int blocks = f->bw == 4 ? 4 : f->bw == 2 ? 32 : 64; const char *T = ty(f->k);
  if (part == 0) { id<MTLTexture> t = [D newTextureWithDescriptor:td(MTLTextureType2D, f->f, S, S, MTLTextureUsageShaderRead)]; if (!t) { printf("NILTEX"); return; }
    uint8_t p[1024]; pat(p, blocks * f->bpb, f); id<MTLBuffer> b = [D newBufferWithBytes:p length:blocks * f->bpb options:0]; id c = [Q commandBuffer]; id<MTLBlitCommandEncoder> e = [c blitCommandEncoder]; int row = S / f->bw * f->bpb;
    [e copyFromBuffer:b sourceOffset:0 sourceBytesPerRow:row sourceBytesPerImage:blocks * f->bpb sourceSize:MTLSizeMake(S, S, 1) toTexture:t destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)]; [e endEncoding]; if (go(c)) return;
    id p1 = cps([NSString stringWithFormat:@"kernel void k(texture2d<%s> t [[texture(0)]], device float4 *o [[buffer(0)]], uint i [[thread_position_in_grid]]) { o[i] = float4(t.read(uint2(i%%8, i/8))); }", T]); if (!p1) return;
    id<MTLBuffer> o = [D newBufferWithLength:1024 options:0]; c = [Q commandBuffer]; id<MTLComputeCommandEncoder> k = [c computeCommandEncoder]; [k setComputePipelineState:p1]; [k setTexture:t atIndex:0]; [k setBuffer:o offset:0 atIndex:0]; [k dispatchThreads:MTLSizeMake(64, 1, 1) threadsPerThreadgroup:MTLSizeMake(8, 1, 1)]; [k endEncoding]; if (go(c)) return;
    printf("OK"); floats(o, 64); printf(" |raw "); hex([NSData dataWithBytes:p length:16], 16); }
  if (part == 1) { if (f->bw > 1) { printf("SKIP"); return; } id<MTLTexture> t = [D newTextureWithDescriptor:td(MTLTextureType2D, f->f, S, S, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite)]; if (!t) { printf("NILTEX"); return; }
    id p1 = cps([NSString stringWithFormat:@"kernel void k(texture2d<%s, access::write> t [[texture(0)]], uint2 i [[thread_position_in_grid]]) { t.write(%s4(%s), i); }", T, T, f->k == 'f' ? "0.25,0.5,0.75,1.0" : "17,34,51,2"]); if (!p1) return;
    id c = [Q commandBuffer]; id<MTLComputeCommandEncoder> k = [c computeCommandEncoder]; [k setComputePipelineState:p1]; [k setTexture:t atIndex:0]; [k dispatchThreads:MTLSizeMake(S, S, 1) threadsPerThreadgroup:MTLSizeMake(8, 1, 1)]; [k endEncoding]; if (go(c)) return; NSData *d = readback(t, 0, S, S, 1, f->bpb); printf("OK "); hex(d, f->bpb); printf(" last "); if (d) hex([d subdataWithRange:NSMakeRange(d.length - f->bpb, f->bpb)], f->bpb); }
  if (part == 2) { if (f->bw > 1) { printf("SKIP"); return; } id<MTLTexture> t = [D newTextureWithDescriptor:td(MTLTextureType2D, f->f, S, S, MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget)]; if (!t) { printf("NILTEX"); return; }
    id<MTLLibrary> l = lib([NSString stringWithFormat:@"vertex float4 v(uint i [[vertex_id]]) { return float4(i==1?3:-1, i==2?3:-1, 0, 1); } fragment %s4 fs() { return %s4(%s); }", T, T, f->k == 'f' ? "0.25,0.5,0.75,1.0" : "17,34,51,2"]); if (!l) return;
    MTLRenderPipelineDescriptor *r = [MTLRenderPipelineDescriptor new]; r.vertexFunction = [l newFunctionWithName:@"v"]; r.fragmentFunction = [l newFunctionWithName:@"fs"]; r.colorAttachments[0].pixelFormat = f->f; NSError *er = nil; id p1 = [D newRenderPipelineStateWithDescriptor:r error:&er]; if (!p1) { printf("PSOFAIL %.120s", er.localizedDescription.UTF8String); return; }
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor new]; rp.colorAttachments[0].texture = t; rp.colorAttachments[0].loadAction = MTLLoadActionClear; rp.colorAttachments[0].storeAction = MTLStoreActionStore; id c = [Q commandBuffer]; id<MTLRenderCommandEncoder> e = [c renderCommandEncoderWithDescriptor:rp]; [e setRenderPipelineState:p1]; [e drawPrimitives:3 vertexStart:0 vertexCount:3]; [e endEncoding]; if (go(c)) return; printf("OK "); hex(readback(t, 0, S, S, 1, f->bpb), f->bpb); }
}


// cube array gather, slice 0/1, against the same faces viewed as a plain cube (whose gather both GPUs agree on)
int main(int ac, char **av) { @autoreleasepool { D = pickdev(!strcmp(av[1], "nvidia")); Q = [D newCommandQueue]; const int S = 16; MTLTextureDescriptor *d = td(MTLTextureTypeCubeArray, 70, S, S, 1 | MTLTextureUsagePixelFormatView); d.arrayLength = 3; id<MTLTexture> t = [D newTextureWithDescriptor:d]; for (int l = 0; l < 18; l++) { uint32_t p[256]; for (int i = 0; i < 256; i++) p[i] = 0xff000000u | (l * 10) << 16 | (i / 16) << 12 | (i % 16) << 4; upload(t, l, 0, S, S, 1, 4, p); }
 NSString *dir = @"float2 uv=(float2(id%8,id/8%8)+0.4)/8.0; float3 d=normalize(float3(uv*2-1, (id%3==0)?1.0:-0.7)); if(id%5==1) d=d.zxy; if(id%5==3) d=d.yzx;";
 for (int sl = 0; sl < 3; sl++) { id<MTLTexture> c = [t newTextureViewWithPixelFormat:70 textureType:MTLTextureTypeCube levels:NSMakeRange(0, 1) slices:NSMakeRange(sl * 6, 6)]; for (int comp = 0; comp < 3; comp++) { NSString *cn = @[@"x", @"y", @"z"][comp];
  id p = cps([NSString stringWithFormat:@"kernel void k(texturecube_array<float> t [[texture(0)]], texturecube<float> c [[texture(1)]], constant uint &sl [[buffer(1)]], device float4 *o [[buffer(0)]], uint id [[thread_position_in_grid]]) { constexpr sampler s(filter::linear); %@ o[id*4]=t.gather(s,d,sl,component::%@); o[id*4+1]=c.gather(s,d,component::%@); o[id*4+2]=t.sample(s,d,sl); o[id*4+3]=c.sample(s,d); }", dir, cn, cn]); if (!p) { puts(""); continue; }
  id<MTLBuffer> o = [D newBufferWithLength:64 * 64 options:0], b = [D newBufferWithBytes:&sl length:4 options:0]; id cb = [Q commandBuffer]; id<MTLComputeCommandEncoder> k = [cb computeCommandEncoder]; [k setComputePipelineState:p]; [k setTexture:t atIndex:0]; [k setTexture:c atIndex:1]; [k setBuffer:o offset:0 atIndex:0]; [k setBuffer:b offset:0 atIndex:1]; [k dispatchThreads:MTLSizeMake(64, 1, 1) threadsPerThreadgroup:MTLSizeMake(8, 1, 1)]; [k endEncoding]; go(cb); float (*f)[4] = o.contents; int g = 0, s = 0, ex = -1; for (int i = 0; i < 64; i++) { for (int q = 0; q < 4; q++) { if (fabsf(f[i*4][q] - f[i*4+1][q]) > .003) { g++; if (ex < 0) ex = i; } if (fabsf(f[i*4+2][q] - f[i*4+3][q]) > .003) s++; } }
  printf("%s slice %d comp %s: gather array!=cube %d/256, sample array!=cube %d/256", av[1], sl, cn.UTF8String, g, s); if (ex >= 0) printf("  e.g. #%d array %.0f %.0f %.0f %.0f cube %.0f %.0f %.0f %.0f", ex, f[ex*4][0]*255, f[ex*4][1]*255, f[ex*4][2]*255, f[ex*4][3]*255, f[ex*4+1][0]*255, f[ex*4+1][1]*255, f[ex*4+1][2]*255, f[ex*4+1][3]*255); puts(""); } } } return 0; }
