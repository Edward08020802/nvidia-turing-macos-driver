// glsurf.m: does a tile drawn with OpenGL on the T2000 reach the Intel GPU in time? This is Firefox on the laptop panel:
// Firefox's GPU process draws page tiles (IOSurfaces, reused all the time) with OpenGL, calls glFlush and hands them to
// WindowServer, which composites the panel on the Intel GPU. After glFlush the new pixels must be what any other GPU reads.
// Each step draws a new colour into one of a few reused 1024x512 tiles on the T2000, flushes, and copies the tile out on the
// Intel GPU at once. "stale" = the Intel GPU still got an older drawing of that tile (what the user sees as wrong/black areas).
//
// Build: clang -fobjc-arc -Wno-deprecated-declarations -framework Foundation -framework Metal -framework OpenGL -framework IOSurface glsurf.m -o glsurf
// Run:   ./glsurf [steps 200] [load 40]     load = full-tile blended layers per tile (GPU work, like a page being drawn)
// The driver picks its rules by the process name: run a copy named "Firefox GPU Helper" to get Firefox's.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <IOSurface/IOSurface.h>
#import <OpenGL/OpenGL.h>
#import <OpenGL/gl3.h>
#import <OpenGL/CGLIOSurface.h>
enum { W = 1024, H = 512, TILES = 6 };

static CGLContextObj t2000_context(void) {
    CGLPixelFormatAttribute a[] = { kCGLPFAOpenGLProfile, (CGLPixelFormatAttribute)kCGLOGLPVersion_3_2_Core, kCGLPFAAccelerated, kCGLPFAAllowOfflineRenderers, 0 };
    CGLPixelFormatObj pf = NULL; GLint n = 0; CGLContextObj c = NULL;
    if (CGLChoosePixelFormat(a, &pf, &n) || !pf) return NULL;
    CGLCreateContext(pf, NULL, &c); CGLDestroyPixelFormat(pf);
    if (!c) return NULL;
    CGLSetCurrentContext(c);
    for (GLint i = 0; i < n; i++) {
        CGLSetVirtualScreen(c, i);
        const char *r = (const char *)glGetString(GL_RENDERER);
        if (r && (strstr(r, "T2000") || strstr(r, "NVIDIA"))) return c;
    }
    return NULL;
}
static GLuint shader(GLenum kind, const char *src) {
    GLuint s = glCreateShader(kind); glShaderSource(s, 1, &src, NULL); glCompileShader(s);
    GLint ok = 0; glGetShaderiv(s, GL_COMPILE_STATUS, &ok);
    if (!ok) { char b[512]; glGetShaderInfoLog(s, sizeof b, NULL, b); fprintf(stderr, "shader: %s\n", b); exit(2); }
    return s;
}
static double ms(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e6; }

int main(int argc, char **argv) {
    @autoreleasepool {
        const int steps = argc > 1 ? atoi(argv[1]) : 200, load = argc > 2 ? atoi(argv[2]) : 40;
        CGLContextObj gl = t2000_context();
        if (!gl) { printf("no OpenGL on the T2000\n"); return 2; }
        id<MTLDevice> intel = nil;
        for (id<MTLDevice> d in MTLCopyAllDevices()) if (d.isLowPower) intel = d;
        if (!intel) { printf("no Intel GPU\n"); return 2; }
        id<MTLCommandQueue> q = [intel newCommandQueue];
        id<MTLBuffer> out = [intel newBufferWithLength:W * H * 4 options:MTLResourceStorageModeShared];

        IOSurfaceRef surf[TILES]; GLuint tex[TILES], fbo[TILES]; id<MTLTexture> rd[TILES]; uint32_t last[TILES];
        glGenTextures(TILES, tex); glGenFramebuffers(TILES, fbo);
        for (int i = 0; i < TILES; i++) {
            surf[i] = IOSurfaceCreate((__bridge CFDictionaryRef)@{ (id)kIOSurfaceWidth: @(W), (id)kIOSurfaceHeight: @(H),
                (id)kIOSurfaceBytesPerElement: @4, (id)kIOSurfacePixelFormat: @((uint32_t)'BGRA') });
            glBindTexture(GL_TEXTURE_RECTANGLE, tex[i]);
            CGLError e = CGLTexImageIOSurface2D(gl, GL_TEXTURE_RECTANGLE, GL_RGBA, W, H, GL_BGRA, GL_UNSIGNED_INT_8_8_8_8_REV, surf[i], 0);
            if (e) { printf("CGLTexImageIOSurface2D: %s\n", CGLErrorString(e)); return 2; }
            glBindFramebuffer(GL_FRAMEBUFFER, fbo[i]);
            glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_RECTANGLE, tex[i], 0);
            if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) { printf("framebuffer incomplete\n"); return 2; }
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W height:H mipmapped:NO];
            td.usage = MTLTextureUsageShaderRead; td.storageMode = MTLStorageModeManaged;
            rd[i] = [intel newTextureWithDescriptor:td iosurface:surf[i] plane:0]; last[i] = 0;
            if (!rd[i]) { printf("no Intel texture\n"); return 2; }
        }
        GLuint p = glCreateProgram(), vao;
        glAttachShader(p, shader(GL_VERTEX_SHADER, "#version 150\nvoid main(){ vec2 u=vec2((gl_VertexID<<1)&2, gl_VertexID&2); gl_Position=vec4(u*2.0-1.0,0,1);}"));
        glAttachShader(p, shader(GL_FRAGMENT_SHADER, "#version 150\nuniform vec4 c; out vec4 o; void main(){ o=c; }"));
        glLinkProgram(p); glUseProgram(p); glGenVertexArrays(1, &vao); glBindVertexArray(vao);
        const GLint loc = glGetUniformLocation(p, "c");
        glViewport(0, 0, W, H); glEnable(GL_BLEND); glBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);

        int stale = 0, partial = 0, black = 0, late = 0; double flushSum = 0, flushMax = 0;
        for (int s = 0; s < steps; s++) @autoreleasepool {
            const int i = s % TILES;
            const uint32_t r = 1 + (s * 37) % 250, g = 1 + (s * 91) % 250, b = 1 + (s * 53) % 250, want = 0xff000000u | r << 16 | g << 8 | b;
            glBindFramebuffer(GL_FRAMEBUFFER, fbo[i]);
            for (int k = 0; k < load; k++) { glUniform4f(loc, (k & 7) / 7.f, .5f, .5f, .5f); glDrawArrays(GL_TRIANGLES, 0, 3); }
            glUniform4f(loc, r / 255.f, g / 255.f, b / 255.f, 1); glDrawArrays(GL_TRIANGLES, 0, 3);
            const double t0 = ms(); glFlush(); const double d = ms() - t0; flushSum += d; if (d > flushMax) flushMax = d;
            for (int look = 0; look < 2; look++) {   // at once (what WindowServer does), and again 60 ms later
                if (look) usleep(60000);
                id<MTLCommandBuffer> cb = [q commandBuffer]; id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
                [be copyFromTexture:rd[i] sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(W, H, 1)
                           toBuffer:out destinationOffset:0 destinationBytesPerRow:W * 4 destinationBytesPerImage:W * H * 4];
                [be endEncoding]; [cb commit]; [cb waitUntilCompleted];
                const uint32_t *px = out.contents; size_t good = 0, old = 0;
                for (size_t k = 0; k < W * H; k++) { good += px[k] == want; old += px[k] == last[i]; }
                if (look) { late += good != W * H; break; }
                if (good != W * H) { if (good) partial++; else { stale++; black += !last[i] || !px[0]; } if (s < 0) printf("%zu\n", old); }
                if (s % 8) break;   // the late look only now and then: it is slow
            }
            last[i] = want;
        }
        glFinish();
        printf("%-20s %s | %d tiles: %d stale (%d of them never drawn = black), %d half new | still wrong 60 ms later: %d of %d | glFlush %.2f ms avg, %.2f max\n",
               getprogname(), glGetString(GL_RENDERER), steps, stale, black, partial, late, (steps + 7) / 8, flushSum / steps, flushMax);
        return stale || partial || late;
    }
}
