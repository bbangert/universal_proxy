// milkdrop_renderer: full-screen projectM (MilkDrop presets) on the HDMI
// output, driven by the HDMI Sendspin player's PCM tap. A port binary
// owned by UniversalProxy.Display.MilkDrop; CLI, protocol and pack layout
// are in README.md.
//
// Shape of a run:
//   prepare  open card0 (not master), GBM/EGL/projectM, load and warm the
//            first preset, render a frame         -> {"event":"prepared"}
//   take     DRM master (polled, <= 2 s), SetCrtc with that frame
//                                                  -> {"event":"presenting"}
//   present  pipelined: frame N+1 renders while flip N is pending, flips
//            are paced to every `interval` vblanks; presets rotate with a
//            warm-up (preload: compile + draw off-screen, then a sentinel
//            frame) before each blend
//   release  stop flipping, CloseFB (the last frame stays scanned out),
//            drop master, keep card0 open         -> {"event":"released"}
//   exit     tear down                              -> {"event":"exiting"}
//
// Licensed under the Apache License, Version 2.0.

#include "adaptive_mesh.h"
#include "cost_guard.h"
#include "exit_guard.h"
#include "frame_pacer.h"
#include "flip_samples.h"
#include "gl_output.h"
#include "json.h"
#include "kmsg_watch.h"
#include "kms.h"
#include "manifest.h"
#include "options.h"
#include "output_select.h"
#include "pcm_feed.h"
#include "poll_round.h"
#include "preset_manager.h"
#include "preset_selection.h"
#include "protocol.h"
#include "stderr_capture.h"
#include "switch_state.h"
#include "test_tone.h"
#include "thermal.h"
#include "visualizer.h"

#include <algorithm>
#include <atomic>
#include <bit>
#include <cerrno>
#include <csignal>
#include <cstring>
#include <fcntl.h>
#include <functional>
#include <memory>
#include <poll.h>
#include <random>
#include <unistd.h>
#include <vector>

namespace md {
namespace {

#ifdef MILKDROP_GLES2
constexpr bool GLES2 = true;
#else
constexpr bool GLES2 = false;
#endif

std::atomic<int> g_signal{0};
static_assert(std::atomic<int>::is_always_lock_free);  // async-signal-safe
void on_signal(int) { g_signal.store(1); }

// An incoming preset this heavy is cut to, not blended: a blend renders
// both presets at once.
constexpr double CUT_ABOVE_FRAME_MS = 25.0;
constexpr double CUT_BELOW_FPS = 25.0;
// Failed warm-ups tried in one go before the loop runs again (frames,
// commands); selection resumes after.
constexpr int SWITCH_BATCH = 8;
constexpr int64_t FLIP_TIMEOUT_US = 1000000;
// A GPU reset read this soon after a warm-up that failed for another
// reason is blamed on that candidate, not on the preset still showing.
constexpr int64_t RESET_BLAME_ATTEMPT_US = 1000000;

struct InFlight {
    uint64_t gpu_ticket = 0;
    double mesh_ms = 0;
    int mesh_width = 0;
    bool adaptable = false;
    bool direct = false;
    size_t composite_depth = 0;
    Resolution crop{};
    Resolution split_viewport{};  // Native composites have no KMS crop.
    gbm_bo* bo = nullptr;
    gbm_surface* owner = nullptr;
    void release() {
        if (bo) gbm_surface_release_buffer(owner, bo);
        *this = {};
    }
    bool measurable = false;  // reflects the current preset alone
};

class App {
public:
    explicit App(Options opt)
        : opt_(std::move(opt)),
          pcm_(opt_.pcm_ring, int64_t{opt_.av_offset_ms} * 1000) {}

    int run();

private:
    enum class Phase { Prepared, Presenting, Released };

    Options opt_;
    std::vector<Resolution> base_ladder_;
    long thermal_max_area_ = 0;
    void configure_guard();
    void set_profile(const std::string& profile);
    ExitGuard exit_guard_{&g_signal};
    StderrCapture capture_;
    KmsgWatch kmsg_;
    GpuResetThrottle gpu_resets_;
    // The last warm-up that failed, and when (see RESET_BLAME_ATTEMPT_US).
    std::string failed_attempt_;
    int64_t failed_attempt_us_ = 0;
    Manifest manifest_;
    std::unique_ptr<PresetManager> presets_;
    std::unique_ptr<CostGuard> guard_;
    std::unique_ptr<FramePacer> pacer_;
    ThermalGuard thermal_;
    PcmFeed pcm_;
    TestTone tone_;
    Kms kms_;
    GlOutput gl_;
    Visualizer vis_;
    LineBuffer stdin_lines_;
    bool stdin_eof_ = false;

    Phase phase_ = Phase::Prepared;
    InFlight front_, pending_, queued_;
    // Buffers left to the display by `release` (framebuffers closed): the
    // one on screen, and a flip that never landed. They stay locked until a
    // new frame replaces them, so they are never redrawn.
    std::vector<InFlight> scanout_left_;
    int64_t pending_since_us_ = 0;

    std::string exit_reason_;
    int exit_code_ = 0;

    // The renderer's clock (projectM time): advances by the predicted
    // presentation interval, excluding warm-up stalls.
    double vtime_ = 0;
    int64_t last_target_us_ = 0;
    int64_t stall_us_ = 0;
    double render_est_us_ = 15000;

    // The playing preset.
    const PresetEntry* current_ = nullptr;
    double blend_until_ = 0;     // vtime the blend into it ends
    bool first_frame_ = false;   // the next frame is its first shown
    int64_t shown_since_us_ = 0; // for rotation, warm-ups excluded

    // The pending switch; while it holds frames (a failed or hung preset
    // is showing), nothing is rendered or presented and a `take` waits.
    SwitchState sw_;
    // What a pending Switch::Play loads.
    std::string play_id_;
    // The user textures the texture manager was built from (Manifest::textures_key).
    std::string user_textures_;
    bool play_lock_ = false;
    int fps_ = 0;  // what projectM was told

    // Stats since the last `stats` event.
    uint32_t last_flip_draws_ = 0;
    AdaptiveMesh mesh_;
    CompositeProbe composite_;
    std::optional<Resolution> scanout_crop(Resolution size) const {
        return composite_crop(size, {kms_.width(), kms_.height()}, kms_.can_scale(size));
    }
    bool next_composite() const {
        const auto rung = guard_->current().rung;
        if (rung <= composite_.depth()) return false;
        const auto viewport = opt_.probe_feedback ? rung_size() : opt_.ladder[rung - composite_.depth() - 1];
        return scanout_crop(viewport).has_value();
    }
    Resolution composite_size() const {
        if (!composite_.depth()) return opt_.composite;
        return opt_.probe_feedback ? rung_size() : opt_.ladder[guard_->current().rung - composite_.depth()];
    }
    Resolution feedback_size() const {
        return opt_.probe_feedback && composite_.depth()
            ? opt_.ladder[guard_->current().rung - composite_.depth()] : rung_size();
    }
    bool cache_hit_ = false;
    bool mesh_after_blend_ = false;
    double mesh_total_ = 0;
    uint64_t direct_frames_ = 0, split_frames_ = 0, mesh_changes_ = 0;
    FlipSamples samples_;
    uint64_t borrowed_frames_ = 0, scaled_flips_ = 0, compact_flips_ = 0;
    int64_t stats_since_us_ = 0;
    uint64_t st_frames_ = 0, st_late_base_ = 0;
    double st_render_ms_ = 0, st_render_max_ = 0, st_flip_ms_ = 0;
    uint64_t st_flips_ = 0, st_warmups_ = 0, st_shader_stages_ = 0, st_cached_stages_ = 0;
    double st_warmup_max_ = 0;
    uint64_t pcm_ok_base_ = 0, pcm_silent_base_ = 0;
    int64_t last_thermal_us_ = 0;
    double last_temp_ = -1;
    size_t driver_errors_reported_ = 0;

    std::vector<int16_t> pcm_buf_ = std::vector<int16_t>(size_t{PcmFeed::FRAMES} * 2);

    bool prepare();
    void loop();
    void loop_headless();
    void finish();

    void read_stdin();
    void handle_command(const Command& c);
    void take();
    void release(bool announce);

    void present_step();
    void on_flip(int64_t t_us);
    bool render_frame(InFlight& out);
    void apply_switch();
    void apply_play();
    // `loaded` (if any) runs once a candidate has loaded, before its
    // `preset` event.
    Selection switch_to(const PresetEntry* first, const char* cause, bool smooth, int batch = SWITCH_BATCH,
                        const std::function<void(const PresetEntry&)>& loaded = {});
    void request_play(const Command& c);
    void reload_user();
    void reload_selection();
    void announce_selection();
    bool warm_up(const PresetEntry& entry, bool smooth, std::string& reason, std::string& message,
                 bool& activated);
    bool apply_level();
    void announce_preset(const char* cause, bool cut);
    void skip_current(const char* reason, double fps = -1);
    void set_min_fps(double min_fps);
    void drop_queued();
    void recover_step();
    bool gpu_reset_during(const PresetEntry& entry, std::string& message);
    void check_gpu_resets();

    void housekeeping(int64_t now);
    void report_driver_errors();
    void emit_stats(int64_t now);
    void fail(const char* reason, const std::string& message, int code = 1);
    // The first exit decision wins; it starts the exit guard's budget.
    void decide_exit(const char* reason, int code = 0);
    // The photosensitivity filter, before any frame is rendered.
    void guard_high_frequency();
    bool stdin_hung_up() const;

    std::string preset_path(const PresetEntry& e) const {
        return preset_file_path(opt_.pack_dir, opt_.user_dir, e.file);
    }
    Resolution rung_size() const { return opt_.ladder[guard_->current().rung]; }
    size_t hint_rung(const PresetEntry& e) const;
    bool expensive(const PresetEntry& e) const;
};

void App::decide_exit(const char* reason, int code) {
    if (!exit_reason_.empty()) return;
    exit_reason_ = reason;
    exit_code_ = code;
    exit_guard_.arm(exit_reason_, exit_code_);
}

// Decided (and the guard armed) before the writes: a full stdout or
// stderr then can't keep the bounded shutdown from starting.
void App::fail(const char* reason, const std::string& message, int code) {
    decide_exit(reason, code);
    log_msg("%s: %s", reason, message.c_str());
    emit_line(event_error(reason, message));
}

size_t App::hint_rung(const PresetEntry& e) const {
    if (!GLES2 || e.rpi3_rung.width == 0) return 0;
    for (size_t r = 0; r < opt_.ladder.size(); r++)
        if (opt_.ladder[r].area() <= e.rpi3_rung.area()) return r;
    return opt_.ladder.size() - 1;
}

bool App::expensive(const PresetEntry& e) const {
    if (GLES2 && e.rpi3_frame_ms > CUT_ABOVE_FRAME_MS) return true;
    double fps = guard_->measured_fps(e.file);
    return fps > 0 && fps < CUT_BELOW_FPS;
}

// ------------------------------------------------------------- prepare

bool App::prepare() {
#ifndef PROJECTM_HAS_DIRECT_OUTPUT
    if (opt_.direct_output || opt_.adaptive_mesh) {
        fail("usage", "direct output and adaptive mesh require the projectM direct patch");
        return false;
    }
#endif
#ifndef PROJECTM_HAS_BORROWED_OUTPUT
    if (opt_.borrow_output) {
        fail("usage", "--borrow-output requires the projectM borrow-output patch");
        return false;
    }
#endif
    std::string err, text;
    if (!read_file(opt_.pack_dir + "/manifest.json", text)) {
        fail("manifest", "cannot read " + opt_.pack_dir + "/manifest.json");
        return false;
    }
    if (!parse_manifest(text, manifest_, err)) {
        fail("manifest", err);
        return false;
    }
    if (const size_t n = drop_user_ids(manifest_); n > 0)
        log_msg("dropped %zu pack presets in the reserved user/ namespace", n);
    std::vector<PresetEntry> all = manifest_.presets;
    // Uploads are optional: a bad user manifest leaves the pack playing.
    Manifest user;
    std::string user_err;
    if (load_user_manifest(opt_.user_dir, user, user_err) == FileStatus::Invalid) {
        log_msg("user manifest: %s; no user presets", user_err.c_str());
        emit_line(event_error("user_manifest", user_err));
    } else if (!opt_.user_dir.empty()) {
        log_msg("%zu user presets (%zu rejected)", user.presets.size(), user.rejected);
    }
    user_textures_ = user.textures_key;
    all.insert(all.end(), std::make_move_iterator(user.presets.begin()), std::make_move_iterator(user.presets.end()));
    std::string skip_text;
    std::set<std::string, std::less<>> skipped;
    if (read_file(opt_.skip_file, skip_text)) skipped = parse_skip_list(skip_text);

    PresetManager::Config pcfg;
    pcfg.gles2 = GLES2;
    pcfg.high_frequency = opt_.high_frequency;
    pcfg.seed = opt_.seed != 0 ? opt_.seed : std::random_device{}();
    presets_ = std::make_unique<PresetManager>(std::move(all), std::move(skipped), pcfg);
    UserSelection selection;
    std::string sel_err;
    if (load_selection(opt_.selection_file, selection, sel_err) == FileStatus::Invalid) {
        log_msg("selection: %s; none applied", sel_err.c_str());
        emit_line(event_error("selection", sel_err));
    }
    presets_->set_selection(std::move(selection));
    if (presets_->eligible_count() == 0) {
        fail("no_presets", "no eligible presets in the pack");
        return false;
    }

    const bool opened = opt_.headless_frames > 0 ? kms_.open_headless(opt_.card, opt_.mode, err)
                        : opt_.simulate_kms      ? kms_.open_simulated(opt_.card, opt_.connector, opt_.mode, err)
                                                 : kms_.open(opt_.card, opt_.connector, opt_.mode, err);
    if (!opened) {
        fail("output", err);
        return false;
    }
    const double refresh = kms_.refresh_hz();
    base_ladder_ = opt_.ladder;
    configure_guard();
    pacer_ = std::make_unique<FramePacer>(refresh, guard_->current().interval);

    if (!gl_.init(kms_.gbm(), kms_.surface(), kms_.width(), kms_.height(), GLES2, err)) {
        fail("gl", err);
        return false;
    }
    if (!gl_.set_internal_size(opt_.ladder[opt_.start_rung])) {
        fail("gl", "internal framebuffer incomplete");
        return false;
    }
    if (!vis_.create(err, opt_.feedback_options | (opt_.probes_enabled ? 1024u : 0u))) {
        fail("projectm", err);
        return false;
    }
    fps_ = static_cast<int>(refresh / pacer_->interval() + 0.5);
    vis_.configure(opt_.ladder[opt_.start_rung], opt_.mesh_width, opt_.mesh_height, fps_, opt_.blend_s);
    vis_.set_texture_dirs(texture_search_paths(opt_.pack_dir, opt_.user_dir));
    vis_.set_shader_cache_dir(opt_.pack_dir + "/shaders");

    pcm_.maintain(monotonic_us());

    const PresetEntry* first = presets_->start(opt_.locked);
    if (!presets_->refused_lock().empty()) {
        // Not a `skip`: the preset isn't broken, just not eligible here.
        log_msg("--locked %s refused (%s); starting unlocked", opt_.locked.c_str(),
                presets_->refused_lock().c_str());
        emit_line(event_error("locked_refused", presets_->refused_lock() + ": " + opt_.locked));
    }
    Selection sel;
    while ((sel = switch_to(first, "start", false)) == Selection::Deferred) {
        // Nothing reads commands yet; only an exit can interrupt.
        if (g_signal.load() != 0 || stdin_hung_up()) {
            decide_exit(g_signal.load() != 0 ? "signal" : "eof");
            return false;
        }
        first = presets_->rotate();
    }
    if (sel != Selection::Switched) {
        if (exit_reason_.empty()) fail("no_presets", "no preset could be loaded");
        return false;
    }
    // The frame `take` puts on screen.
    if (!render_frame(queued_)) return false;

    log_msg("prepared %s on %s (%s; CRTC at open: %s)", kms_.mode_str().c_str(),
            kms_.connector_name().empty() ? "-" : kms_.connector_name().c_str(),
            kms_.mode_source_name().empty() ? "-" : kms_.mode_source_name().c_str(),
            kms_.crtc_mode_valid() ? kms_.crtc_mode_str().c_str() : "off");
    PreparedInfo info;
    info.mode = kms_.mode_str();
    info.connector = kms_.connector_name();
    info.mode_source = kms_.mode_source_name();
    info.gl_renderer = gl_.renderer();
    info.gl_version = gl_.version();
    info.gles2 = GLES2;
    info.presets = static_cast<int>(presets_->eligible_count());
    info.crtc_mode_valid = kms_.crtc_mode_valid();
    info.crtc_mode = kms_.crtc_mode_str();
    emit_line(event_prepared(info));
    if (!opt_.selection_file.empty()) announce_selection();
    return true;
}

// ------------------------------------------------------------- presets

void App::configure_guard() {
    const double refresh = kms_.refresh_hz();
    opt_.ladder = base_ladder_;
    CostGuard::Config gcfg;
    opt_.screen_limit = {kms_.width(), kms_.height()};
    gcfg.full_rate_rungs = opt_.configure_ladder(refresh, GLES2);
    gcfg.start_rung = opt_.start_rung;
    gcfg.probe_resolution = opt_.probes_enabled;
    gcfg.rungs = opt_.ladder.size();
    if (opt_.fine_selection && opt_.ladder != base_ladder_) {
        const auto fine = std::find(opt_.ladder.begin(), opt_.ladder.end(), Options::fine_size);
        if (fine != opt_.ladder.end()) gcfg.fine_rung = fine - opt_.ladder.begin();
    }
    if (opt_.predictive_selection && !GLES2 && !opt_.profile.empty() && !opt_.interval) {
        for (const auto& size : opt_.ladder) gcfg.pixels.push_back(size.area());
    }
    gcfg.start_interval = opt_.start_interval(refresh, GLES2);
    gcfg.refresh_hz = refresh;
    gcfg.refresh_aware = opt_.refresh_aware && opt_.interval == 0 && refresh > 1;
    gcfg.fast_selection = opt_.fast_selection;
    gcfg.sample_gpu = opt_.sample_gpu && !opt_.headless_frames;
    gcfg.min_fps = opt_.min_fps;
    guard_ = std::make_unique<CostGuard>(gcfg);
}

void App::set_profile(const std::string& profile) {
    if (opt_.profile.empty() || profile == opt_.profile || GLES2 || opt_.interval) return;
    // A thermal limit must survive changes in ladder indices.
    const auto playing = guard_->run();
    opt_.profile = profile;
    configure_guard();  // cached choices belonged to the previous target
    if (thermal_max_area_) {
        size_t i = 0;
        while (i + 1 < opt_.ladder.size() && opt_.ladder[i].area() > thermal_max_area_) ++i;
        guard_->set_rung_floor(i);
    }
    if (current_ && playing.file == current_->file) guard_->restart_profile(playing);
    cache_hit_ = false;
    if (opt_.adaptive_mesh) {
        mesh_ = AdaptiveMesh::start(0);
        mesh_after_blend_ = false;
        vis_.set_mesh(mesh_.size());
    }
    if (!apply_level()) return;
    first_frame_ = true;
    announce_preset("profile", false);
}

bool App::apply_level() {
    composite_ = {};
    const int interval = guard_->current().interval;
    const Resolution size = rung_size();
    const bool changed = interval != pacer_->interval() || gl_.internal_size() != size;
    mesh_.apply_level(changed);
    if (changed) {
        // Neither frame was rendered at the new size and cadence.
        pending_.measurable = false;
        queued_.measurable = false;
    }
    pacer_->set_interval(interval);
    const int fps = static_cast<int>(kms_.refresh_hz() / interval + 0.5);
    if (fps != fps_) {
        fps_ = fps;
        vis_.set_fps(fps);
    }
    if (gl_.internal_size() != size) {
        if (!gl_.set_internal_size(size)) {
            fail("gl", "internal framebuffer incomplete at " + size.str());
            return false;
        }
        vis_.set_size(size);
    }
    return true;
}

void App::announce_preset(const char* cause, bool cut) {
    if (current_ == nullptr) return;
    emit_line(event_preset(current_->file, presets_->locked(), rung_size().str(), cause, cut));
}

// The P8 warm-up. projectM preloads `entry` (parse, translate or read the
// shader cache, compile, one draw clipped to a pixel so vc4's draw-time
// backend compile happens now) while the last presented frame stays on
// screen and the playing preset and any blend run on untouched. A clean
// preload is activated (blend or cut) and drawn once off-screen at a
// frozen clock over a sentinel; the 1-pixel readback waits for the GPU.
// Driver stderr is synced after each step, so a failure is pinned to this
// preset. `activated` tells the caller a failed preset now holds
// projectM's transition slot.
bool App::warm_up(const PresetEntry& entry, bool smooth, std::string& reason, std::string& message,
                  bool& activated) {
    const int64_t start = monotonic_us();
    activated = false;
    // Driver output of earlier frames is classified before the baseline is
    // taken, so it isn't pinned on this preset. A count change is only
    // attributed when both syncs around it completed.
    const bool synced_before = capture_.sync(300);
    uint64_t ra_base = capture_.register_allocate_failures();
    const uint64_t err0 = vis_.error_logs();
    auto ra_failed = [&](bool synced_after) {
        const uint64_t n = capture_.register_allocate_failures();
        if (n == ra_base) return false;
        if (synced_before && synced_after) return true;
        log_msg("warm-up %s: register allocation failure not attributable (stderr sync timed out)",
                entry.file.c_str());
        ra_base = n;
        return false;
    };

    const Visualizer::LoadResult lr = vis_.preload(preset_path(entry));
    const bool synced_preload = capture_.sync(300);
    const int64_t preloaded = monotonic_us();
    st_shader_stages_ += static_cast<uint64_t>(std::popcount(lr.shader_stages));
    st_cached_stages_ += static_cast<uint64_t>(std::popcount(lr.cached_stages));

    bool dropped = false;
    if (ra_failed(synced_preload)) {
        reason = "register_allocate";
    } else if (!lr.reason.empty()) {
        reason = lr.reason;
        message = lr.message;
    } else if (vis_.error_logs() != err0) {
        reason = "shader_error";
        message = vis_.last_error();
    } else {
        std::string switch_message;
        activated = vis_.activate(smooth, switch_message);
        if (!activated) {
            // The playing preset runs on; this one is skipped.
            const SkipCause cause = activation_failure(switch_message, vis_.last_error());
            reason = cause.reason;
            message = cause.message;
        } else {
            gl_.clear_sentinel();
            vis_.render(gl_.internal_fbo(), vtime_ + 0.001);
            vtime_ += 0.001;
            dropped = gl_.sentinel_untouched();
            if (ra_failed(capture_.sync(300))) {
                reason = "register_allocate";
            } else if (vis_.error_logs() != err0) {
                reason = "shader_error";
                message = vis_.last_error();
            } else if (dropped) {
                reason = "draw_dropped";
            }
        }
    }
    // The readback above waited for the GPU, so a reset the warm-up caused
    // has been logged by now.
    std::string reset_message;
    if (gpu_reset_during(entry, reset_message)) {
        reason = "gpu_hang";
        message = reset_message;
    }
    if (!activated) vis_.discard();

    const int64_t end = monotonic_us();
    const int64_t took = end - start;
    stall_us_ += took;
    st_warmups_++;
    st_warmup_max_ = std::max(st_warmup_max_, static_cast<double>(took) / 1000.0);
    if (!reason.empty()) {
        failed_attempt_ = entry.file;
        failed_attempt_us_ = end;
    }
    log_msg("warm-up %s: preload %.0f ms (stages %u, cached %u), activate + frame %.0f ms%s%s",
            entry.file.c_str(), static_cast<double>(preloaded - start) / 1000.0,
            static_cast<unsigned>(std::popcount(lr.shader_stages)),
            static_cast<unsigned>(std::popcount(lr.cached_stages)), static_cast<double>(end - preloaded) / 1000.0,
            reason.empty() ? "" : ", ", reason.c_str());
    return reason.empty();
}

Selection App::switch_to(const PresetEntry* first, const char* cause, bool smooth, int batch,
                         const std::function<void(const PresetEntry&)>& loaded) {
    bool activated_failure = false;
    const CostGuard::Run playing = guard_->run();
    const Selection sel = select_preset(*presets_, first, batch, [&](const PresetEntry& entry) {
        // The manager never picks one while they are off; this is the last
        // gate before projectM.
        if (entry.high_frequency && !presets_->high_frequency()) {
            log_msg("refusing %s: high_frequency presets are off", entry.file.c_str());
            return Attempt::Failed;
        }
        // Written (unbuffered) before any GPU work for this preset: a vc4
        // hang during it can reset the whole device, and the BEAM persists
        // this to skip the preset after the reboot.
        emit_line(event_loading(entry.file));
        guard_->begin(entry.file, hint_rung(entry));
        const bool blend = smooth && !activated_failure && opt_.blend_s > 0 && !expensive(entry);
        const auto next_mesh = AdaptiveMesh::start(guard_->cached_mesh_width());
        // projectM shares the mesh across both presets during a blend.
        // Never impose the incoming preset's smaller grid on its predecessor.
        if (opt_.adaptive_mesh) vis_.set_mesh(blend ? Resolution{48, 36} : next_mesh.size());
        if (!apply_level()) return Attempt::Abort;
        std::string reason, message;
        bool activated = false;
        if (warm_up(entry, blend, reason, message, activated)) {
            mesh_ = next_mesh;
            cache_hit_ = guard_->has_choice();
            mesh_after_blend_ = blend && opt_.adaptive_mesh && mesh_.size().width != 48;
            current_ = &entry;
            presets_->on_shown(entry, blend);
            blend_until_ = blend ? vtime_ + opt_.blend_s : vtime_;
            first_frame_ = true;
            shown_since_us_ = monotonic_us();
            if (loaded) loaded(entry);
            announce_preset(cause, !blend);
            return Attempt::Loaded;
        }
        log_msg("skipping %s: %s %s", entry.file.c_str(), reason.c_str(), message.c_str());
        emit_line(event_skip(entry.file, reason, message));
        // An activated failure holds projectM's transition slot: cut past
        // it. A failed preload left the playing preset alone.
        if (activated) activated_failure = true;
        return Attempt::Failed;
    });
    sw_.selected(sel, activated_failure);
    // Not presenting, the frame a `take` would show is the old preset's.
    if (sel == Selection::Switched && phase_ != Phase::Presenting) drop_queued();
    if (sel == Selection::Deferred) {
        // Until the retry, the playing preset runs at its own level.
        if (current_ != nullptr) {
            if (opt_.adaptive_mesh) vis_.set_mesh(mesh_after_blend_ ? Resolution{48, 36} : mesh_.size());
            if (playing.file == current_->file) guard_->resume(playing);
            else guard_->begin(current_->file, hint_rung(*current_));
            if (!apply_level()) return Selection::Aborted;
        }
    }
    return sel;
}

void App::skip_current(const char* reason, double fps) {
    if (current_ == nullptr) return;
    emit_line(event_skip(current_->file, reason, {}, fps));
    presets_->skip(current_->file);
    sw_.eject();
}

// A frame rendered but not yet submitted is never shown.
void App::drop_queued() {
    queued_.release();
}

// A GPU reset logged during `entry`'s warm-up, not yet reported.
bool App::gpu_reset_during(const PresetEntry& entry, std::string& message) {
    if (kmsg_.poll_resets(&message) == 0) return false;
    if (gpu_resets_.report(entry.file, monotonic_us())) {
        log_msg("GPU reset while warming up %s", entry.file.c_str());
        return true;
    }
    log_msg("GPU reset while warming up %s (taken as the same hang as the last one)", entry.file.c_str());
    return false;
}

// A GPU reset outside a warm-up: blamed on the candidate whose warm-up
// just failed (its reset was logged late), else on the preset showing.
// That one is never rendered again, in any phase: its unsubmitted frame is
// dropped, nothing is rendered or taken until a replacement has loaded, and
// the switch is a cut. A reset can take the whole device down seconds
// later, so the skip goes out first.
void App::check_gpu_resets() {
    std::string message;
    if (kmsg_.poll_resets(&message) == 0) return;
    const int64_t now = monotonic_us();
    const bool attempt = !failed_attempt_.empty() && now - failed_attempt_us_ < RESET_BLAME_ATTEMPT_US &&
                         (current_ == nullptr || current_->file != failed_attempt_);
    const std::string blamed = attempt ? failed_attempt_ : current_ != nullptr ? current_->file : "";
    if (blamed.empty()) {
        log_msg("GPU reset with no preset to blame: %s", message.c_str());
        return;
    }
    if (!gpu_resets_.report(blamed, now)) {
        log_msg("GPU reset (%s), taken as the same hang as the last one", blamed.c_str());
        return;
    }
    log_msg("GPU reset while %s %s; skipping it", blamed.c_str(), attempt ? "was warming up" : "was showing");
    emit_line(event_skip(blamed, "gpu_hang", message));
    if (attempt) return;  // already skipped for this run; the showing preset carries on
    presets_->skip(blamed);
    drop_queued();
    sw_.hang();
}

// Not presenting: while frames are held, one selection batch per round
// (a hung prepared preset is replaced before any `take`), then a take that
// waited for it.
void App::recover_step() {
    recovery_round(
        sw_, [this] { apply_switch(); }, [this] { take(); }, [this] { return !exit_reason_.empty(); });
}

// Photosensitivity: while high_frequency presets are off, a switch away
// from one still rendered (playing or blending out) is always a cut, and
// there is always one: a `prev` with nothing earlier cuts to cut_target().
void App::guard_high_frequency() {
    if (!presets_->high_frequency_on_screen()) return;
    // A frame rendered with it is never shown.
    drop_queued();
    sw_.eject_if_idle();
}

void App::apply_switch() {
    const Switch s = sw_.begin();
    const bool hf = presets_->high_frequency_on_screen();
    const PresetEntry* next = nullptr;
    const char* cause = "rotate";
    switch (s) {
        case Switch::None: break;
        case Switch::Rotate: next = presets_->rotate(); break;
        case Switch::Next: next = presets_->next(); cause = "next"; break;
        case Switch::Prev: next = presets_->prev(); cause = "prev"; break;
        case Switch::Eject: next = hf ? presets_->cut_target() : presets_->rotate(); cause = "eject"; break;
        case Switch::Retry: next = presets_->rotate(); cause = sw_.retry_cause(); break;
        case Switch::Play: apply_play(); return;
    }
    if (next == nullptr) {
        if (!hf && (s == Switch::None || s == Switch::Prev)) return;  // nothing earlier
        if (hf) {
            next = presets_->cut_target();
            cause = "eject";
        }
    }
    switch (switch_to(next, cause, sw_.smooth() && !hf)) {
        case Selection::Switched: break;
        case Selection::Deferred:
            log_msg("%d presets failed to load; retrying after this frame", SWITCH_BATCH);
            sw_.retry(cause);
            break;
        case Selection::Exhausted: fail("no_presets", "no eligible presets left"); break;
        case Selection::Aborted:
            if (exit_reason_.empty()) fail("no_presets", "preset selection aborted");
            break;
    }
}

// An explicit pick: one candidate through the usual warm-up, no rotation
// fallback. Refused (or failed: the usual `skip` goes out too) it leaves
// the playing preset on, unless a failure after activation holds
// projectM's transition slot (then a retry cuts past it).
void App::apply_play() {
    const bool hf = presets_->high_frequency_on_screen();
    std::string reason;
    const PresetEntry* target = presets_->find_playable(play_id_, reason, true);
    if (target == nullptr) {
        log_msg("play %s refused (%s)", play_id_.c_str(), reason.c_str());
        emit_line(event_play_refused(play_id_, reason));
        sw_.play_failed();
        return;
    }
    // Asked for by name: a skipped one gets another try (a failure skips it
    // again).
    const bool unskipped = presets_->unskip(target->file);
    const bool lock = play_lock_;
    const Selection sel = switch_to(target, "play", sw_.smooth() && !hf, 1,
                                    [&](const PresetEntry& e) { presets_->played(e, lock); });
    // An unskip that held may have changed the pool (a failure re-skipped it).
    if (unskipped && !opt_.selection_file.empty()) announce_selection();
    if (sel == Selection::Switched) {
        sw_.play_done();
        return;
    }
    if (sel == Selection::Deferred || sel == Selection::Exhausted) {
        emit_line(event_play_refused(play_id_, "load_failed"));
        sw_.play_failed();
    }
    if (sel == Selection::Exhausted) fail("no_presets", "no eligible presets left");
    else if (sel == Selection::Aborted && exit_reason_.empty()) fail("no_presets", "preset selection aborted");
}

void App::request_play(const Command& c) {
    std::string reason;
    if (presets_->find_playable(c.string_value, reason, true) == nullptr) {
        log_msg("play %s refused (%s)", c.string_value.c_str(), reason.c_str());
        emit_line(event_play_refused(c.string_value, reason));
        return;
    }
    // Checked again when it runs: a skip, the filter or a reload can come
    // in between.
    play_id_ = c.string_value;
    play_lock_ = c.bool_value;
    sw_.request_play();
}

// A bad user manifest keeps the user presets already loaded.
void App::reload_user() {
    Manifest user;
    std::string err;
    if (load_user_manifest(opt_.user_dir, user, err) == FileStatus::Invalid) {
        log_msg("user manifest: %s; keeping the user presets loaded", err.c_str());
        emit_line(event_error("user_manifest", err));
        return;
    }
    // projectM caches textures by name for the texture manager's life, so
    // a replaced or deleted upload would keep its old image. Setting the
    // search path builds a new manager (the fork's SetTexturePaths); the
    // playing preset keeps the textures it holds (shared), later loads
    // read the files afresh.
    if (user.textures_key != user_textures_) {
        vis_.set_texture_dirs(texture_search_paths(opt_.pack_dir, opt_.user_dir));
        user_textures_ = user.textures_key;
        log_msg("user textures changed; texture cache rebuilt");
    }
    const PresetManager::UserReload r = presets_->set_user_presets(std::move(user.presets));
    // A replaced upload is measured afresh at its next load; one playing
    // keeps its level (it is still the old content).
    for (const std::string& id : r.changed) guard_->forget(id);
    log_msg("user presets reloaded: %zu (%zu added, %zu removed, %zu rejected)", r.presets, r.added, r.removed,
            user.rejected);
    emit_line(event_user_reloaded(r.presets, r.added, r.removed, user.rejected));
    if (r.cut) guard_high_frequency();
}

// A bad selection file keeps the selection in force.
void App::reload_selection() {
    UserSelection selection;
    std::string err;
    if (load_selection(opt_.selection_file, selection, err) == FileStatus::Invalid) {
        log_msg("selection: %s; keeping the one in force", err.c_str());
        emit_line(event_error("selection", err));
        return;
    }
    presets_->set_selection(std::move(selection));
    announce_selection();
}

void App::announce_selection() {
    const PresetManager::PoolInfo pool = presets_->rotation_pool();
    emit_line(event_selection(presets_->selection().gen, pool.size, pool.playlist_fallback, pool.hidden_fallback));
}

// ------------------------------------------------------------- frames

bool App::render_frame(InFlight& out) {
    const int64_t now = monotonic_us();
    const int64_t target = pacer_->predict_present(now, pending_.bo != nullptr,
                                                   static_cast<int64_t>(render_est_us_));
    if (last_target_us_ != 0) {
        double dt = static_cast<double>(target - last_target_us_ - stall_us_) / 1e6;
        vtime_ += std::clamp(dt, 0.001, 0.1);
    }
    stall_us_ = 0;
    last_target_us_ = target;
    // projectM drops the outgoing preset once its clock passes the blend.
    if (vtime_ >= blend_until_) {
        presets_->on_blend_done();
        if (mesh_after_blend_) {
            vis_.set_mesh(mesh_.size());
            mesh_after_blend_ = false;
            first_frame_ = true;
        }
    }

    if (pcm_.read(target, pcm_buf_.data()) == PcmFeed::Result::Silent && opt_.test_tone)
        tone_.fill(target, PcmFeed::FRAMES, pcm_buf_.data());
    vis_.add_pcm(pcm_buf_.data(), PcmFeed::FRAMES);

    if (opt_.probe_feedback && gl_.internal_size() != feedback_size()) {
        // Keep the fallback framebuffer and projectM in sync even when a
        // transition or loss of plane scaling interrupts a direct trial.
        const auto size = feedback_size();
        if (!gl_.set_internal_size(size)) {
            fail("gl", "feedback framebuffer incomplete at " + size.str());
            return false;
        }
        vis_.set_size(size);
        if (composite_.depth()) composite_.settle_resize();
    }
    out.crop = kms_.can_scale(gl_.internal_size()) ? gl_.internal_size() : Resolution{};
    const auto composite = composite_size();
    out.composite_depth = composite_.depth();
    const auto split = opt_.direct_output && composite.width && composite != gl_.internal_size()
                           ? scanout_crop(composite) : std::nullopt;
    const bool compact = !split && opt_.compact_scanout && out.crop.width;
    if (!gl_.select_scanout(compact)) {
        if (!compact || !gl_.select_scanout(false)) {
            fail("gl", "cannot bind scanout surface");
            return false;
        }
        opt_.compact_scanout = false;
        log_msg("compact scanout unavailable, using full-size buffers");
    }
    out.owner = gl_.active_surface();
    // Keep dense timing for selection and mesh probes. Otherwise sample
    // periodically for telemetry without inserting a query every frame.
    const bool refining = opt_.refine_mesh && mesh_.wants_refinement() && !guard_->has_choice();
    const bool measure_gpu = opt_.measure_gpu(st_frames_, guard_->wants_gpu_sample(), refining);
    if (measure_gpu) gl_.gpu_begin();
    Visualizer::Trial trial;
    if (opt_.direct_output && (out.crop.width || gl_.internal_size() == Resolution{kms_.width(), kms_.height()}))
        trial.y = gl_.crop_y();
    if (split) {
        trial.y = kms_.height() - composite.height;
        trial.composite = composite;
    }
    const GLuint borrowed = vis_.render(gl_.internal_fbo(), vtime_, opt_.borrow_output,
                                        opt_.adaptive_mesh || opt_.direct_output ? &trial : nullptr);
    out.mesh_ms = trial.mesh_ms;
    out.mesh_width = mesh_.size().width;
    out.adaptable = trial.adaptable;
    mesh_total_ += trial.mesh_ms;
    if (trial.direct && split) {
        out.crop = *split;
        out.split_viewport = composite;
        ++split_frames_;
    }
    out.direct = trial.direct;
    if (trial.direct) ++direct_frames_;
    const bool swapped = trial.direct ? gl_.swap_direct() : gl_.present_internal(borrowed, out.crop.width != 0);
    if (borrowed) ++borrowed_frames_;
    out.gpu_ticket = measure_gpu ? gl_.gpu_end() : 0;
    auto retry_full = [&]() {
        if (out.owner == kms_.surface()) return false;
        opt_.compact_scanout = false;
        out = {};
        log_msg("compact swap or framebuffer failed, retrying with full-size buffers");
        if (!gl_.select_scanout(false)) fail("gl", "cannot restore full-size scanout");
        return true;
    };
    if (!swapped) {
        if (retry_full()) return false;
        fail("gl", "eglSwapBuffers failed");
        return false;
    }
    gbm_bo* bo = gbm_surface_lock_front_buffer(out.owner);
    if (bo == nullptr || (opt_.headless_frames == 0 && kms_.framebuffer(bo) == 0)) {
        if (bo != nullptr) gbm_surface_release_buffer(out.owner, bo);
        if (retry_full()) return false;
        fail("kms", std::string("framebuffer for a frame: ") + std::strerror(errno));
        return false;
    }
    out.bo = bo;
    out.measurable = !first_frame_ && vtime_ >= blend_until_;
    first_frame_ = false;

    const double ms = static_cast<double>(monotonic_us() - now) / 1000.0;
    render_est_us_ = 0.9 * render_est_us_ + 0.1 * ms * 1000.0;
    st_render_ms_ += ms;
    st_render_max_ = std::max(st_render_max_, ms);
    st_frames_++;
    return true;
}

void App::on_flip(int64_t t_us) {
    const int64_t dt = pacer_->on_flip(t_us);
    front_.release();
    front_ = pending_;
    pending_ = {};
    if (dt > 0) {
        st_flip_ms_ += static_cast<double>(dt) / 1000.0;
        if (opt_.benchmark && !opt_.simulate_kms && !opt_.headless_frames) samples_.add(dt);
        if (front_.crop.width) ++scaled_flips_;
        if (front_.owner != kms_.surface()) ++compact_flips_;
        st_flips_++;
    }
    // No verdicts on a preset that is being replaced.
    if (current_ == nullptr || sw_.holding_frames()) return;
    const bool cool = last_temp_ >= 0 && last_temp_ < 76;
    if (front_.composite_depth != composite_.depth()) return;
    if (composite_.depth()) {
        // Give up extra pixels before changing the accepted level or mesh.
        const bool usable = cool && !guard_->rung_floor() && front_.measurable &&
                            front_.direct && front_.split_viewport == composite_size();
        composite_.sample(dt, pacer_->period_us(), pacer_->interval(), usable, next_composite());
        if (!composite_.depth()) guard_->resettle();
        return;
    }
    const bool steady = !guard_->probing() && opt_.adaptive_mesh && front_.adaptable && front_.measurable && dt > 0 &&
                        front_.mesh_width == mesh_.size().width && vtime_ >= blend_until_;
    const bool refine = steady && opt_.refine_mesh && mesh_.wants_refinement() && !guard_->has_choice();
    const bool time_gpu = refine || (front_.measurable && (opt_.probes_enabled || guard_->wants_gpu_sample()));
    const double gpu_ms = time_gpu ? gl_.frame_gpu_ms(front_.gpu_ticket) : -1;
    const auto period = pacer_->period_us();
    const int interval = pacer_->interval();
    const double budget_ms = period * interval / 1000.0;
    const bool reuse = (opt_.feedback_options & 96) == 96 && opt_.profile == "performance";
    const bool change_grid = steady && mesh_.sample(dt / 1000.0, front_.mesh_ms, budget_ms, reuse);
    if (change_grid || ((refine || (steady && mesh_.probing())) &&
                        mesh_.refine(front_.mesh_ms, gpu_ms, budget_ms,
                                     FramePacer::late_flip(dt, period, interval)))) {
        vis_.set_mesh(mesh_.size());
        ++mesh_changes_;
        guard_->resettle();
        first_frame_ = true;
        return;
    }
    const int grid = opt_.adaptive_mesh && front_.adaptable ? front_.mesh_width : 0;
    const bool confirming = guard_->probing();
    switch (guard_->on_flip(dt, front_.measurable, grid, gpu_ms, front_.mesh_ms,
                            cool)) {
        case CostGuard::Verdict::Accept:
            // Allow the full-resolution controller first refusal at each size.
            if (opt_.probe_composite && opt_.probes_enabled && !confirming && guard_->has_choice())
                composite_.start(front_.direct && cool && !guard_->rung_floor() && next_composite());
            break;
        case CostGuard::Verdict::StepUp:
            if (!apply_level()) return;
            first_frame_ = true;
            announce_preset("step_up", false);
            break;
        case CostGuard::Verdict::StepDown:
            log_msg("%s: %.1f fps, stepping down to %s every %d vblanks", current_->file.c_str(),
                    guard_->last_fps(), rung_size().str().c_str(), guard_->current().interval);
            if (!apply_level()) return;
            first_frame_ = true;
            announce_preset("step_down", false);
            break;
        case CostGuard::Verdict::Skip:
            log_msg("%s: %.1f fps at the last level", current_->file.c_str(), guard_->last_fps());
            skip_current("budget", guard_->last_fps());
            break;
        default: break;
    }
}

void App::set_min_fps(double min_fps) {
    opt_.min_fps = min_fps;
    // The verdict concerns the preset being measured; none while one is
    // being replaced.
    const CostGuard::Verdict v = guard_->set_min_fps(min_fps);
    if (v != CostGuard::Verdict::Skip || current_ == nullptr || sw_.holding_frames()) return;
    log_msg("%s: no level can present %.0f fps", current_->file.c_str(), min_fps);
    skip_current("budget", guard_->measured_fps(current_->file));
}

void App::present_step() {
    const int64_t now = monotonic_us();
    if (pending_.bo != nullptr && now - pending_since_us_ > FLIP_TIMEOUT_US) {
        fail("output_lost", "page flip did not complete");
        return;
    }
    guard_high_frequency();
    if (pending_.bo == nullptr && queued_.bo != nullptr && now >= pacer_->earliest_submit()) {
        int r = kms_.page_flip(queued_.bo, queued_.crop);
        if (r == 0) {
            pending_ = queued_;
            queued_ = {};
            pending_since_us_ = now;
        } else if (r != -EBUSY) {
            if (queued_.crop.width && kms_.is_master()) {
                // Never send a cropped frame to an unscaled plane.
                if (queued_.owner != kms_.surface()) {
                    opt_.compact_scanout = false;
                    log_msg("compact flip failed (%d), retrying full-size buffers", r);
                } else {
                    kms_.disable_scaling();
                    log_msg("plane scaling failed (%d), reverting to GL", r);
                }
                queued_.release();
                return;
            }
            fail("output_lost", std::string("page flip: ") + std::strerror(-r));
            return;
        }
    }
    if (queued_.bo == nullptr && gbm_surface_has_free_buffers(gl_.active_surface())) {
        if (!presets_->locked() && current_ != nullptr && !sw_.pending() &&
            now - shown_since_us_ >= int64_t{opt_.rotate_s} * 1000000)
            sw_.request(Switch::Rotate);
        if (sw_.pending()) apply_switch();
        if (!exit_reason_.empty()) return;
        // projectM shows a failed or hung preset until the retry: don't
        // present it.
        if (sw_.holding_frames()) return;
        // The cut away from a high_frequency preset failed this round: no
        // frame until the retry.
        if (presets_->high_frequency_on_screen()) return;
        render_frame(queued_);
    }
}

// ------------------------------------------------------------- handover

void App::take() {
    if (phase_ == Phase::Presenting) return;
    // A pending play loads first. The prepared preset hung the GPU or
    // failed: never show it. The take runs once a replacement has loaded
    // (recover_step()).
    if (!take_ready(sw_, [this] { apply_switch(); }, [this] { return !exit_reason_.empty(); })) {
        if (exit_reason_.empty()) log_msg("take waits for a replacement preset");
        return;
    }
    // A high_frequency preset turned off before the take: cut first (each
    // failed batch skips its candidates, so this ends).
    while (presets_->high_frequency_on_screen() && exit_reason_.empty() && g_signal.load() == 0) {
        guard_high_frequency();
        apply_switch();
    }
    if (!exit_reason_.empty() || presets_->high_frequency_on_screen()) return;
    if (queued_.bo == nullptr && !render_frame(queued_)) return;
    Kms::TakeResult tr;
    std::string err;
    if (!kms_.take(queued_.bo, opt_.master_timeout_ms, tr, err)) {
        log_msg("take failed: %s", err.c_str());
        emit_line(event_error(err.rfind("no DRM master", 0) == 0 ? "master_timeout" : "take_failed", err));
        return;
    }
    if (opt_.plane_scale) {
        kms_.probe_scaling(queued_.bo, opt_.scaling_sizes(base_ladder_, kms_.refresh_hz(), GLES2));
    }
    front_ = queued_;
    queued_ = {};
    for (auto& frame : scanout_left_) frame.release();
    scanout_left_.clear();
    pacer_->reset(monotonic_us());
    guard_->resettle();
    composite_ = {};
    mesh_.reset_window();
    shown_since_us_ = monotonic_us();
    phase_ = Phase::Presenting;
    log_msg("presenting %s (%s, CRTC %s at take), internal %s, master after %.0f ms", kms_.mode_str().c_str(),
            tr.modeset ? "new mode" : "same mode", tr.crtc_lit ? "lit" : "off", rung_size().str().c_str(),
            tr.master_ms);
    emit_line(event_presenting(tr.modeset, tr.master_ms, tr.crtc_lit));
    announce_preset("take", true);
}

void App::release(bool announce) {
    sw_.cancel_take();
    if (phase_ == Phase::Presenting) {
        // Let a queued flip land so the frame left on screen is a whole one.
        const int64_t deadline = monotonic_us() + 200000;
        while (pending_.bo != nullptr && monotonic_us() < deadline) {
            pollfd p{kms_.event_fd(), POLLIN, 0};
            if (poll(&p, 1, 50) > 0) {
                int64_t t = 0;
                if (kms_.dispatch(t)) {
                    front_.release();
                    front_ = pending_;
                    pending_ = {};
                }
            }
        }
        queued_.release();
        for (InFlight* f : {&front_, &pending_}) {
            if (f->bo == nullptr) continue;
            kms_.close_fb_keep_scanout(f->bo);
            scanout_left_.push_back(*f);
            *f = {};
        }
        kms_.drop_master();
        phase_ = Phase::Released;
        log_msg("released");
    }
    if (announce) emit_line(event_simple("released"));
}

// ------------------------------------------------------------- commands

void App::handle_command(const Command& c) {
    switch (c.type) {
        case Command::Type::Take: take(); break;
        case Command::Type::Release: release(true); break;
        case Command::Type::Exit: decide_exit("requested"); break;
        case Command::Type::Next: sw_.request(Switch::Next); break;
        case Command::Type::Prev: sw_.request(Switch::Prev); break;
        case Command::Type::Lock:
        case Command::Type::Unlock: {
            const bool lock = c.type == Command::Type::Lock;
            if (presets_->locked() != lock) {
                presets_->set_locked(lock);
                shown_since_us_ = monotonic_us();
                announce_preset(lock ? "lock" : "unlock", false);
            }
            break;
        }
        case Command::Type::SetRotate: opt_.rotate_s = c.int_value; break;
        case Command::Type::SetHighFrequency:
            if (presets_->set_high_frequency(c.bool_value)) guard_high_frequency();
            break;
        case Command::Type::SetProfile: set_profile(c.string_value); break;
        case Command::Type::SetMinFps: set_min_fps(c.number_value); break;
        case Command::Type::Play: request_play(c); break;
        case Command::Type::ReloadUser: reload_user(); break;
        case Command::Type::ReloadSelection: reload_selection(); break;
        case Command::Type::ClearSkips:
            if (presets_->clear_skips() && !opt_.selection_file.empty()) announce_selection();
            log_msg("skips cleared");
            break;
    }
}

void App::read_stdin() {
    const DrainEnd end = drain_lines(
        stdin_lines_, [](char* buf, size_t cap) { return ::read(STDIN_FILENO, buf, cap); },
        [&](std::string_view line) {
            if (line.empty()) return;
            std::string err;
            if (auto cmd = parse_command(line, err)) {
                handle_command(*cmd);
            } else {
                emit_line(event_error("bad_command", err));
            }
        },
        [&] { return !exit_reason_.empty(); });
    if (end == DrainEnd::Eof) {
        stdin_eof_ = true;
        decide_exit("eof");
    }
}

// ------------------------------------------------------------- loop

void App::report_driver_errors() {
    for (const auto& f : capture_.take_findings()) {
        // Bounded: a broken driver must not flood the BEAM.
        if (driver_errors_reported_ >= 20) continue;
        driver_errors_reported_++;
        emit_line(event_error(f.kind == StderrFinding::Kind::RegisterAllocate ? "register_allocate" : "driver",
                              f.text));
    }
}

void App::emit_stats(int64_t now) {
    const double secs = static_cast<double>(now - stats_since_us_) / 1e6;
    StatsSnapshot s;
    s.fps = secs > 0 && (phase_ == Phase::Presenting || opt_.headless_frames > 0) ? static_cast<double>(st_flips_) / secs : 0;
    s.frames = st_flips_;
    s.frame_ms = st_frames_ > 0 ? st_render_ms_ / static_cast<double>(st_frames_) : 0;
    s.frame_ms_max = st_render_max_;
    s.flip_ms = st_flips_ > 0 ? st_flip_ms_ / static_cast<double>(st_flips_) : 0;
    s.late = pacer_->late() - st_late_base_;
    s.rung = feedback_size().str();
    s.interval = pacer_->interval();
    s.temp_c = last_temp_;
    s.arm_mhz = read_cpu_mhz().value_or(-1);
    s.gpu_ms = gl_.take_gpu_ms();
    s.preset = current_ != nullptr ? current_->file : "";
    s.pcm_ok = pcm_.ok - pcm_ok_base_;
    s.pcm_silent = pcm_.silent - pcm_silent_base_;
    s.warmups = st_warmups_;
    s.warmup_ms_max = st_warmup_max_;
    s.shader_stages = st_shader_stages_;
    s.cached_stages = st_cached_stages_;
    s.stderr_discarded = capture_.discarded_bytes();
    if (opt_.benchmark) {
        samples_.sort();
        s.scaled_flips = scaled_flips_;
        scaled_flips_ = 0;
        s.compact_flips = compact_flips_;
        compact_flips_ = 0;
#ifdef PROJECTM_HAS_FOLDED_FLIPS
        const auto draws = vis_.flip_draws();
        s.flip_draws = draws - last_flip_draws_;
        last_flip_draws_ = draws;
#endif
        s.feedback_options = opt_.feedback_options;
        s.mode = kms_.mode_str();
        s.cache_hit = cache_hit_;
        s.mesh = opt_.adaptive_mesh ? (mesh_after_blend_ ? "48x36" : mesh_.size().str()) : Resolution{opt_.mesh_width, opt_.mesh_height}.str();
        s.direct_frames = direct_frames_;
        s.split_frames = split_frames_;
        if (opt_.probe_composite) {
            s.composite = composite_.depth() ? composite_size().str() : s.rung;
            s.composite_trial = composite_.testing();
        }
        s.mesh_changes = mesh_changes_;
        s.mesh_ms = st_frames_ ? mesh_total_ / st_frames_ : 0;
        direct_frames_ = split_frames_ = mesh_changes_ = 0;
        mesh_total_ = 0;
        s.refresh_hz = kms_.refresh_hz();
        s.flip_samples = samples_.us.size();
        s.p50 = samples_.percentile_ms(50);
        s.p95 = samples_.percentile_ms(95);
        s.p99 = samples_.percentile_ms(99);
        s.borrowed_frames = borrowed_frames_;
        s.rendered_frames = st_frames_;
        samples_.us.clear();
        borrowed_frames_ = 0;
    }
    emit_line(event_stats(s));

    stats_since_us_ = now;
    st_frames_ = st_flips_ = st_warmups_ = st_shader_stages_ = st_cached_stages_ = 0;
    st_render_ms_ = st_render_max_ = st_flip_ms_ = st_warmup_max_ = 0;
    st_late_base_ = pacer_->late();
    pcm_ok_base_ = pcm_.ok;
    pcm_silent_base_ = pcm_.silent;
}

void App::housekeeping(int64_t now) {
    report_driver_errors();
    if (now - last_thermal_us_ >= 1000000) {
        last_thermal_us_ = now;
        pcm_.maintain(now);
        if (auto t = read_temp_c()) {
            last_temp_ = *t;
            switch (thermal_.update(static_cast<double>(now) / 1e6, *t)) {
                case ThermalGuard::Action::DropRung: {
                    const bool changed = guard_->set_rung_floor(std::max(opt_.start_rung, guard_->rung_floor()) + 1);
                    thermal_max_area_ = opt_.ladder[guard_->rung_floor()].area();
                    if (changed) {
                        if (!apply_level()) break;
                        first_frame_ = true;
                    }
                    log_msg("%.1f C for 10 s: rung floor %s", *t, rung_size().str().c_str());
                    emit_line(event_error("thermal_drop", rung_size().str()));
                    break;
                }
                case ThermalGuard::Action::Exit: decide_exit("thermal"); break;
                case ThermalGuard::Action::None: break;
            }
        }
    }
    if (now - stats_since_us_ >= int64_t{opt_.stats_s} * 1000000) emit_stats(now);
}

void App::loop() {
    stats_since_us_ = monotonic_us();
    while (exit_reason_.empty()) {
        if (g_signal.load() != 0) {
            decide_exit("signal");
            break;
        }
        const int64_t now = monotonic_us();
        int timeout_ms = sw_.holding_frames() ? 0 : 200;  // a recovery batch is due
        if (phase_ == Phase::Presenting) {
            if (pending_.bo != nullptr) {
                timeout_ms = 50;
            } else if (queued_.bo != nullptr) {
                timeout_ms = static_cast<int>(std::max<int64_t>(0, (pacer_->earliest_submit() - now + 999) / 1000));
            } else {
                timeout_ms = 0;
            }
        }
        auto flip_awaited = [this] { return phase_ == Phase::Presenting && pending_.bo != nullptr; };
        pollfd fds[2];
        nfds_t n = 0;
        int stdin_i = -1, drm_i = -1;
        if (!stdin_eof_) {
            stdin_i = static_cast<int>(n);
            fds[n++] = {STDIN_FILENO, POLLIN, 0};
        }
        if (flip_awaited()) {
            drm_i = static_cast<int>(n);
            fds[n++] = {kms_.event_fd(), POLLIN, 0};
        }
        int r = poll(fds, n, timeout_ms);
        if (r < 0 && errno != EINTR) {
            fail("poll", std::strerror(errno));
            break;
        }
        PollReady ready;
        if (r > 0) {
            ready.flip = drm_i >= 0 && fds[drm_i].revents != 0;
            ready.commands = stdin_i >= 0 && fds[stdin_i].revents != 0;
        }
        handle_poll_round(
            ready, flip_awaited,
            [this] {
                int64_t t = 0;
                if (kms_.dispatch(t)) on_flip(t);
            },
            [this] { check_gpu_resets(); },
            [this] {
                if (exit_reason_.empty()) read_stdin();
            });
        if (!exit_reason_.empty()) break;
        check_gpu_resets();
        housekeeping(monotonic_us());
        if (phase_ == Phase::Presenting) present_step();
        else recover_step();
    }
}

// The check mode: frames back to back with a GPU wait each, so the
// "flip" cadence is the real render throughput (no vblank quantisation).
// Rotation, warm-ups, the cost guard and the skip paths all run.
void App::loop_headless() {
    stats_since_us_ = monotonic_us();
    phase_ = Phase::Prepared;
    for (int i = 0; i < opt_.headless_frames && exit_reason_.empty(); i++) {
        if (g_signal.load() != 0) {
            decide_exit("signal");
            break;
        }
        if (!stdin_eof_) {
            pollfd p{STDIN_FILENO, POLLIN, 0};
            if (poll(&p, 1, 0) > 0) read_stdin();
        }
        check_gpu_resets();
        const int64_t now = monotonic_us();
        housekeeping(now);
        if (!presets_->locked() && !sw_.pending() &&
            now - shown_since_us_ >= int64_t{opt_.rotate_s} * 1000000)
            sw_.request(Switch::Rotate);
        guard_high_frequency();
        if (sw_.pending()) apply_switch();
        if (!exit_reason_.empty()) break;
        if (sw_.holding_frames() || presets_->high_frequency_on_screen()) continue;
        if (queued_.bo == nullptr && !render_frame(queued_)) break;
        gl_.sentinel_untouched();  // waits for the GPU
        pending_ = queued_;
        queued_ = {};
        on_flip(monotonic_us());
    }
    emit_stats(monotonic_us());
    decide_exit("headless_done");
}

bool App::stdin_hung_up() const {
    if (stdin_eof_) return true;
    pollfd p{STDIN_FILENO, POLLIN, 0};
    return poll(&p, 1, 0) > 0 && (p.revents & (POLLHUP | POLLERR)) != 0;
}

// From here the exit guard bounds the rest: `exiting` within the budget
// and a prompt exit even if a release or teardown step hangs.
void App::finish() {
    exit_guard_.arm(exit_reason_, exit_code_);
    release(false);
    log_msg("exiting: %s", exit_reason_.c_str());
    emit_line(event_exiting(exit_reason_));
    exit_guard_.exiting_sent();
}

int App::run() {
    if (!capture_.start()) log_msg("stderr capture unavailable; driver errors go to stderr");
    std::string kmsg_err;
    if (!kmsg_.open("/dev/kmsg", kmsg_err)) log_msg("GPU reset watch unavailable (%s)", kmsg_err.c_str());
    std::signal(SIGPIPE, SIG_IGN);
    // No SA_RESTART: a signal interrupts a blocking call instead of
    // resuming it.
    struct sigaction sa {};
    sa.sa_handler = &on_signal;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGINT, &sa, nullptr);
    sigaction(SIGTERM, &sa, nullptr);
    exit_guard_.start();
    int fl = fcntl(STDIN_FILENO, F_GETFL);
    if (fl >= 0) fcntl(STDIN_FILENO, F_SETFL, fl | O_NONBLOCK);

    if (prepare()) {
        if (opt_.headless_frames > 0) loop_headless();
        else loop();
    }
    finish();
    const int code = exit_code_;
    // Teardown order: projectM and GL before the surface and the card.
    queued_.release();
    if (opt_.headless_frames > 0) front_.release();
    for (auto& frame : scanout_left_) frame.release();
    scanout_left_.clear();
    vis_.destroy();
    gl_.destroy();
    kms_.close();
    capture_.stop();
    kmsg_.close();
    exit_guard_.stop();
    return code;
}

// Preset megabufs can reach ~256 MiB on rpi3: the OOM killer must pick
// the renderer, not the BEAM. Raising one's own score needs no privilege.
void raise_oom_score() {
    const int fd = ::open("/proc/self/oom_score_adj", O_WRONLY | O_CLOEXEC);
    if (fd < 0 || ::write(fd, "1000", 4) != 4) log_msg("oom_score_adj not raised: %s", std::strerror(errno));
    if (fd >= 0) ::close(fd);
}

}  // namespace
}  // namespace md

int main(int argc, char** argv) {
    md::raise_oom_score();
    std::vector<std::string> args(argv + 1, argv + argc);
    md::Options opt;
    std::string err;
    if (!md::parse_options(args, opt, err)) {
        md::emit_line(md::event_error("usage", err));
        md::emit_line(md::event_exiting("usage"));
        std::fputs(md::USAGE, stderr);
        return 2;
    }
    return md::App(std::move(opt)).run();
}
