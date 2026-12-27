// Licensed under the Apache License, Version 2.0.
#pragma once

#include <algorithm>
#include <cstdint>
#include <vector>

namespace md {

// Nearest-rank percentiles over a bounded sample of real DRM flip intervals.
// Report the sample count so long reporting periods cannot silently truncate.
struct FlipSamples {
    std::vector<int64_t> us;
    void add(int64_t dt) {
        if (dt > 0 && us.size() < 32768) us.push_back(dt);
    }
    void sort() { std::sort(us.begin(), us.end()); }
    double percentile_ms(unsigned p) const {
        if (us.empty() || p == 0 || p > 100) return 0;
        return us[(us.size() * p - 1) / 100] / 1000.0;
    }
};

}  // namespace md
