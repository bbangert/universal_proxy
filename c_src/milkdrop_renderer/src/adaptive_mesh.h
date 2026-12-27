// Licensed under the Apache License, Version 2.0.
#pragma once
#include "options.h"
#include <algorithm>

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
    void reset_window() { samples_ = 0; elapsed_ = mesh_ = 0; }

    // Keep the selected grid, but only compare trials at the same size and cadence.
    void apply_level(bool changed) {
        reset_window();
        if (changed) {
            previous_ = 0;
            done_ = false;
        }
    }

    bool sample(double dt_ms, double mesh_ms, double budget_ms) {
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
            done_ = true;
            return true;
        }
        if (mean <= budget_ms * 1.10 || cost < budget_ms * 0.30 || level_ == 2) {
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
    bool done_ = false;
};
}  // namespace md
