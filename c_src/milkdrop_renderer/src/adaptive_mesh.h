// Licensed under the Apache License, Version 2.0.
#pragma once
#include "options.h"
#include <algorithm>
#include <cmath>

namespace md {

// The caller resets at activation and feeds only steady, presented frames.
// Compare adjacent trials at the same resolution and presentation rate.
class AdaptiveMesh {
public:
    // Restore only the selected grid. Measurements and trial comparisons
    // belong to the previous activation, even for the same preset.
    static AdaptiveMesh start(int width) {
        AdaptiveMesh mesh;
        for (int i = 0; i < 3; ++i)
            if (sizes_[i].width == width) mesh.level_ = i;
        return mesh;
    }
    Resolution size() const { return sizes_[level_]; }
    void reset_window() {
        samples_ = gpu_samples_ = 0;
        elapsed_ = mesh_ = gpu_ = 0;
    }

    bool probing() const { return probing_; }
    bool wants_refinement() const { return done_ && level_ > 0 && !checked_; }

    // Once the downward search ends, measure spare time at this level.
    // Probe at most one finer grid. A single missed slot rejects the probe.
    bool refine(double mesh_ms, double gpu_ms, double budget_ms, bool late) {
        if (probing_) {
            if (late || ++samples_ == 30) {
                probing_ = false;
                reset_window();
                if (late) ++level_;
            }
            return late;
        }
        if (!wants_refinement()) return false;
        if (late || !std::isfinite(mesh_ms) || mesh_ms < 0) {
            checked_ = true;
            reset_window();
            return false;
        }
        mesh_ += mesh_ms;
        if (gpu_ms > 0 && std::isfinite(gpu_ms)) {
            gpu_ += gpu_ms;
            ++gpu_samples_;
        }
        if (++samples_ < 30) return false;
        checked_ = true;
        const double ratio = double(sizes_[level_ - 1].area()) / size().area();
        // Budget for the extra vertices and keep 10% for frame-to-frame variation.
        probing_ = gpu_samples_ >= 24 &&
                   gpu_ / gpu_samples_ + (ratio - 1) * mesh_ / samples_ < 0.90 * budget_ms;
        reset_window();
        if (probing_) --level_;
        return probing_;
    }

    // Keep the selected grid, but only compare trials at the same size and cadence.
    void apply_level(bool changed) {
        reset_window();
        if (changed) {
            checked_ = probing_ = false;
            previous_ = 0;
            done_ = false;
        }
    }

    bool sample(double dt_ms, double mesh_ms, double budget_ms, bool reuse_invariants = false) {
        if (done_ || dt_ms <= 0 || budget_ms <= 0) return false;
        elapsed_ += std::min(dt_ms, 3 * budget_ms);
        mesh_ += std::min(mesh_ms, 2 * budget_ms);
        if (++samples_ < 30) return false;
        const double mean = elapsed_ / samples_;
        const double cost = mesh_ / samples_;
        reset_window();
        // Keep detail unless the trial saved at least 5% in presented time.
        if (previous_ > 0 && mean > previous_ * 0.95) {
            --level_;
            checked_ = true;  // already measured the finer grid here
            done_ = true;
            return true;
        }
        // Hoisting frame work can put a CPU-limited full grid below the
        // usual 30% threshold at high refresh. Allow one finer-to-coarser
        // trial there. The same measured 5% improvement is still required.
        const bool high_rate = reuse_invariants && level_ == 0 && budget_ms <= 10.1;
        const double min_cost = high_rate ? 0.15 : 0.30;
        if (mean <= budget_ms * 1.10 || cost < budget_ms * min_cost || level_ == 2) {
            done_ = true;
            return false;
        }
        previous_ = mean;
        ++level_;
        return true;
    }
private:
    static constexpr Resolution sizes_[] = {{48,36}, {32,24}, {24,18}};
    int level_ = 0, samples_ = 0;
    double elapsed_ = 0, mesh_ = 0, previous_ = 0;
    int gpu_samples_ = 0;
    double gpu_ = 0;
    bool done_ = false, checked_ = false, probing_ = false;
};
}  // namespace md
