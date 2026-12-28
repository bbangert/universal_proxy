// Licensed under the Apache License, Version 2.0.
// Run against the verification build on AArch64. No display or PCM is required.
#include <PerFrameContext.hpp>
#include <PerPixelContext.hpp>
#include <PerPixelWarp.hpp>
#include <cstdio>
#include <cstdlib>

#ifndef PROJECTM_NEON_PAIR
#error "MILKDROP_VERIFY_NEON needs AArch64, GLES3 and the FP64 evaluator"
#endif

using namespace libprojectM::MilkdropPreset;

#define CHECK(expr) do { if (!(expr)) { std::fprintf(stderr, "failed at line %d\n", __LINE__); std::abort(); } } while (false)

int main() {
    PerFrameContext frame(nullptr, nullptr);
    frame.RegisterBuiltinVariables();
    for (auto p : {frame.zoom, frame.zoomexp, frame.sx, frame.sy}) *p = 1.0;
    for (auto p : {frame.rot, frame.warp, frame.cx, frame.cy, frame.dx, frame.dy}) *p = 0.0;
    for (const char* expression : {"dx=carry;carry=x;", "carry=carry+y;dy=carry;",
                                   "dx=if(x,y,carry);carry=y;", "dx=rand(5);"}) {
        PerPixelContext ctx(nullptr, nullptr);
        ctx.RegisterBuiltinVariables();
        ctx.CompilePerPixelCode(expression, true, true, true, true);
        ctx.BeginMesh();
        CHECK(!ctx.BeginPairs(frame));
    }
    for (bool split : {false, true}) {
        PerPixelContext ctx(nullptr, nullptr);
        ctx.RegisterBuiltinVariables();
        ctx.CompilePerPixelCode(
            "a=sin(time);u=x-y;v=sqr(u);s=sqrt(-v);"
            "dx=if(above(x,y),min(s,x),max(s,y))+a;dy=atan(y/x);"
            "rot=cos(rad)*sin(ang);zoom=zoom+abs(u)*0.1;"
            "sx=below(x,y);sy=equal(x,y);cx=x;cy=y;warp=rad*ang;",
            true, split, true, true);
        for (int f = 0; f < 3; ++f) {
            *ctx.time = 0.3 * f;
            *frame.zoom = 1.0 + f;
            ctx.BeginMesh();
            CHECK(ctx.BeginPairs(frame));
            for (int i = -128; i <= 128; ++i) {
                const float x = i / 128.0f;
                const float input[2][4] = {{x, -x, 0.25f, x}, {0.000001f, x, x, 0.75f}};
                WarpVertexParameters out[2];
                ctx.ExecutePair(input, out); // verifier checks all doubles before narrowing
                CHECK(out[0].cx == x && out[1].cy == x);
                CHECK(out[1].dy == 0.0f);
                CHECK(out[0].zoom == float(*frame.zoom + std::abs(2.0 * x) * 0.1));
            }
        }
    }
    std::puts("NEON pair checks passed");
}
