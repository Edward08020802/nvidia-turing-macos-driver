// gltess: headless OpenGL 4.1 tessellation check (no window). Draws two patches (indexed, GL_UNSIGNED_SHORT) into a
// 64x64 offscreen framebuffer and prints an 8x8 grid of the resulting colors, for:
//   ref  - the same triangles without tessellation (vertex color from the attribute)
//   A    - tessellated, color from the vertex attribute (stage-in fetch -> VS -> TCS -> TES -> FS)
//   B    - tessellated, color made in the TCS from gl_InvocationID (TCS -> TES -> FS only)
//   C    - tessellated, color = gl_TessCoord in the TES (TES -> FS only)
// The vertex layout copies Unigine's: a half4 color and a float2 position in one 16-byte vertex.
// Run on the T2000 with DYLD_INSERT_LIBRARIES=/usr/local/lib/libgpuprefer.dylib (it picks the NVIDIA renderer).
// Correct result (2026-11-20 18:32 install): A equals ref (+-1 in a channel), B equals C (the gl_TessCoord gradient).
// All black = zero control points (misaligned stage-in bindings not moved); A with only a blue ramp = packed layout.
// Build: clang -arch x86_64 -O1 -framework OpenGL -framework Foundation tools/gpuprefer/gltess.m -o build/gpuprefer/gltess
#import <Foundation/Foundation.h>
#import <OpenGL/OpenGL.h>
#import <OpenGL/gl3.h>
#include <stdio.h>
#include <string.h>

static GLuint sh(GLenum t, const char *src) {
    GLuint s = glCreateShader(t); glShaderSource(s, 1, &src, NULL); glCompileShader(s);
    GLint ok = 0; glGetShaderiv(s, GL_COMPILE_STATUS, &ok);
    if (!ok) { char l[2048]; glGetShaderInfoLog(s, sizeof l, NULL, l); fprintf(stderr, "shader: %s\n", l); }
    return s;
}
static GLuint prog(const char *vs, const char *tcs, const char *tes, const char *fs) {
    GLuint p = glCreateProgram();
    glAttachShader(p, sh(GL_VERTEX_SHADER, vs));
    if (tcs) glAttachShader(p, sh(GL_TESS_CONTROL_SHADER, tcs));
    if (tes) glAttachShader(p, sh(GL_TESS_EVALUATION_SHADER, tes));
    glAttachShader(p, sh(GL_FRAGMENT_SHADER, fs));
    glBindAttribLocation(p, 0, "color"); glBindAttribLocation(p, 1, "pos");
    glLinkProgram(p);
    GLint ok = 0; glGetProgramiv(p, GL_LINK_STATUS, &ok);
    if (!ok) { char l[2048]; glGetProgramInfoLog(p, sizeof l, NULL, l); fprintf(stderr, "link: %s\n", l); }
    return p;
}

static const char *VS = "#version 410\nin vec4 color; in vec2 pos; out vec4 vcol; out vec2 vpos;\n"
    "void main() { vcol = color; vpos = pos; gl_Position = vec4(pos, 0.0, 1.0); }\n";
static const char *FS = "#version 410\nin vec4 fcol; out vec4 o; void main() { o = fcol; }\n";
static const char *VSREF = "#version 410\nin vec4 color; in vec2 pos; out vec4 fcol;\n"
    "void main() { fcol = color; gl_Position = vec4(pos, 0.0, 1.0); }\n";
static const char *TCS_A = "#version 410\nlayout(vertices = 3) out; in vec4 vcol[]; in vec2 vpos[]; out vec4 tcol[]; out vec2 tpos[];\n"
    "void main() { tcol[gl_InvocationID] = vcol[gl_InvocationID]; tpos[gl_InvocationID] = vpos[gl_InvocationID];\n"
    "  if (gl_InvocationID == 0) { gl_TessLevelOuter[0] = 2.0; gl_TessLevelOuter[1] = 2.0; gl_TessLevelOuter[2] = 2.0; gl_TessLevelInner[0] = 2.0; } }\n";
static const char *TCS_B = "#version 410\nlayout(vertices = 3) out; in vec4 vcol[]; in vec2 vpos[]; out vec4 tcol[]; out vec2 tpos[];\n"
    "void main() { tcol[gl_InvocationID] = vec4(gl_InvocationID == 0, gl_InvocationID == 1, gl_InvocationID == 2, 1.0);\n"
    "  tpos[gl_InvocationID] = vpos[gl_InvocationID];\n"
    "  if (gl_InvocationID == 0) { gl_TessLevelOuter[0] = 2.0; gl_TessLevelOuter[1] = 2.0; gl_TessLevelOuter[2] = 2.0; gl_TessLevelInner[0] = 2.0; } }\n";
static const char *TES_AB = "#version 410\nlayout(triangles, equal_spacing, ccw) in; in vec4 tcol[]; in vec2 tpos[]; out vec4 fcol;\n"
    "void main() { vec3 b = gl_TessCoord; fcol = b.x * tcol[0] + b.y * tcol[1] + b.z * tcol[2];\n"
    "  gl_Position = vec4(b.x * tpos[0] + b.y * tpos[1] + b.z * tpos[2], 0.0, 1.0); }\n";
static const char *TES_C = "#version 410\nlayout(triangles, equal_spacing, ccw) in; in vec4 tcol[]; in vec2 tpos[]; out vec4 fcol;\n"
    "void main() { vec3 b = gl_TessCoord; fcol = vec4(b, 1.0);\n"
    "  gl_Position = vec4(b.x * tpos[0] + b.y * tpos[1] + b.z * tpos[2], 0.0, 1.0); }\n";

typedef struct { __fp16 c[4]; float p[2]; } V;

static size_t gIbOff = 4;
static void grid(const char *name, GLuint p, int patches) {
    glClearColor(0, 0, 0, 0); glClear(GL_COLOR_BUFFER_BIT);
    glUseProgram(p);
    if (patches) { glPatchParameteri(GL_PATCH_VERTICES, 3); glDrawElements(GL_PATCHES, 6, GL_UNSIGNED_SHORT, (void *)(uintptr_t)gIbOff); }
    else glDrawElements(GL_TRIANGLES, 6, GL_UNSIGNED_SHORT, (void *)(uintptr_t)gIbOff);
    glFinish();
    static uint8_t px[64 * 64 * 4]; glReadPixels(0, 0, 64, 64, GL_RGBA, GL_UNSIGNED_BYTE, px);
    printf("%s (GL error 0x%x)\n", name, glGetError());
    for (int y = 7; y >= 0; y--) {
        printf("  ");
        for (int x = 0; x < 8; x++) { const uint8_t *q = px + ((y * 8 + 4) * 64 + x * 8 + 4) * 4; printf(" %02x%02x%02x", q[0], q[1], q[2]); }
        printf("\n");
    }
}

int main(void) {
    @autoreleasepool {
        CGLPixelFormatAttribute a[] = { kCGLPFAOpenGLProfile, (CGLPixelFormatAttribute)kCGLOGLPVersion_GL4_Core, kCGLPFAAccelerated, 0 };
        CGLPixelFormatObj pf = NULL; GLint n = 0;
        if (CGLChoosePixelFormat(a, &pf, &n) || !pf) { fprintf(stderr, "no pixel format\n"); return 1; }
        CGLContextObj ctx = NULL; CGLCreateContext(pf, NULL, &ctx); CGLSetCurrentContext(ctx);
        printf("renderer: %s | %s\n", glGetString(GL_RENDERER), glGetString(GL_VERSION));
        GLuint fbo, rb; glGenFramebuffers(1, &fbo); glBindFramebuffer(GL_FRAMEBUFFER, fbo);
        glGenRenderbuffers(1, &rb); glBindRenderbuffer(GL_RENDERBUFFER, rb); glRenderbufferStorage(GL_RENDERBUFFER, GL_RGBA8, 64, 64);
        glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, rb); glViewport(0, 0, 64, 64);
        // 5 vertices; vertex 0 is never used (indices start at element 2, offset 4 bytes, like a draw with a first index)
        V v[5] = { {{0,0,0,1},{0,0}}, {{1,0,0,1},{-1,-1}}, {{0,1,0,1},{1,-1}}, {{0,0,1,1},{1,1}}, {{1,1,1,1},{-1,1}} };
        uint16_t idx[8] = { 9, 9, 1, 2, 3, 1, 3, 4 };
        // GLTESS_IB0=1: indices start at byte 0 (no first-index offset); GLTESS_SPLIT=1: color and position in two
        // buffers, each attribute at offset 0 (Apple GL otherwise binds one buffer twice, at offsets 0 and 8)
        if (getenv("GLTESS_IB0")) { memmove(idx, idx + 2, 6 * sizeof idx[0]); gIbOff = 0; }
        GLuint vao, vb, ib; glGenVertexArrays(1, &vao); glBindVertexArray(vao);
        glGenBuffers(1, &vb); glBindBuffer(GL_ARRAY_BUFFER, vb); glBufferData(GL_ARRAY_BUFFER, sizeof v, v, GL_STATIC_DRAW);
        glGenBuffers(1, &ib); glBindBuffer(GL_ELEMENT_ARRAY_BUFFER, ib); glBufferData(GL_ELEMENT_ARRAY_BUFFER, sizeof idx, idx, GL_STATIC_DRAW);
        if (getenv("GLTESS_SPLIT")) {
            __fp16 col[5][4]; float pos[5][2];
            for (int i = 0; i < 5; i++) { memcpy(col[i], v[i].c, sizeof col[i]); memcpy(pos[i], v[i].p, sizeof pos[i]); }
            GLuint vc, vp; glGenBuffers(1, &vc); glGenBuffers(1, &vp);
            glBindBuffer(GL_ARRAY_BUFFER, vc); glBufferData(GL_ARRAY_BUFFER, sizeof col, col, GL_STATIC_DRAW);
            glVertexAttribPointer(0, 4, GL_HALF_FLOAT, GL_FALSE, 0, (void *)0); glEnableVertexAttribArray(0);
            glBindBuffer(GL_ARRAY_BUFFER, vp); glBufferData(GL_ARRAY_BUFFER, sizeof pos, pos, GL_STATIC_DRAW);
            glVertexAttribPointer(1, 2, GL_FLOAT, GL_FALSE, 0, (void *)0); glEnableVertexAttribArray(1);
        } else {
            glVertexAttribPointer(0, 4, GL_HALF_FLOAT, GL_FALSE, sizeof(V), (void *)0); glEnableVertexAttribArray(0);
            glVertexAttribPointer(1, 2, GL_FLOAT, GL_FALSE, sizeof(V), (void *)8); glEnableVertexAttribArray(1);
        }
        grid("ref (no tessellation)", prog(VSREF, NULL, NULL, FS), 0);
        grid("A (attribute color through all stages)", prog(VS, TCS_A, TES_AB, FS), 1);
        grid("B (TCS-made color)", prog(VS, TCS_B, TES_AB, FS), 1);
        grid("C (TES gl_TessCoord color)", prog(VS, TCS_A, TES_C, FS), 1);
    }
    return 0;
}
