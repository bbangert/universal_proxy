#include "options.h"

#include <algorithm>
#include <cerrno>
#include <cmath>
#include <cstdio>
#include <cstdlib>

namespace md {

const char* const USAGE =
    "usage: milkdrop_renderer --mode WxH[@Hz] --pack-dir DIR --ladder WxH[,WxH...]\n"
    "                         --rotate-s N --skip-file PATH\n"
    "                         [--high-frequency] [--locked FILE] [--pcm-ring PATH]\n"
    "                         [--connector NAME] [--user-dir DIR] [--selection-file PATH]\n"
    "  tuning: [--card DEV] [--blend S] [--min-fps F] [--interval N] [--seed N]\n"
    "          [--av-offset-ms N] [--master-timeout-ms N] [--mesh WxH] [--stats-s N]\n"
    "  check:  [--headless-frames N]  (off-screen on --card, e.g. /dev/dri/renderD128)\n"
    "          [--simulate-kms]       (take/flips/release simulated on --card, a render node)\n"
    "          [--benchmark] [--borrow-output] [--feedback-options N] [--plane-scale] [--compact-scanout] [--direct-output] [--composite-size WxH] [--adaptive-mesh] [--refine-mesh] [--high-refresh] [--refresh-aware] [--fast-selection] [--predictive-selection] [--sample-gpu] [--intermediate-size] [--fine-selection] [--probe-resolution] [--probe-composite] [--probe-feedback] [--profile performance|quality]\n"
    "          [--test-tone]          (a synthetic beat while the ring has no audio)\n";

namespace {

bool parse_int(std::string_view s, long long lo, long long hi, long long& out) {
    if (s.empty() || s.size() > 19) return false;
    std::string text(s);
    char* end = nullptr;
    errno = 0;
    long long v = std::strtoll(text.c_str(), &end, 10);
    if (errno != 0 || end != text.c_str() + text.size() || v < lo || v > hi) return false;
    out = v;
    return true;
}

bool parse_double(std::string_view s, double lo, double hi, double& out) {
    if (s.empty() || s.size() > 32) return false;
    std::string text(s);
    char* end = nullptr;
    errno = 0;
    double v = std::strtod(text.c_str(), &end);
    if (errno != 0 || end != text.c_str() + text.size() || !std::isfinite(v) || v < lo || v > hi)
        return false;
    out = v;
    return true;
}

}  // namespace

std::optional<Resolution> parse_resolution(std::string_view s) {
    size_t x = s.find('x');
    if (x == std::string_view::npos) return std::nullopt;
    long long w = 0, h = 0;
    if (!parse_int(s.substr(0, x), 1, 16384, w) || !parse_int(s.substr(x + 1), 1, 16384, h))
        return std::nullopt;
    return Resolution{static_cast<int>(w), static_cast<int>(h)};
}

std::string DisplayMode::str() const {
    if (!refresh) return size.str();
    char buf[64];
    if (std::fabs(*refresh - std::round(*refresh)) < 1e-9) {
        std::snprintf(buf, sizeof(buf), "%dx%d@%d", size.width, size.height,
                      static_cast<int>(std::lround(*refresh)));
    } else {
        std::snprintf(buf, sizeof(buf), "%dx%d@%.3g", size.width, size.height, *refresh);
    }
    return buf;
}

std::optional<DisplayMode> parse_mode(std::string_view s) {
    DisplayMode mode;
    size_t at = s.find('@');
    auto res = parse_resolution(s.substr(0, at));
    if (!res) return std::nullopt;
    mode.size = *res;
    if (at != std::string_view::npos) {
        double hz = 0;
        if (!parse_double(s.substr(at + 1), 1.0, 1000.0, hz)) return std::nullopt;
        mode.refresh = hz;
    }
    return mode;
}

bool valid_connector_name(std::string_view s) {
    if (s.empty() || s.size() > 32) return false;
    for (char c : s) {
        const bool ok = (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-';
        if (!ok) return false;
    }
    return true;
}

std::optional<std::vector<Resolution>> parse_ladder(std::string_view s) {
    std::vector<Resolution> out;
    size_t start = 0;
    while (start <= s.size()) {
        size_t comma = s.find(',', start);
        std::string_view part = s.substr(start, comma == std::string_view::npos ? s.npos : comma - start);
        auto r = parse_resolution(part);
        if (!r) return std::nullopt;
        if (!out.empty() && r->area() >= out.back().area()) return std::nullopt;
        out.push_back(*r);
        if (out.size() > 8) return std::nullopt;
        if (comma == std::string_view::npos) break;
        start = comma + 1;
    }
    if (out.empty()) return std::nullopt;
    return out;
}

bool parse_options(const std::vector<std::string>& args, Options& out, std::string& error) {
    bool have_mode = false, have_pack = false, have_ladder = false, have_rotate = false,
         have_skip = false, have_mesh = false;
    for (size_t i = 0; i < args.size(); i++) {
        const std::string& a = args[i];
        auto value = [&](std::string& v) -> bool {
            if (i + 1 >= args.size()) {
                error = "missing value for " + a;
                return false;
            }
            v = args[++i];
            return true;
        };
        std::string v;
        long long n = 0;
        if (a == "--high-frequency") {
            out.high_frequency = true;
            continue;
        }
        if (a == "--probe-feedback") {
            out.probe_feedback = true;
            continue;
        }
        if (a == "--probe-composite") {
            out.probe_composite = true;
            continue;
        }
        if (a == "--probe-resolution") {
            out.probe_resolution = true;
            continue;
        }
        if (a == "--fine-selection") {
            out.fine_selection = true;
            continue;
        }
        if (a == "--intermediate-size") {
            out.intermediate_size = true;
            continue;
        }
        if (a == "--sample-gpu") {
            out.sample_gpu = true;
            continue;
        }
        if (a == "--predictive-selection") {
            out.predictive_selection = true;
            continue;
        }
        if (a == "--high-refresh" || a == "--refresh-aware" || a == "--fast-selection") {
            if (a == "--fast-selection") out.fast_selection = true;
            if (a != "--high-refresh") out.refresh_aware = true;
            out.high_refresh = true;
            continue;
        }
        if (a == "--refine-mesh") {
            out.refine_mesh = out.adaptive_mesh = out.borrow_output = out.benchmark = true;
            continue;
        }
        if (a == "--adaptive-mesh" || a == "--direct-output") {
            out.borrow_output = out.benchmark = true;
            if (a == "--adaptive-mesh") out.adaptive_mesh = true;
            else out.direct_output = out.plane_scale = true;
            continue;
        }
        if (a == "--plane-scale" || a == "--compact-scanout") {
            if (a == "--compact-scanout") out.compact_scanout = true;
            out.plane_scale = out.benchmark = true;
            continue;
        }
        if (a == "--benchmark" || a == "--borrow-output") {
            out.benchmark = true;
            if (a == "--borrow-output") out.borrow_output = true;
            continue;
        }
        if (a == "--test-tone") {
            out.test_tone = true;
            continue;
        }
        if (a == "--simulate-kms") {
            out.simulate_kms = true;
            continue;
        }
        if (a.rfind("--", 0) != 0) {
            error = "unexpected argument";
            return false;
        }
        if (!value(v)) return false;
        if (a == "--mode") {
            auto m = parse_mode(v);
            if (!m) {
                error = "bad --mode";
                return false;
            }
            out.mode = *m;
            have_mode = true;
        } else if (a == "--pack-dir") {
            out.pack_dir = v;
            have_pack = !v.empty();
        } else if (a == "--ladder") {
            auto l = parse_ladder(v);
            if (!l) {
                error = "bad --ladder";
                return false;
            }
            out.ladder = *l;
            have_ladder = true;
        } else if (a == "--rotate-s") {
            if (!parse_int(v, 1, 3600, n)) {
                error = "bad --rotate-s";
                return false;
            }
            out.rotate_s = static_cast<int>(n);
            have_rotate = true;
        } else if (a == "--skip-file") {
            out.skip_file = v;
            have_skip = true;
        } else if (a == "--locked") {
            out.locked = v;
        } else if (a == "--pcm-ring") {
            out.pcm_ring = v;
        } else if (a == "--user-dir") {
            if (v.empty()) {
                error = "bad --user-dir";
                return false;
            }
            out.user_dir = v;
        } else if (a == "--selection-file") {
            if (v.empty()) {
                error = "bad --selection-file";
                return false;
            }
            out.selection_file = v;
        } else if (a == "--connector") {
            if (!valid_connector_name(v)) {
                error = "bad --connector";
                return false;
            }
            out.connector = v;
        } else if (a == "--card") {
            out.card = v;
        } else if (a == "--blend") {
            if (!parse_double(v, 0.0, 30.0, out.blend_s)) {
                error = "bad --blend";
                return false;
            }
        } else if (a == "--min-fps") {
            if (!parse_double(v, 1.0, 240.0, out.min_fps)) {
                error = "bad --min-fps";
                return false;
            }
        } else if (a == "--feedback-options") {
            if (!parse_int(v, 0, 1023, n)) {
                error = "bad --feedback-options";
                return false;
            }
            out.feedback_options = static_cast<unsigned>(n);
            out.benchmark = true;
        } else if (a == "--profile") {
            if (v != "performance" && v != "quality") {
                error = "bad --profile";
                return false;
            }
            out.profile = v;
            out.fast_selection = out.refresh_aware = out.high_refresh = true;
        } else if (a == "--interval") {
            if (!parse_int(v, 1, 4, n)) {
                error = "bad --interval";
                return false;
            }
            out.interval = static_cast<int>(n);
        } else if (a == "--seed") {
            if (!parse_int(v, 0, 0x7fffffffffffffffLL, n)) {
                error = "bad --seed";
                return false;
            }
            out.seed = static_cast<uint64_t>(n);
        } else if (a == "--av-offset-ms") {
            if (!parse_int(v, -1000, 1000, n)) {
                error = "bad --av-offset-ms";
                return false;
            }
            out.av_offset_ms = static_cast<int>(n);
        } else if (a == "--master-timeout-ms") {
            if (!parse_int(v, 1, 60000, n)) {
                error = "bad --master-timeout-ms";
                return false;
            }
            out.master_timeout_ms = static_cast<int>(n);
        } else if (a == "--composite-size") {
            auto size = parse_resolution(v);
            if (!size) {
                error = "bad --composite-size";
                return false;
            }
            out.composite = *size;
        } else if (a == "--mesh") {
            auto r = parse_resolution(v);
            if (!r || r->width > 512 || r->height > 512) {
                error = "bad --mesh";
                return false;
            }
            have_mesh = true;
            out.mesh_width = r->width;
            out.mesh_height = r->height;
        } else if (a == "--headless-frames") {
            if (!parse_int(v, 1, 1000000, n)) {
                error = "bad --headless-frames";
                return false;
            }
            out.headless_frames = static_cast<int>(n);
        } else if (a == "--stats-s") {
            if (!parse_int(v, 1, 3600, n)) {
                error = "bad --stats-s";
                return false;
            }
            out.stats_s = static_cast<int>(n);
        } else {
            error = "unknown option";
            return false;
        }
    }
    if (!have_mode || !have_pack || !have_ladder || !have_rotate || !have_skip) {
        error = "missing required option";
        return false;
    }
    if (out.probe_feedback && !out.probe_composite) {
        error = "--probe-feedback requires --probe-composite";
        return false;
    }
    if (out.probe_composite && (!out.direct_output || !out.probe_resolution || out.interval ||
        !out.refresh_aware || !out.predictive_selection || !out.intermediate_size || out.profile.empty())) {
        error = "--probe-composite requires direct output and adaptive profile resolution probing";
        return false;
    }
    if (out.composite.width && (!out.direct_output || out.ladder.size() != 1 || !out.interval ||
        out.composite.width <= out.ladder.front().width || out.composite.height <= out.ladder.front().height ||
        out.composite.width * out.ladder.front().height != out.composite.height * out.ladder.front().width)) {
        error = "--composite-size requires direct output, explicit interval and one smaller same-aspect ladder size";
        return false;
    }
    if (out.adaptive_mesh && have_mesh) {
        error = "--adaptive-mesh and --mesh are exclusive";
        return false;
    }
    if (out.simulate_kms && out.headless_frames > 0) {
        error = "--simulate-kms and --headless-frames are exclusive";
        return false;
    }
    return true;
}

int Options::start_interval(double refresh, bool gles2) const {
    if (interval > 0) return interval;
    if (gles2) return 2;
    // Keep presentation synchronized to whole vblanks, including 59.94/119.88 Hz.
    if (profile == "quality" && refresh >= 99) return static_cast<int>(std::round(refresh / 60));
    return 1;
}

std::size_t Options::configure_ladder(double refresh, bool gles2) {
    start_rung = 0;
    probes_enabled = false;
    if (!high_refresh || gles2 || interval != 0) return 1;
    const bool pi4 = ladder == std::vector<Resolution>{{960, 540}, {640, 360}, {480, 270}};
    if (profile.empty()) {
        if (!pi4 || refresh < 99) return 1;
        ladder.insert(ladder.begin() + 1, Resolution{768, 432});
        return 2;
    }
    const bool pi5 = ladder == std::vector<Resolution>{{1280, 720}, {960, 540}, {640, 360}};
    if (pi4 || pi5) {
        ladder.insert(ladder.begin() + (pi4 ? 1 : 2), {{768, 432}, {704, 396}});
        if (intermediate_size && pi4) {
            // Keep a dense mesh when 832 narrowly misses a high-refresh slot.
            if (fine_selection && profile == "performance" && refresh >= 99)
                ladder.insert(ladder.begin() + 1, fine_size);
            ladder.insert(ladder.begin() + 1, {{896, 504}, {832, 468}});
            ladder.insert(ladder.begin(), Resolution{1024, 576});
        } else if (intermediate_size) {
            ladder.insert(ladder.begin() + 2, Resolution{832, 468});
        }
        if (pi4 && profile == "quality") ladder.insert(ladder.begin(), Resolution{1280, 720});
    }
    probes_enabled = pi4 && intermediate_size && probe_resolution && predictive_selection;
    if (probes_enabled) {
        // Preserve the cold-start size. Larger rungs are reached only by
        // probing or by restoring a previously verified RAM entry.
        if (profile == "quality") ladder.erase(ladder.begin());
        for (Resolution size : {Resolution{1152, 648}, {1280, 720}, {1440, 810}, {1600, 900}, {1920, 1080}}) {
            if (size.width > screen_limit.width || size.height > screen_limit.height) continue;
            ladder.insert(ladder.begin(), size);
            if (size.width > (profile == "quality" ? 1280 : 1024)) ++start_rung;
        }
    }
    // At TV refresh rates try all sizes before halving the frame rate.
    if (refresh < 99 || profile == "quality") return ladder.size();
    // Keep 704x396 as the last full-refresh trial on standard boards.
    if (pi4 || pi5) return ladder.size() - (pi4 ? 2 : 1);
    return 1;
}

// Either profile can introduce sizes on a live switch without a new KMS take.
std::vector<Resolution> Options::scaling_sizes(const std::vector<Resolution>& base, double refresh,
                                               bool gles2) const {
    auto sizes = ladder;
    if (composite.width && composite.width <= screen_limit.width && composite.height <= screen_limit.height)
        sizes.push_back(composite);
    if (profile.empty()) return sizes;
    auto other = *this;
    other.profile = profile == "performance" ? "quality" : "performance";
    other.ladder = base;
    other.configure_ladder(refresh, gles2);
    for (const auto& size : other.ladder)
        if (std::find(sizes.begin(), sizes.end(), size) == sizes.end()) sizes.push_back(size);
    return sizes;
}

}  // namespace md
