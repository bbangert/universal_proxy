#include "cost_guard.h"
#include "frame_pacer.h"

#include <algorithm>
#include <cmath>
#include <numeric>

namespace md {

void CompositeProbe::start(bool eligible) {
    if (eligible && !blocked_ && !depth_) {
        depth_ = 1;
        testing_ = true;
    }
}

void CompositeProbe::sample(int64_t dt, int64_t period, int interval, bool usable, bool can_grow) {
    if (!depth_) return;
    if (!usable) {
        *this = {};
        blocked_ = true;
        return;
    }
    if (dt <= 0) return;
    if (settle_ > 0) {
        --settle_;
        return;
    }
    elapsed_ += dt;
    ++frames_;
    if (FramePacer::late_flip(dt, period, interval)) ++late_;
    // Abort overload early. Keep monitoring accepted sizes as the music changes.
    const bool overloaded = late_ >= 3 && late_ * 10 > frames_;
    if (elapsed_ < 2000000 && !overloaded) return;
    if (overloaded || late_ * 50 > frames_ || frames_ * period * interval < 0.98 * elapsed_) {
        --depth_;
        blocked_ = true;
        testing_ = false;
    } else if (testing_) {
        if (can_grow && !late_) ++depth_;
        else testing_ = false;
    }
    frames_ = late_ = 0;
    elapsed_ = 0;
}

CostGuard::CostGuard(Config config) : config_(config) {
    if (config_.rungs == 0) config_.rungs = 1;
    if (config_.start_interval < 1) config_.start_interval = 1;
    if (config_.refresh_hz <= 1) config_.refresh_aware = false;
    if (config_.window_frames < 2) config_.window_frames = 2;
    const int i0 = config_.start_interval;
    if (i0 == 1) {
        auto count = std::clamp(config_.full_rate_rungs, size_t{1}, config_.rungs);
        for (size_t r = 0; r < count; ++r) levels_.push_back({r, 1, 0});
    }
    for (size_t r = 0; r < config_.rungs; r++) levels_.push_back({r, i0 == 1 ? 2 : i0, 0});
    config_.start_rung = std::min(config_.start_rung, config_.rungs - 1);
    level_ = config_.start_rung;
    apply_floors();
}

void CostGuard::apply_floors() {
    double target = config_.min_fps;
    if (config_.refresh_hz > 0)
        target = std::min(target, config_.refresh_hz / config_.start_interval);
    const double floor = target - MIN_FPS_SLACK;
    const bool half_rate_holds = config_.refresh_hz / 2 >= floor;
    for (GuardLevel& l : levels_) {
        if (l.interval == 1 && !config_.refresh_aware)
            l.min_fps = half_rate_holds ? std::max(0.9 * config_.refresh_hz, floor) : floor;
        else
            l.min_fps = floor;
    }
}

bool CostGuard::reachable(size_t level) const {
    const GuardLevel& l = levels_[level];
    return l.rung >= rung_floor_ &&
           (l.interval == 1 || config_.refresh_hz <= 0 || config_.refresh_hz / l.interval >= l.min_fps);
}

size_t CostGuard::reachable_from(size_t level) const {
    while (level < levels_.size() && !reachable(level)) level++;
    return level;
}

size_t CostGuard::clamp_to_floor(size_t level) const {
    while (level + 1 < levels_.size() && levels_[level].rung < rung_floor_) level++;
    return level;
}

size_t CostGuard::begin(const std::string& file, size_t hint_rung) {
    probing_ = false;
    blocked_ = 0;
    hint_rung = std::max(hint_rung, config_.start_rung);
    file_ = file;
    detached_ = false;
    resettle();
    last_fps_ = -1;
    auto it = settled_.find(file);
    size_t level = 0;
    if (it != settled_.end()) {
        level = it->second.level;
    } else {
        while (level + 1 < levels_.size() && levels_[level].rung < hint_rung) level++;
    }
    level = clamp_to_floor(level);
    // No reachable level from here: keep it, its first window skips.
    const size_t usable = reachable_from(level);
    level_ = usable < levels_.size() ? usable : level;
    return level_;
}

bool CostGuard::has_choice() const {
    auto it = settled_.find(file_);
    return !detached_ && it != settled_.end() && it->second.level == level_;
}

int CostGuard::cached_mesh_width() const {
    return has_choice() ? settled_.at(file_).mesh_width : 0;
}

void CostGuard::resettle() {
    pixel_times_.clear();
    probe_gpu_ = 0;
    probe_samples_ = 0;
    dense_samples_ = 0;
    settle_left_ = config_.settle_frames;
    window_.clear();
    elapsed_us_ = 0;
    late_ = 0;
    streak_ = 0;
}

// Only shorten an initial trial. Keep the normal confirmation windows
// for a cached choice, after a pass, and at the last playable level.
bool CostGuard::overloaded(int64_t period_us) const {
    const size_t n = window_.size();
    const int interval = current().interval;
    if (streak_ != 0 || (n != 30 && !(n == 90 && interval == 2))) return false;
    if (has_choice() || reachable_from(level_ + 1) == levels_.size()) return false;

    // Reject gross overload after 30 flips. At half refresh also check
    // for less severe but sustained misses after 90. A single burst
    // around a sample boundary must not force a smaller render target.
    const size_t per_third = interval == 1 ? 5 : (n == 30 ? 2 : 1);
    if (late_ < std::max(3 * per_third, size_t{5})) return false;
    const size_t third = n / 3;
    for (size_t start = 0; start < n; start += third) {
        size_t misses = 0;
        for (size_t i = start; i < start + third; ++i)
            if (FramePacer::late_flip(window_[i], period_us, interval)) ++misses;
        if (misses < per_third) return false;
    }
    return true;
}

bool CostGuard::wants_gpu_sample() const {
    return !config_.pixels.empty() && config_.fast_selection && config_.refresh_aware &&
           !file_.empty() && !settle_left_ && !streak_ &&
           window_.size() < (current().interval == 1 ? 30u : 90u) && !has_choice();
}

// Only bypass levels that look too expensive even under optimistic scaling.
// Discount CPU mesh time, use the lower quartile to resist stalls, and
// assume all remaining work scales with pixels (no extra cost for upsizing).
size_t CostGuard::predict_next() {
    size_t next = reachable_from(level_ + 1);
    if (config_.pixels.size() != config_.rungs || pixel_times_.size() < 24 ||
        pixel_times_.size() * 5 < window_.size() * 4) return next;
    auto& times = pixel_times_;
    auto q = times.begin() + times.size() / 4;
    std::nth_element(times.begin(), q, times.end());
    const double pixels = config_.pixels[current().rung];
    while (next < levels_.size()) {
        const auto& candidate = levels_[next];
        const double scale = std::min(1.0, config_.pixels[candidate.rung] / pixels);
        const double budget = 1000.0 * candidate.interval / config_.refresh_hz;
        if (*q * scale <= 1.10 * budget) break;
        const size_t following = reachable_from(next + 1);
        if (following == levels_.size()) break;  // always measure the last playable level
        next = following;
    }
    return next;
}

CostGuard::Verdict CostGuard::on_flip(int64_t interval_us, bool measurable, int mesh_width,
                                      double gpu_ms, double mesh_ms, bool cool) {
    if (file_.empty()) return Verdict::None;
    if (!measurable) {
        // A blend in progress: the clean measurement restarts after it.
        resettle();
        return Verdict::None;
    }
    if (settle_left_ > 0) {
        settle_left_--;
        return Verdict::None;
    }
    if (interval_us <= 0) return Verdict::None;
    window_.push_back(interval_us);
    if (config_.refresh_aware) {
        const int interval = current().interval;
        const double target = config_.refresh_hz / interval;
        elapsed_us_ += interval_us;
        // Avoid an extra trial for light meshes and half-rate playback.
        // Require at least half a 30-frame probe with a dense grid costing
        // 8% of a refresh period, even if a few frames stalled.
        if (config_.fine_rung && interval == 1 && mesh_width == 48 &&
            std::isfinite(mesh_ms) && mesh_ms >= 80.0 / target && dense_samples_ < 15)
            ++dense_samples_;
        const auto period = std::llround(1e6 / config_.refresh_hz);
        if (FramePacer::late_flip(interval_us, period, interval)) ++late_;
        if (config_.probe_resolution && interval == config_.start_interval) {
            if (probing_ && (late_ || !cool)) {
                // The accepted level and mesh stay cached throughout a trial.
                probing_ = false;
                blocked_ = ++level_;
                resettle();
                return Verdict::StepDown;
            }
            if (gpu_ms > 0 && std::isfinite(gpu_ms)) {
                probe_gpu_ += gpu_ms;
                ++probe_samples_;
            }
        }
        if (!config_.pixels.empty() && !streak_ && window_.size() <= 90 &&
            gpu_ms > 0 && std::isfinite(gpu_ms) && mesh_ms >= 0 && std::isfinite(mesh_ms))
            pixel_times_.push_back(std::max(0.0, gpu_ms - mesh_ms));
        if (config_.fast_selection && overloaded(period)) {
            last_fps_ = 1e6 * window_.size() / elapsed_us_;
            return decide(false, 0, !config_.pixels.empty());
        }
        // Preserve the quick full-rate rejection for grossly overloaded
        // presets. Drop one hitch for this shortcut only.
        if (interval == 1 && window_.size() == static_cast<size_t>(config_.window_frames) &&
            reachable_from(level_ + 1) < levels_.size()) {
            const auto worst = *std::max_element(window_.begin(), window_.end());
            const double fps = 1e6 * (window_.size() - 1) / (elapsed_us_ - worst);
            if (fps < 0.90 * target) {
                // The predictor times every frame for the first 30 flips.
                // Only reject early if overload persists at normal sampling.
                // Keep all flips in the regular two-second cadence checks.
                if (config_.sample_gpu && config_.fast_selection && !streak_ &&
                    !has_choice() && pixel_times_.size() >= 24 && window_.size() >= 60) {
                    const auto tail = window_.begin() + 30;
                    const auto sum = std::accumulate(tail, window_.end(), int64_t{0});
                    const auto hitch = *std::max_element(tail, window_.end());
                    const double recent = 1e6 * (window_.size() - 31) / (sum - hitch);
                    if (recent >= 0.98 * target) return Verdict::None;
                }
                last_fps_ = fps;
                return decide(false);
            }
        }
        if (elapsed_us_ < 2000000) return Verdict::None;
        last_fps_ = 1e6 * window_.size() / elapsed_us_;
        const bool cadence = last_fps_ >= 0.98 * target && 50 * late_ <= window_.size();
        // Irregular presentation alone must never eject the last
        // playable size, including when the user's floor rules out half rate.
        const bool last = reachable_from(level_ + 1) == levels_.size();
        const bool pass = last_fps_ >= current().min_fps && (last || cadence);
        const bool candidate = config_.probe_resolution && !probing_ && !detached_ && cool &&
            interval == config_.start_interval && !rung_floor_ && level_ > blocked_ &&
            levels_[level_ - 1].interval == interval &&
            config_.pixels.size() == config_.rungs && pass && streak_ == 1 && late_ == 0 &&
            probe_samples_ >= 5 && probe_gpu_ / probe_samples_ * config_.pixels[current().rung - 1] <
                0.98 * (1000.0 / target) * config_.pixels[current().rung];
        probe_gpu_ = 0;
        probe_samples_ = 0;
        window_.clear();
        elapsed_us_ = 0;
        late_ = 0;
        const int sign = pass ? 1 : -1;
        if (streak_ != sign) {
            streak_ = sign;
            return Verdict::None;
        }
        auto verdict = decide(pass, mesh_width);
        if (candidate) {
            --level_;
            probing_ = true;
            resettle();
            return Verdict::StepUp;
        }
        return verdict;
    }
    if (window_.size() < static_cast<size_t>(config_.window_frames)) return Verdict::None;

    // Mean interval with the single worst one dropped (one hitch is not a
    // trend; the window is long enough for the rest).
    int64_t sum = 0, worst = 0;
    for (int64_t v : window_) {
        sum += v;
        worst = std::max(worst, v);
    }
    const double mean_us =
        static_cast<double>(sum - worst) / static_cast<double>(window_.size() - 1);
    window_.clear();
    const double fps = mean_us > 0 ? 1e6 / mean_us : 0;
    last_fps_ = fps;
    return decide(fps >= current().min_fps, mesh_width);
}

CostGuard::Verdict CostGuard::decide(bool pass, int mesh_width, bool predict) {
    if (!detached_) fps_[file_] = last_fps_;
    if (pass) {
        probing_ = false;
        if (!detached_) settled_[file_] = {level_, mesh_width};
        return Verdict::Accept;
    }
    size_t next = predict ? predict_next() : reachable_from(level_ + 1);
    if (config_.fine_rung && next < levels_.size() && levels_[next].rung == config_.fine_rung &&
        (levels_[next].interval != 1 || dense_samples_ < 15)) {
        const auto following = reachable_from(next + 1);
        if (following < levels_.size()) next = following;
    }
    // Skip probe-only resolutions when crossing into half refresh.
    if (next < levels_.size() && levels_[next].interval != current().interval) {
        while (next < levels_.size() && levels_[next].rung < config_.start_rung) ++next;
    }
    if (next >= levels_.size()) {
        if (!detached_) settled_.erase(file_);
        file_.clear();
        return Verdict::Skip;
    }
    if (has_choice()) blocked_ = std::max(blocked_, level_ + 1);
    probing_ = false;
    level_ = next;
    if (!detached_) {
        if (config_.refresh_aware) settled_.erase(file_);
        else settled_[file_] = {level_, 0};
    }
    resettle();
    return Verdict::StepDown;
}

CostGuard::Verdict CostGuard::set_min_fps(double min_fps) {
    if (min_fps == config_.min_fps) return Verdict::None;
    config_.min_fps = min_fps;
    apply_floors();
    settled_.clear();
    if (file_.empty()) return Verdict::None;
    resettle();
    if (reachable(level_)) return Verdict::None;
    // The levels below share its interval: none of them can either.
    file_.clear();
    return Verdict::Skip;
}

bool CostGuard::set_rung_floor(size_t rung) {
    rung_floor_ = std::min(rung, config_.rungs - 1);
    size_t clamped = clamp_to_floor(level_);
    if (clamped == level_) return false;
    probing_ = false;
    level_ = clamped;
    if (!config_.refresh_aware && !file_.empty() && !detached_) settled_[file_] = {level_, 0};
    resettle();
    return true;
}

void CostGuard::resume(const Run& run) {
    probing_ = false;
    blocked_ = run.blocked;
    file_ = run.file;
    detached_ = run.detached;
    level_ = clamp_to_floor(std::min(run.level, levels_.size() - 1));
    resettle();
    last_fps_ = -1;
}

void CostGuard::restart_profile(const Run& playing) {
    begin(playing.file);
    detached_ = playing.detached;
}

void CostGuard::forget(const std::string& file) {
    settled_.erase(file);
    fps_.erase(file);
    if (file == file_) detached_ = true;
}

double CostGuard::measured_fps(const std::string& file) const {
    auto it = fps_.find(file);
    return it == fps_.end() ? -1 : it->second;
}

}  // namespace md
