// Software EGL comparison of ordinary and borrowed preset output.
// Licensed under the Apache License, Version 2.0.
#include "visualizer.h"
#include <EGL/egl.h>
#include <GLES2/gl2.h>
#include <cstdio>
#include <cstdlib>
#include <vector>
#include <string_view>

#define REQUIRE(condition) do { if (!(condition)) { \
    std::fprintf(stderr, "line %d failed: %s\n", __LINE__, #condition); std::exit(1); \
} } while (false)

#ifdef PROJECTM_HAS_FOLDED_FLIPS
// Inject a compiler rejection through the pinned projectM GL loader. Only
// the speculative fragment source contains the generated helper.
extern "C" decltype(&glShaderSource) glad_glShaderSource;
static decltype(&glShaderSource) original_source;
static unsigned rejected;
static void reject_folded(GLuint shader, GLsizei count, const GLchar* const* source, const GLint* lengths) {
    if (count == 1 && std::string_view(source[0]).find("pmNativeMain") != std::string_view::npos) {
        ++rejected;
        const GLchar* invalid = "#error rejected folded shader";
        original_source(shader, 1, &invalid, nullptr);
        return;
    }
    original_source(shader, count, source, lengths);
}
#endif

int main() {
    EGLDisplay display = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    REQUIRE(eglInitialize(display, nullptr, nullptr));
    EGLint attrs[] = {EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE,
                      EGL_OPENGL_ES2_BIT, EGL_NONE};
    EGLConfig config;
    EGLint count;
    REQUIRE(eglChooseConfig(display, attrs, &config, 1, &count) && count == 1);
    EGLint context_attrs[] = {EGL_CONTEXT_CLIENT_VERSION, ES_VERSION, EGL_NONE};
    EGLContext context = eglCreateContext(display, config, EGL_NO_CONTEXT, context_attrs);
    REQUIRE(eglMakeCurrent(display, EGL_NO_SURFACE, EGL_NO_SURFACE, context));

    constexpr int w = 160, h = 90;
    GLuint fbo, tex;
    glGenFramebuffers(1, &fbo);
    glGenTextures(1, &tex);
    glBindTexture(GL_TEXTURE_2D, tex);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, w, h + 17, 0, GL_RGBA, GL_UNSIGNED_BYTE, nullptr);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    auto attach = [&](GLuint id) {
        glBindFramebuffer(GL_FRAMEBUFFER, fbo);
        glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, id, 0);
        REQUIRE(glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE);
    };
    attach(tex);
    auto run = [&](bool borrow, unsigned options = 0, const char* preset = TEST_PRESET, bool direct = false,
                   bool reject_variant = false) {
        md::Visualizer vis;
        std::string err;
        REQUIRE(vis.create(err, options));
        vis.configure({w, h}, 48, 36, 60, 0.5);
#ifdef PROJECTM_HAS_FOLDED_FLIPS
        if (reject_variant) {
            original_source = glad_glShaderSource;
            rejected = 0;
            glad_glShaderSource = reject_folded;
        }
#endif
        const auto errors = vis.error_logs();
        REQUIRE(vis.preload(preset).reason.empty());
        REQUIRE(vis.activate(false, err));
        std::vector<unsigned char> pixels(w*h*4*5);
        for (int i = 0; i < 4; ++i) {
            md::Visualizer::Trial trial{17, fbo};
            auto output = vis.render(fbo, 1.0 + i / 60.0, borrow, direct ? &trial : nullptr);
            REQUIRE(trial.direct == (direct && !borrow));
            REQUIRE((output != 0) == borrow);
            attach(borrow ? output : tex);
            glReadPixels(0, trial.direct ? 17 : 0, w, h, GL_RGBA, GL_UNSIGNED_BYTE, pixels.data() + i*w*h*4);
            REQUIRE(glGetError() == GL_NO_ERROR);
            attach(tex);
        }
#ifdef PROJECTM_HAS_FOLDED_FLIPS
        if (reject_variant) {
            glad_glShaderSource = original_source;
            REQUIRE(rejected > 0);
            REQUIRE(vis.error_logs() == errors);
        } else if ((options & 8) && std::string(preset) != POINT_PRESET) REQUIRE(vis.flip_draws() == 0);
        else REQUIRE(vis.flip_draws() >= 4);
#endif
        REQUIRE(vis.preload(preset).reason.empty());
        // Switching uses the outgoing composite as the new feedback seed.
        REQUIRE(vis.activate(false, err));
        REQUIRE(vis.render(fbo, 1.08) == 0);
        attach(tex);
        glReadPixels(0, 0, w, h, GL_RGBA, GL_UNSIGNED_BYTE, pixels.data() + w*h*4*4);
        REQUIRE(glGetError() == GL_NO_ERROR);
        REQUIRE(vis.preload(preset).reason.empty());
        REQUIRE(vis.activate(true, err));
        md::Visualizer::Trial transition{0, fbo};
        REQUIRE(vis.render(fbo, 1.1, true, direct ? &transition : nullptr) == 0);
        REQUIRE(!transition.direct);
        return pixels;
    };
    auto baseline = run(false);
    REQUIRE(baseline[0] != baseline[(w - 1) * 4]); // horizontal gradient
    REQUIRE(baseline[2] != baseline[w*h*4 + 2]); // time advances
    REQUIRE(run(true) == baseline);
#ifdef PROJECTM_HAS_FEEDBACK_OPTIONS
    auto feedback = run(false, 0, FEEDBACK_PRESET);
    auto vectors = run(false, 0, VECTOR_PRESET);
#ifdef PROJECTM_HAS_DIRECT_OUTPUT
    REQUIRE(run(false, 7, FEEDBACK_PRESET, true) == feedback);
    REQUIRE(run(false, 7, VECTOR_PRESET, true) == vectors);
#endif
#ifdef PROJECTM_HAS_FOLDED_FLIPS
    REQUIRE(run(true, 15) == baseline);
    REQUIRE(run(true, 15, POINT_PRESET) == run(false, 0, POINT_PRESET));
    REQUIRE(run(true, 15, DEFAULT_WARP_PRESET) == run(false, 0, DEFAULT_WARP_PRESET));
    for (const char* fixture : {CLASSIC_PRESET, ECHO_PRESET}) {
        auto classic = run(false, 0, fixture);
        auto native = run(true, 15, fixture);
#ifdef PROJECTM_HAS_CLASSIC_DIRECT
        auto direct = run(false, 511, fixture, true);
        run(true, 255, fixture, true); // feature disabled
        run(true, 256, fixture, true); // post-composite flip still required
#endif
        // The classic renderer randomizes corner tints. Check orientation
        // using the asymmetric bright and dark regions away from the edges.
        REQUIRE(classic[0] != classic[(h - 1) * w * 4]);
        for (int frame = 0; frame < 5; ++frame)
            for (int y : {10, 45, 80})
                for (int x : {10, 80, 150})
                    for (int c = 0; c < 2; ++c) {
                        int i = ((frame * h + y) * w + x) * 4 + c;
                        REQUIRE((classic[i] > 127) == (native[i] > 127));
#ifdef PROJECTM_HAS_CLASSIC_DIRECT
                        REQUIRE((native[i] > 127) == (direct[i] > 127));
#endif
                    }
    }
    REQUIRE(run(true, 15, FEEDBACK_PRESET) == feedback);
    REQUIRE(run(true, 15, FEEDBACK_PRESET, false, true) == feedback);
    REQUIRE(run(true, 15, VECTOR_PRESET) == vectors);
    REQUIRE(run(false, 15, FEEDBACK_PRESET, true) == feedback);
    REQUIRE(run(false, 15, VECTOR_PRESET, true) == vectors);
#endif
#ifdef PROJECTM_HAS_MESH_ARITHMETIC
    for (const char* fixture : {ARITHMETIC_PRESET, ARITHMETIC_FALLBACK_PRESET, MESH_MATH_PRESET}) {
        const auto reference = run(true, 31, fixture);
        REQUIRE(reference != feedback);
        REQUIRE(run(true, 63, fixture) == reference);
        REQUIRE(run(false, 63, fixture, true) == reference);
#ifdef PROJECTM_HAS_MESH_INVARIANTS
        REQUIRE(run(true, 127, fixture) == reference);
        REQUIRE(run(false, 127, fixture, true) == reference);
#endif
#ifdef PROJECTM_HAS_MESH_MATH
        REQUIRE(run(true, 191, fixture) == reference);
        REQUIRE(run(true, 255, fixture) == reference);
        REQUIRE(run(false, 255, fixture, true) == reference);
#ifdef PROJECTM_HAS_NEON_MESH
        REQUIRE(run(true, 1023, fixture) == reference);
        REQUIRE(run(false, 1023, fixture, true) == reference);
#endif
#endif
    }
#endif
#ifdef PROJECTM_HAS_TILE_DISCARD
    // Direct requested, borrowed texture expected. A recycled scanout
    // buffer has no defined history for pixels killed by clip().
    const auto clipped = run(true, 15, CLIP_PRESET);
    REQUIRE(run(false, 0, CLIP_PRESET) == clipped);
    REQUIRE(run(true, 31, CLIP_PRESET) == clipped);
    REQUIRE(run(true, 31, CLIP_PRESET, true) == clipped);
    // Even a full-writing composite must be retained for the next warp.
    // The red bias accumulates where the warp discards after the swap.
    const auto warp_clip = run(false, 0, WARP_CLIP_PRESET);
    REQUIRE(run(true, 31, WARP_CLIP_PRESET, true) == warp_clip);
#ifdef PROJECTM_HAS_MESH_ARITHMETIC
    REQUIRE(run(true, 63, WARP_CLIP_PRESET, true) == warp_clip);
#endif
    const auto point = run(false, 0, POINT_PRESET);
#ifdef PROJECTM_HAS_CLASSIC_DIRECT
    run(true, 511, CLASSIC_WARP_CLIP_PRESET, true);
    REQUIRE(run(true, 511, POINT_PRESET, true) == point);
    REQUIRE(run(true, 511, CLIP_PRESET, true) == clipped);
    REQUIRE(run(true, 511, WARP_CLIP_PRESET, true) == warp_clip);
#endif
    REQUIRE(run(true, 15, POINT_PRESET, true) == point);
    REQUIRE(run(true, 31, POINT_PRESET, true) == point);
#ifdef PROJECTM_HAS_MESH_ARITHMETIC
    REQUIRE(run(true, 63, POINT_PRESET, true) == point);
#endif
    for (const char* fixture : {FEEDBACK_PRESET, VECTOR_PRESET, DEFAULT_WARP_PRESET}) {
        const auto reference = run(true, 15, fixture);
        REQUIRE(run(true, 31, fixture) == reference);
        REQUIRE(run(false, 31, fixture, true) == run(false, 15, fixture, true));
    }
#endif
    REQUIRE(feedback != vectors);
    REQUIRE(feedback[2] != feedback[w*h*4 + 2]); // reads prior feedback
    for (unsigned mask : {1u, 2u, 4u, 7u}) {
        REQUIRE(run(true, mask, FEEDBACK_PRESET) == feedback);
        REQUIRE(run(true, mask, VECTOR_PRESET) == vectors);
    }
#endif
    glDeleteFramebuffers(1, &fbo);
    glDeleteTextures(1, &tex);
    eglMakeCurrent(display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
    eglDestroyContext(display, context);
    eglTerminate(display);
    std::puts("OK");
}
