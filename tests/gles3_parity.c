// Native EGL pbuffer, not WebGL. Inputs and output live in a private fixture
// directory. Use the production 128-byte instance ABI and straight alpha for
// normal draws.
#include <EGL/egl.h>
#include <GLES3/gl3.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "../include/burin_instance.h"

enum { W = 160, H = 96, N = 9, NM = 11 };
static void check(int ok, const char *message) {
    if (!ok) {
        fprintf(stderr, "gles3-parity: %s\n", message);
        exit(1);
    }
}

static void *load(const char *name, size_t expected) {
    FILE *f = fopen(name, "rb");
    check(f && !fseek(f, 0, SEEK_END), name);
    long len = ftell(f);
    check(len > 0 && (expected ? (size_t)len == expected : len <= 65536), name);
    rewind(f);
    char *p = calloc((size_t)len + 1, 1);
    check(p && fread(p, 1, len, f) == (size_t)len && !ferror(f) && !fclose(f), name);
    return p;
}

static void shader(GLuint program, GLenum type, const char *file) {
    GLchar *source = load(file, 0);
    GLuint s = glCreateShader(type);
    const GLchar *code = source;
    glShaderSource(s, 1, &code, NULL);
    glCompileShader(s);
    GLint ok;
    glGetShaderiv(s, GL_COMPILE_STATUS, &ok);
    if (!ok) {
        GLchar log[4096] = {0};
        glGetShaderInfoLog(s, sizeof log, NULL, log);
        check(0, log);
    }
    glAttachShader(program, s);
    glDeleteShader(s);
    free(source);
}

static GLint uniform(GLuint program, const char *name) {
    GLint loc = glGetUniformLocation(program, name);
    check(loc >= 0, name);
    return loc;
}

static void atlas(GLuint program, int unit, const char *name, const char *size,
                  const char *path, int dim, int rgba) {
    void *data = load(path, dim * dim * (rgba ? 4u : 1u));
    GLuint texture;
    glGenTextures(1, &texture);
    glActiveTexture(GL_TEXTURE0 + unit);
    glBindTexture(GL_TEXTURE_2D, texture);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    glTexImage2D(GL_TEXTURE_2D, 0, rgba ? GL_RGBA8 : GL_R8, dim, dim, 0,
                 rgba ? GL_RGBA : GL_RED, GL_UNSIGNED_BYTE, data);
    glUniform1i(uniform(program, name), unit);
    glUniform2f(uniform(program, size), dim, dim);
    free(data);
}

// GLES3 has no base instance, so the Android host rebinds the attribute offsets per run.
static void bind_instances(GLuint base) {
    for (GLuint i = 0; i < 8; ++i) {
        const void *offset = (const void *)(uintptr_t)(base*sizeof(BurinInstance) + i*16);
        if (i == 7) glVertexAttribIPointer(i, 4, GL_UNSIGNED_INT, sizeof(BurinInstance), offset);
        else glVertexAttribPointer(i, 4, GL_FLOAT, GL_FALSE, sizeof(BurinInstance), offset);
    }
}

int main(int argc, char **argv) {
    const int multiply = argc == 2 && !strcmp(argv[1], "--multiply");
    check(argc == 1 || multiply, "usage: gles3_parity [--multiply]");
    const GLuint n = multiply ? NM : N;
    EGLDisplay d = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    if (d == EGL_NO_DISPLAY || !eglInitialize(d, NULL, NULL)) {
        fprintf(stderr, "gles3-parity: EGL initialization failed (0x%x)\n", eglGetError());
        return 1;
    }
    EGLint attributes[] = {
        EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE, EGL_OPENGL_ES3_BIT,
        EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8,
        EGL_SAMPLE_BUFFERS, 0, EGL_NONE
    };
    EGLConfig config;
    EGLint count;
    check(eglChooseConfig(d, attributes, &config, 1, &count) && count == 1, "no GLES3 config");
    EGLint dims[] = {EGL_WIDTH, W, EGL_HEIGHT, H, EGL_NONE};
    EGLSurface surface = eglCreatePbufferSurface(d, config, dims);
    EGLint version[] = {EGL_CONTEXT_CLIENT_VERSION, 3, EGL_NONE};
    EGLContext context = eglCreateContext(d, config, EGL_NO_CONTEXT, version);
    check(surface != EGL_NO_SURFACE && context != EGL_NO_CONTEXT &&
          eglMakeCurrent(d, surface, surface, context), "cannot bind EGL pbuffer");
    GLint major;
    glGetIntegerv(GL_MAJOR_VERSION, &major);
    check(major >= 3, "GLES3 required");
    printf("vendor=%s\nrenderer=%s\nversion=%s\n",
           glGetString(GL_VENDOR), glGetString(GL_RENDERER), glGetString(GL_VERSION));

    GLuint program = glCreateProgram();
    shader(program, GL_VERTEX_SHADER, "vertex.glsl");
    shader(program, GL_FRAGMENT_SHADER, "fragment.glsl");
    glLinkProgram(program);
    GLint linked;
    glGetProgramiv(program, GL_LINK_STATUS, &linked);
    if (!linked) {
        GLchar log[4096] = {0};
        glGetProgramInfoLog(program, sizeof log, NULL, log);
        check(0, log);
    }
    glUseProgram(program);
    float *p = load("params.bin", 8*sizeof(float));
    check(p[0] == W && p[1] == H && p[2] == 1024 && p[3] == 1024, "unexpected viewport");
    check(p[4] <= p[7] && p[5] <= p[7] && p[6] <= p[7], "clear color is not premultiplied");
    glViewport(0, 0, W, H);
    glUniform2f(uniform(program, "u_viewport"), W, H);
    glDisable(GL_DITHER);
    glClearColor(p[4], p[5], p[6], p[7]);
    glClear(GL_COLOR_BUFFER_BIT);
    free(p);
    atlas(program, 0, "u_glyph_atlas", "u_glyph_atlas_size", "glyph.r8", 1024, 0);
    atlas(program, 1, "u_image_atlas", "u_image_atlas_size", "image.rgba", 512, 1);

    GLuint buf;
    glGenBuffers(1, &buf);
    glBindBuffer(GL_ARRAY_BUFFER, buf);
    const size_t bytes = n*sizeof(BurinInstance);
    BurinInstance *instances = load("instances.bin", bytes);
    int multiplied[NM] = {0}, multiplied_count = 0;
    for (GLuint i = 0; i < n; ++i) {
        multiplied[i] = instances[i].kind == BURIN_INSTANCE_KIND_IMAGE &&
                        (instances[i].flags & BURIN_INSTANCE_FLAG_BLEND_MULTIPLY) != 0U;
        multiplied_count += multiplied[i];
    }
    check(multiply == (multiplied_count > 0), "fixture mode does not match multiply images");
    glBufferData(GL_ARRAY_BUFFER, bytes, instances, GL_STATIC_DRAW);
    free(instances);
    for (GLuint i = 0; i < 8; ++i) {
        glEnableVertexAttribArray(i);
        glVertexAttribDivisor(i, 1);
    }
    bind_instances(0);
    glEnable(GL_BLEND);
    glBlendFuncSeparate(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA, GL_ONE, GL_ONE_MINUS_SRC_ALPHA);
    if (!multiplied_count) {
        glDrawArraysInstanced(GL_TRIANGLES, 0, 6, (GLsizei)n);
    } else {
        // Same ordered runs and two passes as hosts/android; the shader emits premultiplied RGB.
        for (GLuint start = 0; start < n;) {
            bind_instances(start);
            if (multiplied[start]) {
                glBlendFuncSeparate(GL_DST_COLOR, GL_ONE_MINUS_SRC_ALPHA, GL_ZERO, GL_ONE);
                glDrawArraysInstanced(GL_TRIANGLES, 0, 6, 1);
                glBlendFuncSeparate(GL_ONE_MINUS_DST_ALPHA, GL_ONE, GL_ONE, GL_ONE_MINUS_SRC_ALPHA);
                glDrawArraysInstanced(GL_TRIANGLES, 0, 6, 1);
                glBlendFuncSeparate(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA, GL_ONE, GL_ONE_MINUS_SRC_ALPHA);
                start += 1;
            } else {
                GLuint end = start + 1;
                while (end < n && !multiplied[end]) end += 1;
                glDrawArraysInstanced(GL_TRIANGLES, 0, 6, (GLsizei)(end - start));
                start = end;
            }
        }
        bind_instances(0);
    }
    uint8_t pixels[H][W*4];
    glReadPixels(0, 0, W, H, GL_RGBA, GL_UNSIGNED_BYTE, pixels);
    check(glGetError() == GL_NO_ERROR, "GL error during draw/readback");
    FILE *out = fopen("gles3.rgba", "wbx");
    check(out != NULL, "cannot create gles3.rgba");
    for (int y = H-1; y >= 0; --y)
        check(fwrite(pixels[y], 1, W*4, out) == W*4, "short readback write");
    check(!fclose(out), "readback close");
    eglMakeCurrent(d, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
    eglDestroyContext(d, context);
    eglDestroySurface(d, surface);
    eglTerminate(d);
    return 0;
}
