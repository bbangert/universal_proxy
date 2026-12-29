#include "protocol.h"

#include "json.h"
#include "manifest.h"

#include <cmath>
#include <cstdio>

namespace md {

namespace {

std::string str_field(std::string_view key, std::string_view value, size_t max = 256) {
    return ",\"" + std::string(key) + "\":\"" + json_escape(sanitize_text(value, max)) + "\"";
}

std::string num_field(std::string_view key, double v, int decimals = 1) {
    char buf[64];
    if (!std::isfinite(v)) v = 0;
    std::snprintf(buf, sizeof(buf), ",\"%.*s\":%.*f", static_cast<int>(key.size()), key.data(),
                  decimals, v);
    return buf;
}

std::string int_field(std::string_view key, long long v) {
    return ",\"" + std::string(key) + "\":" + std::to_string(v);
}

std::string bool_field(std::string_view key, bool v) {
    return ",\"" + std::string(key) + "\":" + (v ? "true" : "false");
}

std::string open(std::string_view name) {
    return "{\"event\":\"" + std::string(name) + "\"";
}

}  // namespace

std::optional<Command> parse_command(std::string_view line, std::string& error) {
    JsonValue v;
    if (!json_parse(line, v, error)) return std::nullopt;
    const JsonValue* cmd = v.get("cmd");
    if (cmd == nullptr || !cmd->is_string()) {
        error = "missing cmd";
        return std::nullopt;
    }
    Command c;
    const std::string& name = cmd->string;
    if (name == "take") c.type = Command::Type::Take;
    else if (name == "release") c.type = Command::Type::Release;
    else if (name == "exit") c.type = Command::Type::Exit;
    else if (name == "next") c.type = Command::Type::Next;
    else if (name == "prev") c.type = Command::Type::Prev;
    else if (name == "lock") c.type = Command::Type::Lock;
    else if (name == "unlock") c.type = Command::Type::Unlock;
    else if (name == "set_rotate") {
        const JsonValue* val = v.get("value");
        if (val == nullptr || !val->is_number() || val->number != std::floor(val->number) ||
            val->number < 1 || val->number > 3600) {
            error = "bad set_rotate value";
            return std::nullopt;
        }
        c.type = Command::Type::SetRotate;
        c.int_value = static_cast<int>(val->number);
    } else if (name == "set_high_frequency") {
        const JsonValue* val = v.get("value");
        if (val == nullptr || !val->is_bool()) {
            error = "bad set_high_frequency value";
            return std::nullopt;
        }
        c.type = Command::Type::SetHighFrequency;
        c.bool_value = val->boolean;
    } else if (name == "set_profile") {
        const JsonValue* val = v.get("value");
        if (!val || !val->is_string() || (val->string != "performance" && val->string != "quality")) {
            error = "bad set_profile value";
            return std::nullopt;
        }
        c.type = Command::Type::SetProfile;
        c.string_value = val->string;
    } else if (name == "set_min_fps") {
        const JsonValue* val = v.get("value");
        if (val == nullptr || !val->is_number() || !std::isfinite(val->number) || val->number < 1 ||
            val->number > 240) {
            error = "bad set_min_fps value";
            return std::nullopt;
        }
        c.type = Command::Type::SetMinFps;
        c.number_value = val->number;
    } else if (name == "play") {
        // Validated as a manifest id, so it is bounded (MAX_PRESET_NAME_BYTES)
        // and free of control characters before anything uses it.
        const JsonValue* preset = v.get("preset");
        if (preset == nullptr || !preset->is_string() || !valid_preset_file(preset->string)) {
            error = "bad play preset";
            return std::nullopt;
        }
        const JsonValue* lock = v.get("lock");
        if (lock != nullptr && !lock->is_bool()) {
            error = "bad play lock";
            return std::nullopt;
        }
        c.type = Command::Type::Play;
        c.string_value = preset->string;
        c.bool_value = lock != nullptr && lock->boolean;
    } else if (name == "reload_user") {
        c.type = Command::Type::ReloadUser;
    } else if (name == "reload_selection") {
        c.type = Command::Type::ReloadSelection;
    } else if (name == "clear_skips") {
        c.type = Command::Type::ClearSkips;
    } else {
        error = "unknown cmd";
        return std::nullopt;
    }
    return c;
}

std::string event_simple(std::string_view name) { return open(name) + "}"; }

std::string event_prepared(const PreparedInfo& info) {
    std::string out = open("prepared") + str_field("mode", info.mode, 32);
    if (!info.connector.empty()) out += str_field("connector", info.connector, 32);
    if (!info.mode_source.empty()) out += str_field("mode_source", info.mode_source, 16);
    out += str_field("gl_renderer", info.gl_renderer, 128) + str_field("gl_version", info.gl_version, 128) +
           bool_field("gles2", info.gles2) + int_field("presets", info.presets) +
           bool_field("crtc_mode_valid", info.crtc_mode_valid);
    if (info.crtc_mode_valid) out += str_field("crtc_mode", info.crtc_mode, 32);
    return out + "}";
}

std::string event_presenting(bool modeset, double master_ms, bool crtc_lit) {
    return open("presenting") + bool_field("modeset", modeset) + num_field("master_ms", master_ms) +
           bool_field("crtc_lit", crtc_lit) + "}";
}

std::string event_preset(std::string_view file, bool locked, std::string_view rung,
                         std::string_view cause, bool cut) {
    return open("preset") + str_field("file", file, MAX_PRESET_NAME_BYTES) + bool_field("locked", locked) +
           str_field("rung", rung, 32) + str_field("cause", cause, 32) + bool_field("cut", cut) + "}";
}

std::string event_loading(std::string_view file) {
    return open("loading") + str_field("preset", file, MAX_PRESET_NAME_BYTES) + "}";
}

std::string event_skip(std::string_view file, std::string_view reason, std::string_view message, double fps) {
    std::string out = open("skip") + str_field("preset", file, MAX_PRESET_NAME_BYTES) + str_field("reason", reason, 64);
    if (!message.empty()) out += str_field("message", message, 256);
    // Rounded down, never to nearest: the BEAM compares the stored value
    // with a later minimum, and a failing 28.96 must not read back as 29.0.
    if (fps >= 0) out += num_field("fps", std::floor(fps * 10) / 10);
    return out + "}";
}

std::string event_error(std::string_view reason, std::string_view message) {
    std::string out = open("error") + str_field("reason", reason, 64);
    if (!message.empty()) out += str_field("message", message, 512);
    return out + "}";
}

std::string event_play_refused(std::string_view preset, std::string_view reason) {
    return open("play_refused") + str_field("preset", preset, MAX_PRESET_NAME_BYTES) +
           str_field("reason", reason, 32) + "}";
}

std::string event_user_reloaded(size_t presets, size_t added, size_t removed, size_t rejected) {
    return open("user_reloaded") + int_field("presets", static_cast<long long>(presets)) +
           int_field("added", static_cast<long long>(added)) + int_field("removed", static_cast<long long>(removed)) +
           int_field("rejected", static_cast<long long>(rejected)) + "}";
}

std::string event_selection(int64_t gen, size_t eligible, bool playlist_fallback, bool hidden_fallback) {
    return open("selection") + int_field("gen", gen) + int_field("eligible", static_cast<long long>(eligible)) +
           bool_field("playlist_fallback", playlist_fallback) + bool_field("hidden_fallback", hidden_fallback) +
           "}";
}

std::string event_exiting(std::string_view reason) {
    return open("exiting") + str_field("reason", reason, 64) + "}";
}

std::string event_stats(const StatsSnapshot& s) {
    std::string out = open("stats");
    if (s.refresh_hz > 0) {
        out += str_field("mode", s.mode, 64);
        out += str_field("mesh", s.mesh, 32);
        out += bool_field("cache_hit", s.cache_hit);
        out += int_field("scaled_flips", s.scaled_flips);
        out += int_field("compact_flips", s.compact_flips);
        out += int_field("direct_frames", s.direct_frames);
        if (!s.composite.empty()) {
            out += str_field("composite", s.composite, 32);
            out += bool_field("composite_trial", s.composite_trial);
        }
        if (s.split_frames) out += int_field("split_frames", s.split_frames);
        out += int_field("mesh_changes", s.mesh_changes);
        out += num_field("mesh_ms", s.mesh_ms, 3);
        if (s.flip_draws >= 0) out += int_field("flip_draws", s.flip_draws);
        out += int_field("feedback_options", s.feedback_options);
        out += num_field("refresh_hz", s.refresh_hz, 3);
        out += int_field("rendered_frames", s.rendered_frames);
        out += int_field("borrowed_frames", s.borrowed_frames);
        out += int_field("flip_samples", s.flip_samples);
        if (s.flip_samples) {
            out += num_field("flip_p50_ms", s.p50, 3);
            out += num_field("flip_p95_ms", s.p95, 3);
            out += num_field("flip_p99_ms", s.p99, 3);
        }
    }
    out += num_field("fps", s.fps);
    out += num_field("frame_ms", s.frame_ms);
    out += num_field("frame_ms_max", s.frame_ms_max);
    out += num_field("flip_ms", s.flip_ms);
    out += int_field("frames", static_cast<long long>(s.frames));
    out += int_field("late", static_cast<long long>(s.late));
    out += str_field("rung", s.rung, 32);
    out += int_field("interval", s.interval);
    if (s.temp_c >= 0) out += num_field("temp_c", s.temp_c);
    if (s.arm_mhz >= 0) out += int_field("arm_mhz", s.arm_mhz);
    if (s.gpu_ms >= 0) out += num_field("gpu_ms", s.gpu_ms);
    out += str_field("preset", s.preset, MAX_PRESET_NAME_BYTES);
    out += int_field("pcm_ok", static_cast<long long>(s.pcm_ok));
    out += int_field("pcm_silent", static_cast<long long>(s.pcm_silent));
    out += int_field("warmups", static_cast<long long>(s.warmups));
    out += num_field("warmup_ms_max", s.warmup_ms_max);
    out += int_field("shader_stages", static_cast<long long>(s.shader_stages));
    out += int_field("cached_stages", static_cast<long long>(s.cached_stages));
    out += int_field("stderr_discarded", static_cast<long long>(s.stderr_discarded));
    return out + "}";
}

}  // namespace md
