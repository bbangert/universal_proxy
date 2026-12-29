# milkdrop_renderer

Full-screen [projectM](https://github.com/projectM-visualizer/projectm)
(MilkDrop presets) on the HDMI output, for the "MilkDrop" TV display mode.
A port binary owned by `UniversalProxy.Display.MilkDrop`: it takes the
display over from Emerge (DRM master handover), renders presets driven by
the HDMI Sendspin player's PCM tap, and gives the display back.

Targets: **rpi3** (Mesa vc4, GLES 2.0 through our projectM fork's ES2
backend), **rpi4** and **rpi5** (Mesa v3d, the fork's GLES 3 path: upstream's,
except that blur passes render directly into the blur textures, since v3d
overruns the texture on upstream's framebuffer-to-texture copy). The host builds only the GL-free core and its unit tests.

## Command line

```
milkdrop_renderer --mode 1280x720 --pack-dir DIR --ladder 640x360,480x270
                  --rotate-s 20 --min-fps 20 --skip-file PATH
                  [--high-frequency] [--locked FILE] [--pcm-ring PATH]
                  [--connector HDMI-A-1] [--user-dir DIR] [--selection-file PATH]
```

| Option | Meaning |
|---|---|
| `--mode WxH[@Hz]` | The CRTC mode to present on. Keep Emerge's mode: a different pixel clock under a running HDMI audio stream leaves vc4's N/CTS stale, so the mode the CRTC scans out when the renderer starts (Emerge's) is used whenever it fits. `WxH` (what the BEAM passes): the CRTC's mode if it is that size and progressive, whatever its refresh (50, 60, 120 Hz); otherwise the connector's preferred mode at that size, else its highest refresh at that size. `WxH@Hz`: the CRTC's mode if it is that size, progressive and within 0.5 Hz; else the offered mode closest to Hz within 0.5 Hz (1280x720 comes at 60 and 59.94). No fitting mode: `exiting` `output`. |
| `--connector NAME` | The connector to present on, by its kernel name (`HDMI-A-1`, `HDMI-A-2`: `<type>-<n>`, 1..32 of `[A-Za-z0-9-]`); it must be connected, or `exiting` `output` — never another connector. Without it, the first connected HDMI connector. The BEAM passes the one Emerge drives. |
| `--card DEV` | The DRM card node to open (default `/dev/dri/card0`). The BEAM passes the one Emerge drives (the card whose sysfs entries have the connector), since that isn't card0 on every board. |
| `--pack-dir DIR` | The extracted preset pack (layout below). |
| `--ladder WxH,...` | Internal render resolutions, highest first, each smaller than the last. The renderer steps down per preset and skips a preset past the last rung. |
| `--rotate-s N` | Auto-rotation interval, seconds. |
| `--profile performance` or `--profile quality` | Enable [live rendering modes](#performance-and-quality) on GLES3. |
| `--min-fps F` | The frame rate a preset must hold (default 20; 1..240); see "Cost guard". The BEAM passes the user's setting (20..30 on rpi3, 20..60 on rpi4/5, in steps of 5). |
| `--skip-file PATH` | Presets never to load: one preset id per line (`user/` ids included). A missing file is an empty list. |
| `--high-frequency` | Include `high_frequency/` presets (photosensitivity; off by default; see "Photosensitivity filter"). |
| `--locked FILE` | Start locked on this preset id (a pack or a `user/` one; hidden or off the playlist is fine). If it isn't eligible (a `high_frequency` one while they are off, skipped, an rpi3 `skip`, or unknown): `error` `locked_refused` (`message`: `<why>: <id>`) and an unlocked random start. |
| `--pcm-ring PATH` | The PCM tap ring (`/run/up-pcm-<client_id>`). Without it, or while it has no fresh audio, presets get silence. |
| `--user-dir DIR` | Uploaded presets (see "User presets"). Optional; a missing or bad `DIR/manifest.json` is no user presets, never fatal. |
| `--selection-file PATH` | Favourites, hidden presets and the playlist (see "Selection"). Optional; a missing file is an empty selection. |

Tuning and check knobs (not passed by the BEAM): `--blend S` (soft-cut
length, 0.5), `--interval N` (vblanks per frame: 2 on GLES2 builds, else 1), `--seed N`, `--av-offset-ms N` (added to the PCM
target time, for A/V tuning), `--master-timeout-ms N` (2000), `--mesh WxH`
(48x36), `--stats-s N` (10), and `--headless-frames N` / `--simulate-kms` /
`--test-tone` (see "Checks").

A bad command line prints `error` (`reason: "usage"`) and `exiting`
events and exits 2.

## Protocol

One JSON object per line in each direction. stdout carries protocol lines
only, each under 4096 bytes (an oversize line is replaced by an
`error`/`oversize_line` event). The renderer's own log lines go to the
original stderr; driver output on fd 2 is captured (see "Failure
detection"). stdin EOF means exit, in every state.

### Commands (stdin)

| Command | Effect |
|---|---|
| `{"cmd":"take"}` | Poll `drmSetMaster` for up to 2 s, show the prepared frame with SetCrtc in the chosen mode, start presenting → `presenting`. On timeout: `error` `master_timeout`, still prepared. While the prepared preset is being replaced (it hung the GPU, see "Failure detection"), the take waits until a replacement has loaded (`no_presets` if none can be); a `release` drops it. |
| `{"cmd":"release"}` | Stop flipping (a pending flip lands first), `drmModeCloseFB` the front buffer so it stays scanned out (never RmFB the scanout framebuffer), drop master, **keep card0 open** → `released`. Also acked when not presenting. |
| `{"cmd":"exit"}` | Release if presenting → `exiting` (`requested`), close everything, exit 0. |
| `{"cmd":"next"}` / `{"cmd":"prev"}` | Forward / back in the history (a new random pick at its end; `prev` with nothing earlier does nothing). A lock stays on and moves to the new preset. |
| `{"cmd":"lock"}` / `{"cmd":"unlock"}` | Hold / resume rotation on the current preset. |
| `{"cmd":"set_rotate","value":N}` | Rotation interval in seconds (1..3600). |
| `{"cmd":"set_high_frequency","value":B}` | Include `high_frequency/` presets; turning it off while one is rendered (playing or blending out) cuts away at once (see "Photosensitivity filter"). |
| `{"cmd":"set_profile","value":"quality"}` | Change a profiled renderer to `quality` or `performance` without reloading the preset. |
| `{"cmd":"set_min_fps","value":F}` | The minimum frame rate (1..240), as `--min-fps`; the current value changes nothing. Otherwise levels settled this session are forgotten, and the current preset's next window is judged against the new floor; one whose level's interval can't present it at all is skipped at once (`skip` `budget`). |
| `{"cmd":"play","preset":ID,"lock":B}` | Load preset `ID` now, through the same warm-up as `next` (`loading`, then `preset` with `cause` `play`, or `skip`), then rotate on, or stay locked on it when `lock` is true (optional, default false). Any eligible preset may be played, hidden, off the playlist or skipped included (asked for by name, a skipped one gets another try: it leaves the skip set as it loads, and a failure skips it again). Refused at once, and again if that changed by the time it runs, with `play_refused`: `unknown` (not in the catalogue, or removed by `reload_user`), `high_frequency` (while they are off), `rpi3_skip` (GLES2 builds). A failed warm-up gives the usual `skip` and `play_refused` `load_failed`; the playing preset carries on (a failure after activation cuts to a rotation pick instead, as for any candidate) and no other candidate is tried. It goes into history like a `next` pick. A pending eject (skip, filter) waits for it and follows if it fails. While not presenting (prepared, released) it loads in the next loop round, or first thing in a `take` that follows it, so the take shows the played preset; other switches (`next`, `prev`) still wait for presenting. `ID` must be a valid preset id (below), else `bad_command`. |
| `{"cmd":"reload_user"}` | Re-read `--user-dir`'s manifest (see "User presets") → `user_reloaded`. A bad manifest keeps the user presets loaded and gives `error` `user_manifest`. |
| `{"cmd":"reload_selection"}` | Re-read `--selection-file` → `selection`. A bad file keeps the selection in force and gives `error` `selection`. |
| `{"cmd":"clear_skips"}` | Forget every skip, the `--skip-file`'s and this session's, and re-deal the rotation; no answer. A preset that fails again is skipped again. |

A malformed or unknown command gives `error` with `reason: "bad_command"`.
Lines over 4096 bytes are dropped whole; the longest `play` (a 1024-byte id
with every byte escaped) fits.

### Events (stdout)

| Event | Fields |
|---|---|
| `prepared` | `mode` (the chosen mode, e.g. `1280x720@60`), `connector` (e.g. `HDMI-A-1`; with `--simulate-kms` the `--connector` given, if any), `mode_source` (how `mode` was chosen: `crtc` — the CRTC's at open, no modeset; `closest` — `WxH@Hz`'s nearest offered; `preferred` / `highest` — `WxH` without a fitting CRTC mode; absent in the check modes), `gl_renderer`, `gl_version`, `gles2`, `presets` (eligible count), `crtc_mode_valid` and `crtc_mode` (only when valid): what the CRTC scanned out when the card was opened. GL is up, the first preset warmed and a frame rendered; not master. |
| `presenting` | `modeset` (true = the mode set differs from the last one scanned out before the handover: the CRTC's at take if it still had one, else the one in `prepared`), `master_ms`, `crtc_lit` (the CRTC still had a mode at take; Emerge's stop detaches it, so this is normally false and SetCrtc re-enables the CRTC, at the same timing when `modeset` is false). |
| `released` | Ack for `release`. |
| `loading` | `preset` (preset id): about to load and warm up this preset; written before any GPU work for it (its level, preload, warm-up frame), for every candidate tried (a failed one is followed by `skip`). A vc4 GPU hang can reset the whole device (the kernel logs `[drm] Resetting GPU.` and the Pi reboots within seconds); the BEAM persists this so the preset is skipped after the reboot. A `preset` event that keeps the same preset (`lock`, `unlock`, `profile`, `step_down`) has no `loading` before it. |
| `preset` | `file` (preset id), `locked`, `rung` (internal WxH), `cause` (`start`, `take`, `rotate`, `next`, `prev`, `play`, `eject`, `lock`, `unlock`, `step_down`), `cut` (true = no blend). `eject` is also the cut away from a `high_frequency` preset (it can name the preset already playing: its blend in was completed). Sent whenever the showing preset, its lock or its rung changes. |
| `skip` | `preset`, `reason`, optional `message` (the first line of the error), `fps` (with `budget`, when a window was measured: the preset's last measured frame rate rounded down to one decimal, which the BEAM keeps so a lower minimum can bring it back): the preset can't be drawn here (persist it for this pack version). Reasons: `register_allocate` (vc4 register allocation failed), `translate_error` / `compile_error` / `link_error` (a warp or composite shader failed and projectM fell back to its default), `shader_error` (another error-level projectM log during the warm-up), `load_failed` (unreadable or unparsable preset), `draw_dropped` (sentinel pixel untouched), `budget` (below the floor at the last rung), `gpu_hang` (the kernel reset the GPU while it was loading or showing; `message` is the kernel's line; see "Failure detection"). |
| `stats` | Every `--stats-s`, in every phase (the BEAM's liveness signal, see "Failure detection"): `fps` (presented), `frames`, `flip_ms` (mean flip-to-flip), `frame_ms` / `frame_ms_max` (CPU render + submit), `late` (flips past their slot), `rung`, `interval`, `temp_c`, `arm_mhz`, `gpu_ms` (only with `GL_EXT_disjoint_timer_query`, which vc4 lacks), `preset`, `pcm_ok` / `pcm_silent` (frames with ring audio / silence), `warmups`, `warmup_ms_max`, `shader_stages` / `cached_stages` (translated shader stages warmed up, and those read from the pack's shader cache), `stderr_discarded` (driver stderr bytes dropped). |
| `play_refused` | `preset`, `reason` (`unknown`, `high_frequency`, `rpi3_skip`, `load_failed`): a `play` that didn't happen. |
| `user_reloaded` | `presets` (live user presets), `added` (new ids, or ids back after a removal), `removed`, `rejected` (manifest entries dropped as malformed): `reload_user` done. |
| `selection` | `gen` (the file's), `eligible` (presets rotation picks from now), `playlist_fallback` (the playlist is on but nothing on it can rotate, so rotation uses every unhidden eligible preset), `hidden_fallback` (every eligible preset is hidden, so rotation ignores hidden): after each `reload_selection`, and, when there is a `--selection-file`, after `prepared` and after a `clear_skips` or `play` that unskipped a preset. |
| `error` | `reason`, optional `message`: a non-fatal problem (`bad_command`, `master_timeout`, `take_failed`, `driver`, `register_allocate`, `thermal_drop`, `locked_refused`, `user_manifest`, `selection`, …), or the cause just before a failing `exiting`. |
| `exiting` | `reason`: `requested`, `eof`, `signal`, `thermal`, `headless_done` (`--headless-frames`; exit 0), or a failure — `manifest`, `no_presets`, `output`, `gl`, `projectm`, `kms`, `output_lost`, `poll` (exit 1), `usage` (exit 2). |

### Handover

1. Start the renderer while Emerge runs. It opens card0 (dropping master
   if it got it implicitly), builds GBM/EGL/GL and projectM, loads and
   warms the first preset and renders a frame — all without master — then
   prints `prepared`.
2. Stop Emerge, send `take`. The renderer polls `drmSetMaster` (2 ms
   steps, ≤ 2 s) and SetCrtc's the prepared frame → `presenting`.
3. Send `release`, start Emerge once `released` arrives (the renderer
   still holds card0, so fbcon doesn't relight the console in between),
   then send `exit`.

**Exit is bounded.** Once an exit is decided (`exit`, stdin EOF, a
failure) or SIGTERM/SIGINT arrives, a watchdog gives the shutdown 1 s:
`exiting` comes first, then teardown (projectM, GL, GBM, card0, the stderr
reader); past the budget the renderer logs, emits `exiting` if it hadn't
and `_exit`s with the same code. The budget starts at the decision, before
anything is written about it, and the watchdog's own log line and
`exiting` are best effort (non-blocking, ~150 ms at most), so a full
stdout or stderr can't hold the exit up. Commands after an `exit` (in the
same read or later) are ignored. The scanout is left as it is; the
renderer never RmFBs a framebuffer it doesn't own. The card fd is
non-blocking, and a flip event is only dispatched while one is awaited
(a `release` can consume the pending flip itself).

## Photosensitivity filter

While `high_frequency` presets are off (the default):

- no pick returns one: start, rotation, `next` / `prev` (history entries
  are passed over), `--locked` and `play` (refused, see above);
- the renderer tracks what projectM renders, the playing preset and,
  during a blend, the outgoing one, as `high_frequency` or not as they
  were loaded (a `reload_user` that clears an upload's tag doesn't change
  what is on screen; one that sets it counts at once). When either is
  `high_frequency` (the filter was just turned on, mid-blend in either
  direction), it cuts at once, never blends: to the playing preset when
  that one is eligible (its blend completes; one whose tag was cleared is
  reloaded as its file is now), else to a random eligible one. A frame rendered but
  not yet submitted is dropped, and no frame is rendered until the cut
  has happened (a failed batch holds the last frame on screen). A `take`
  cuts before its first frame.

## Pack layout

The pack is produced by the Phase 4 pipeline and extracted to
`/data/milkdrop/<version>/`:

```
<pack>/
  manifest.json       required
  presets/            the .milk files, possibly in subfolders (high_frequency/, ...)
  textures/           the texture search path (projectM matches lowercase basenames)
  shaders/<hash>.glsl pre-translated GLSL ES 1.00 (rpi3; see "Shader cache")
  README, NOTICE      provenance and licence notes
```

A **preset id** is the preset's path under `presets/`, e.g.
`Geiss - Chrome.milk` or `high_frequency/xyz.milk`. Ids are what
`--skip-file`, `--locked`, `play`, the selection file and the `preset` /
`skip` events carry. A valid id is relative, has no `.`/`..`/empty segment
and no control characters, is valid UTF-8, ends in `.milk` and is at most
1024 bytes; others are dropped from the manifest. Ids under `user/` are
reserved for user presets: pack entries there are dropped (counted as
rejected).

`manifest.json`:

```json
{
  "format": 1,
  "version": "2026.11.1",
  "presets": [
    {
      "file": "Geiss - Chrome.milk",
      "tags": ["extreme"],
      "rpi3": {"rung": "640x360", "frame_ms": 22.0},
      "compile_ms": 120,
      "eval_ms": 2.4
    },
    {"file": "high_frequency/x.milk", "tags": ["high_frequency"],
     "rpi3": {"rung": "skip", "reason": "register_allocate"}}
  ]
}
```

| Field | Meaning |
|---|---|
| `format` | Must be 1 when present. |
| `version` | The pack version (informational here; the BEAM keys skips by it). |
| `presets[].file` | The preset id (required). Duplicates and invalid ids are dropped. |
| `tags` | Strings. `high_frequency` (or a `high_frequency/` path) puts a preset behind `--high-frequency`. |
| `rpi3.rung` | The rpi3 sweep's verdict: the largest internal resolution that held the budget (`"WxH"`), or `"skip"` (with `reason`). GLES2 builds start the preset at the first ladder rung no larger than it and never play `skip` presets. GLES3 builds (rpi4/5) ignore `rpi3` and rely on the runtime guard. Shorthand: `"rpi3": "skip"` or `"rpi3": "640x360"`. |
| `rpi3.frame_ms` | Whole-frame vc4 time at that rung. Over 25 ms, a GLES2 build cuts to the preset instead of blending (a blend renders two presets). |
| `compile_ms` | rpi3 shader compile time. Over 600 ms, rotation picks the preset at half weight: later in a deal on average (it is still played as often). |
| `eval_ms` | Per-frame expression eval time (informational). |

Unknown fields are ignored.

### User presets

Uploads live outside the pack (the BEAM never writes into it), in
`--user-dir`:

```
<user>/
  manifest.json       BEAM-generated, same format as the pack's; optional
  presets/            the uploaded .milk files
  textures/           their textures
```

- **Ids** are `user/` + the entry's `file`, which resolves to
  `<user>/presets/<file>`; one whose prefixed id isn't valid (too long) is
  rejected. A missing manifest (or no `--user-dir`) is no user presets; a
  malformed one is logged and reported (`error` `user_manifest`), and the
  pack plays alone. Never fatal.
- **Fields.** The BEAM writes `file`, `tags` and optionally `sha256` (the
  file's content hash; `rpi3`, `compile_ms` and the like are absent:
  uploads are not swept). A `high_frequency` tag puts
  an upload behind `--high-frequency` like a pack preset. The
  `high_frequency/` path rule applies to `file` as written, before the
  `user/` prefix; the BEAM writes flat names, so for uploads only the tag
  counts.
- **Shaders.** The pack's shader cache simply misses for them: they are
  translated at load (on rpi3 about 42 ms p50, 107 ms p99 more warm-up).
- **Textures.** The search path is `[<pack>/textures, <user>/textures]`:
  projectM takes the first file with a matching lowercase name, so a pack
  texture wins a clash. projectM rescans it at each preset load, so new
  uploads' textures need no restart, and its random textures
  (`sampler_randNN`) are drawn from both directories. It caches a texture
  by name once loaded, so when `reload_user` finds the manifest's
  `textures` list changed (a file or `sha256` added, replaced or gone) it
  sets the search path again, which rebuilds projectM's texture manager:
  later loads read the files afresh, and the preset playing keeps the
  textures it holds.
- **`reload_user`** re-reads the manifest. Entries are never erased or
  moved: new ids are appended, listed ones refreshed in place (their tags,
  e.g. a `high_frequency` toggle; an upload flagged `high_frequency` while
  rendered with the filter off is cut away at once), and ids no longer
  listed are tombstoned. A tombstoned preset is never picked again
  (rotation, `next`/`prev`, which pass over it, `play` → `unknown`); if it
  is playing it carries on until the next switch, and while locked it
  stays until `unlock`/`next` (then rotation moves on). An id that comes
  back revives its entry with the new fields; projectM reads the file at
  each load, so a replaced file plays its new content from its next load.
  A refreshed or revived id whose `sha256` differs (or is absent) is
  measured afresh by the cost guard at that load (its settled level and
  measured frame rate are forgotten); if it is playing, the old content
  keeps its level and its measurements no longer count for the id.
- **Skips** are by id: a `--skip-file` entry or a skip this session holds
  for a `user/` id like any other, for the whole session (a replaced file
  is retried at the next start, when the BEAM's skip file no longer lists
  it). `clear_skips` empties the set at once; an explicit `play` of a
  skipped id takes it out. `--locked` still refuses a skipped id.

### Selection

`--selection-file` (BEAM-written, read whole, at most 1 MiB):

```json
{"gen": 12, "favourites": ["a.milk"], "hidden": ["user/b.milk"],
 "playlist": ["a.milk", "c.milk"], "playlist_enabled": true}
```

Every field is optional (`gen` 0, lists empty, playlist off). Ids that
aren't valid preset ids are dropped; unknown ones are kept, so a playlist
may name an upload a later `reload_user` adds. A wrong type, malformed JSON
or an oversize file is an `error` `selection`: at start nothing is applied,
on `reload_selection` the selection in force stays.

Precedence, applied on every pick:

- the skip list and the photosensitivity filter always apply (and on
  GLES2 the rpi3 `skip` verdict): those presets are not eligible;
- rotation (the timer, `next` past the end of history, ejects) picks
  from the first non-empty of: the eligible, unhidden presets on the
  playlist (while it is enabled); the eligible, unhidden ones (the
  `selection` event's `playlist_fallback`); every eligible one
  (`hidden_fallback`). A selection never ends rotation: only running out
  of eligible presets exits (`no_presets`);
- `next`/`prev` through history pass over hidden presets;
- favourites play three times as often: rotation deals one ticket per
  preset of the pool and three per favourite, spread so a preset's tickets
  aren't back to back, and never plays the same preset twice in a row,
  across deals too (unless it is the whole pool). So a preset plays at
  most every other pick: in tiny pools a favourite's share is capped
  there (with one other preset they alternate; with two others it plays
  about half the time instead of 3/5), and the tickets that can't be
  played are dropped rather than carried over without bound. The GLES2
  half weight for `compile_ms` over 600 only orders a deal (such presets
  come later in it on average);
- `play` and `--locked` may pick any eligible preset, hidden and
  off-playlist ones included.

A new selection re-deals rotation; the playing preset is left alone, even
if it is now hidden or off the playlist, until the next switch.

### Shader cache

`shaders/` holds pre-translated preset shaders, `<key>.glsl`, where the key
is the SHA-256 of the translator version, the GLSL target, the shader stage,
the sampler declarations and the preprocessed HLSL. The renderer passes it
to `projectm_set_shader_cache_dir`; a missing file only costs a translation
at load, and other targets' files (rpi4/5 use GLSL ES 3.00) just miss. The
pack pipeline fills it with the fork's tool, with `textures/` in place
(texture names are part of the sampler declarations):

```
projectM-pretranslate-presets --target es100 <pack> <pack>/presets
```

(built with `-DBUILD_TRANSLATOR_HARNESS=ON`; it writes `<pack>/shaders/`).
The `stats` event's `cached_stages` shows the hit rate.
The pinned translator uses version 2 cache keys. Older packs still load,
but need rebuilding to restore pre-translated shader hits on Pi 3.

## How it renders

**Internal resolution.** projectM renders into an internal-resolution
FBO (the current rung), which is upscaled to the scanout size.

**Frame pipelining.** Up to three GBM buffers are in use: the one on
screen, one with a flip pending, and one being rendered. Frame N+1 is
rendered while flip N is pending, so CPU and GPU work overlap: a frame
costing 22–29 ms holds 30 fps instead of quantising to three vblanks as
a render-then-wait loop does.

**Pacing.** Frames are shown every `interval` vblanks (2 on rpi3 = 30 fps
at 60 Hz). After a flip lands at T, the next is submitted at
T + (interval − 1) · period + 2 ms, i.e. just after the vblank in between,
so it lands at T + interval · period, or later if the GPU isn't done (the
kernel waits on the buffer's fence). Each frame is rendered for its
predicted scanout time: the slot after the pending flip's.

**Frame rate.** projectM is told the presented rate (refresh / interval)
whenever the guard's level changes, so per-frame preset expressions keep
their speed at interval 2.

**Clock.** projectM time advances by the predicted presentation interval
(clamped to 1–100 ms per frame), excluding warm-up stalls, so animation
and blends don't jump after a hold.

**Cost guard.** CPU timers miss GPU-bound work (a noise preset measured
8.9 ms of CPU and ran at 20 fps), so the guard works on DRM flip-event
timestamps. Per preset, after 15 settle frames and outside blends, it
takes windows of 60 flips; the mean interval (worst one dropped) gives
the fps. Levels walk down a ladder of (rung, interval):

- interval 1 targets (rpi4/5): (r0, 1) must hold 90 % of the refresh,
  then (r0, 2), (r1, 2), …;
- rpi3: (r0, 2), (r1, 2), ….

`--min-fps` (20 by default) is the frame rate a preset must hold, capped at
what the start interval can present (refresh / interval: 30 on rpi3 at
60 Hz). A window holds it at `--min-fps` − 1 or more: 20 fps = 3 vblanks
measures just under 20 with jitter (and at 59.94 Hz), so the default
accepts 19. Levels at interval ≥ 2 must reach that floor; a level whose
interval can't present it (refresh / interval below the floor, e.g. 30 fps
levels under a minimum of 35) is passed over. The interval-1 level must
also hold 90 % of the refresh while an interval-2 level could hold the
floor (a steady half rate beats a jittery full one); with a higher
minimum it needs only the floor. Below its floor, step down to the next
level that can present it; with none left, `skip` (`budget`, with the
measured `fps`). A preset keeps the level it settled on for the session,
until `set_min_fps` changes the floor.

**Warm-up (P8).** Before a preset is shown, projectM preloads it
(`projectm_preload_preset_file`): parse, translate (or read the shader
cache), compile, and one draw clipped to a pixel, so vc4's backend compile
(done at first draw, p50 175 ms) happens while the last presented frame
stays on screen and the playing preset is untouched. A clean preload is
activated (`projectm_activate_preloaded_preset`, blend or cut), one frame is
rendered off-screen at a frozen clock over the sentinel (below), and a
1-pixel readback waits for the GPU. A failed preload is discarded and the
playing preset carries on. So is a failed activation: the projectM fork
then discards the preloaded preset itself and keeps the playing one and any
running blend; the candidate is skipped (`load_failed`, with the message
projectM reported) and the next one is tried.

**PCM.** Each frame takes the 576 frames of audio whose last frame plays at
the frame's predicted scanout time. Flip times are CLOCK_MONOTONIC and the
ring's `t_end_us` is CLOCK_MONOTONIC_RAW, so a RAW − MONOTONIC offset is
sampled at start and every 10 s. No ring, no stream, an underrun gap or a
target more than a chunk past the newest audio reads as no data and gives
silence (presets decay); a read the writer overtook is retried. The ring is
reopened if the player replaces the file. `src/pcm_tap.h` is a verbatim copy of
`c_src/sendspin_player/src/pcm_tap.h` (a test keeps them identical).

## Failure detection

- **stderr.** fd 2 is redirected into a pipe drained by a thread (Mesa
  writes from the render thread; an undrained pipe would block it). Lines
  with `Failed to register allocate` count as register-allocation
  failures; the first line of `MESA: error`, `MESA-LOADER`, `libEGL error`
  messages is reported as an `error` event (at most 20 per run). Everything
  else — the ~420 KB QIR dump per failing shader in particular — is
  discarded, never forwarded.
- **Attribution.** Each warm-up writes a marker to fd 2 and waits for the
  reader to reach it, so a failure is pinned to the preset that caused it.
- **Sentinel pixel.** The internal target is cleared to magenta with alpha
  0 before the warm-up frame; if its centre pixel still holds that after
  the frame, the draw was dropped. projectM's output reaches our target
  through a final copy/blend, so this catches a dropped frame, not a single
  dropped preset stage; stderr is the primary channel for those.
- **projectM.** The preload's load result (the fork's
  `projectm_set_preset_load_result_event_callback` and return status)
  gives `translate_error`, `compile_error`, `link_error` or `load_failed`,
  with the failing stage and message; other error-level log messages during
  the warm-up give `shader_error`.
- **GPU resets.** Some presets hang the vc4 GPU on rpi3. The kernel logs
  `[drm] Resetting GPU.` (v3d: `Resetting GPU for hang.`) and usually
  recovers, but a reset can also take the whole device down about 7 s
  later. The renderer (root) follows `/dev/kmsg` from its end (opened
  non-blocking at start; unavailable means no watch, logged): it is read
  right after each warm-up's GPU wait and once per loop round. A reset
  seen after a warm-up fails that candidate (`skip` `gpu_hang`); one seen
  otherwise is blamed on the candidate whose warm-up failed within the
  last second, else on the preset showing, which gets `skip` `gpu_hang`
  and is never rendered again: its unsubmitted frame is dropped, no frame
  is rendered until a replacement has loaded (selection batches run each
  loop round, in every phase), and the switch is a cut, never a blend. A
  `take` waits for the replacement. The kernel log is also read before
  each round's commands, so a `take` never shows a preset whose reset was
  already logged. The `skip` goes out before anything else, so the BEAM
  can persist it before a fatal reset. Throttle: one `gpu_hang` skip per
  preset per run, and a reset within 3 s of the last one seen is taken as
  the same hang.
- **Device resets.** A fatal reset leaves no time for any of that, so the
  `loading` event, sent before each warm-up, lets the BEAM persist the
  preset being loaded and skip it (`device_reset`) after the reboot.
- **Hangs and crashes (BEAM side).** projectm-eval caps each `loop` and
  `while` at about 1 M iterations, but nested ones multiply, so a preset
  can stop the renderer's only thread for hours: no flips, no events, and
  neither the cost guard nor the exit guard runs. The BEAM takes a
  renderer that writes nothing for 30 s, or sends no `preset` or `skip`
  within 10 s of a `loading`, as hung: it skips the preset loading (else
  the one showing) with reason `hang` and SIGKILLs the renderer. A
  non-zero exit or a signal while a `loading` is unanswered, with no
  `exiting` before it, skips that preset with reason `crashed`.
- **Memory.** Preset `megabuf`s can reach about 256 MiB on rpi3, so the
  renderer sets its own `oom_score_adj` to 1000 at start: the OOM killer
  picks it rather than the BEAM (a kill mid-warm-up is a `crashed` skip).

A failed preset is skipped and reported. A preload failure leaves the
playing preset (and its blend) alone, so the next pick blends in as usual;
a failure after activation holds projectM's blend slot, so the renderer
cuts past it. At most 8 candidates are tried in one go; then the loop runs
(commands, and frames of the playing preset unless a failed one was
activated) and selection resumes. Only when no eligible preset is left
does the renderer exit (`no_presets`).

stderr is synced before a warm-up's baseline is taken, so output of
earlier frames isn't pinned on the incoming preset; if a sync times out, a
register-allocation failure in that window is logged but not attributed.

## Thermal guard

`/sys/class/thermal/thermal_zone0/temp` is read once a second. At ≥ 78 °C
for 10 s the lowest allowed rung drops by one for the session (once,
`error` `thermal_drop`); at ≥ 83 °C the renderer releases and exits
(`exiting` `thermal`, exit 0). `stats` reports the temperature and the ARM
clock (`scaling_cur_freq`). A heatsink is recommended on rpi3.

## Building

`mix compile` builds it through `Mix.Tasks.Compile.MilkdropRenderer`
(device targets: rpi3 with `-DMILKDROP_GLES2=ON`, rpi4/rpi5 GLES 3; the
host: `-DMILKDROP_CORE_ONLY=ON`). projectM comes from
`bbangert/projectm` via FetchContent, pinned by SHA in `CMakeLists.txt`,
built static at -O2 with the playlist library off. The renderer needs the
fork's APIs (shader cache, preload, load results) and, on rpi4/rpi5, its
direct-render blur passes.

### Firmware defaults

The `rpi3`, `rpi4` and `rpi5` builds set `MILKDROP_OPTIMIZED=ON`.
The [Pi rendering branch](https://github.com/bbangert/projectm/tree/pi/render-optimizations)
contains the engine optimizations. CMake builds the pinned revision directly.
Universal Proxy selects the runtime defaults and passes the GLES3-only
`PROJECTM_LINE_AA` and `PROJECTM_TEXEL_OFFSETS` switches to the fork.
All three use direct output, adaptive mesh, fast selection, refresh-aware
pacing and RAM-only performance history.

Pi 4 defaults to `:probe_composite` in both rendering modes. It uses
mask 1023 for classic direct output, frame-invariant calculations,
extended arithmetic and double-precision NEON mesh evaluation. It enables
`--refine-mesh`, `--intermediate-size`, `--predictive-selection` and
`--sample-gpu`. On the standard Pi 4 Performance ladder at 99 Hz or
higher, `--fine-selection` adds 816×459 between 832×468 and 768×432.
During automatic descent, the renderer tries that size only at full
refresh after at least 15 measured frames with a 48×36 mesh costing
8% or more of the refresh period. The usual cadence checks still apply.
Both profiles probe higher feedback and composite sizes. At display
takeover KMS tests the sizes from both profiles so a live profile change
can still use direct output. Compare with `:probe_resolution` to isolate
composite probing, or `:fine_selection` to disable both probes.

Pi 3 and Pi 5 default to `:mesh_arithmetic` with feedback mask 63.
In Audio → MilkDrop, **Experimental rendering optimizations** lets owners
of those boards opt in for the next MilkDrop session. It defaults to off.
Pi 3 enables mesh refinement and mask 255 while preserving GLES2 pacing
and the existing size ladder. Pi 5 uses the predictive pipeline (mask 255) with the Pi 5
ladder and the saved rendering mode. Neither board has had physical HDMI
validation for these options. The setting stores a single preference.
Preset performance history stays in RAM. An explicit benchmark still
takes precedence.

Hardware scaling requires a successful DRM plane test for the chosen
size. Unsupported sizes use GL.

Pi 4 and Pi 5 also receive the saved [rendering mode](#performance-and-quality).
Pi 3 keeps the GLES2 backend, preset exclusions and starting size hints,
the 640×360 and 480×270 ladder, and one frame every two vblanks.
GLES3-only attachment and framebuffer operations remain guarded in projectM.
Use the `:baseline` benchmark setting to compare the original path and
delete the setting to restore the board default.

For a normal firmware build, leave `MILKDROP_PROJECTM_SOURCE_DIR` unset.
For local development, use a checkout of the pinned Pi branch with its
bundled evaluator initialized. Changes to that checkout are compiled directly.

```sh
git -C /workspaces/projectm submodule update --init vendor/projectm-eval
MILKDROP_PROJECTM_SOURCE_DIR=/workspaces/projectm mise run firmware -- rpi3
```

CMake warns when the checkout's HEAD isn't the pinned SHA. projectM's ES2
build clamps the mesh to (w+1)·(h+1) ≤ 65536 (16-bit indices) and warns
above 254x256.

Unit tests (host, no GL): `test/milkdrop_renderer_unit_test.exs` builds
and runs `milkdrop_renderer_unit_tests` — protocol and JSON, options,
connector and mode selection (`src/output_select.h`), manifest and skip list, the user manifest (`user/` ids,
reserved ids dropped, reloads with tombstones and stable entries), the selection file and its precedence (hidden,
playlist and its fallbacks, favourite tickets), `play` and its refusals, rotation and history, the photosensitivity
filter (picks, history, lock, blends in and out), preset selection
batches and exhaustion (a failed activation included), the switch state (held frames, cuts, a
`take` that waits for a replacement, recovery batches), the cost guard ladder, frame pacing, the poll-round
dispatch order (reset check before commands), the command drain (nothing after `exit`), the exit guard
(a hung shutdown still exits in budget, full stdout/stderr included), the
test tone's tempo,
the thermal guard, the stderr classifier and capture, the GPU reset
watch (kmsg parsing, following a file from its end, the throttle), and PCM ring
alignment against sendspin_player's real ring writer.

## Checks

`--headless-frames N --card /dev/dri/renderD128` renders N frames
off-screen without KMS, flips or master (frames back to back, each waiting
for the GPU), with rotation, warm-ups, the guard and the skip paths
running, then exits with `exiting` `headless_done`. It doesn't touch card0,
so it can run next to Emerge to check a build or a pack on a device.

`--simulate-kms --card /dev/dri/renderD128` runs the normal protocol
(`prepared`, `take`, presenting, `release`, `exit`) without a display:
master and SetCrtc are simulated, and flips "land" at each vblank of the
mode through a timer fd (60 Hz for a `WxH` mode). Pacing, the cost guard, warm-ups and the exit
paths run as on HDMI, so a release/exit sequence can be checked next to
Emerge.

`--test-tone` feeds a synthetic beat (120 BPM kick, hi-hat, sine sweep)
whenever the ring gives silence, for visual checks without a playing
stream.

## HDMI baseline and output-copy experiment

Use the same firmware binary for both trials. The build already includes
[borrowed output](https://github.com/bbangert/projectm/commit/41aa13bfb7a4a0435e1858b7f1e8a03170f5e2c4) and the later optimizations.
Select the paths at runtime using the benchmark settings below.
Both use the normal display handover and existing cost guard.

The experiment skips the final projectM copy by sampling its
output immediately in the existing GL upscaler. The preset keeps ownership.
Transitions, active user sprites and sentinel checks still use the internal
FBO. Requesting the experiment without the fork API fails at startup.

For an off-device correctness check with Mesa, run this from the repository
root. Set `MILKDROP_PROJECTM_SOURCE_DIR` to the absolute path of the same
checkout described above. Set `MILKDROP_OPTIMIZED=ON` to allow the
firmware’s optional GLES3 features.

```sh
for gles2 in ON OFF; do
  build=$(mktemp -d)
  cmake -S c_src/milkdrop_renderer -B "$build" -DMILKDROP_GLES2="$gles2" \
    -DFETCHCONTENT_SOURCE_DIR_PROJECTM="${MILKDROP_PROJECTM_SOURCE_DIR:?Set the Pi fork projectM checkout path}" \
    -DMILKDROP_OPTIMIZED=ON -DMILKDROP_BORROW_TEST=ON -DCMAKE_BUILD_TYPE=Release
  cmake --build "$build" --target milkdrop_borrow_test -j4
  EGL_PLATFORM=surfaceless LIBGL_ALWAYS_SOFTWARE=1 "$build/milkdrop_borrow_test"
done
```

For HDMI trials on a test device, set the variant in IEx before entering
MilkDrop. Leave and re-enter MilkDrop after changing the variant. Use a
test profile since the normal session still persists skips and selections.

```elixir
Application.put_env(:universal_proxy, :milkdrop_benchmark, :baseline)
# While presenting, after the first full reporting period
UniversalProxy.Display.status().milkdrop.stats
# Repeat on the same locked preset with the same audio
Application.put_env(:universal_proxy, :milkdrop_benchmark, :borrow_output)
# Restore ordinary operation for future sessions
Application.delete_env(:universal_proxy, :milkdrop_benchmark)
```

The equivalent renderer flags are `--benchmark` and `--borrow-output`.
The latter enables both telemetry and the optimization. Each stats event
adds the mode, refresh_hz, configured mesh, rendered_frames, borrowed_frames
and flip_samples. Only real DRM flip intervals contribute to flip_p50_ms,
flip_p95_ms and flip_p99_ms. These are nearest-rank percentiles over the
first 32,768 positive intervals per report. No samples means no percentiles.
Rendered counts can differ from presented counts due to pipelining.

Compare complete reporting periods after warm-up at matching mode, preset,
rung and interval. Check that borrowed_frames is positive on steady trial
frames and zero on the baseline. Discard periods spanning a switch or
step-down. Compare FPS, late flips and tail intervals alongside temperature
and CPU clocks. The software test compares four deterministic frames before
upscaling and checks transition fallback. It cannot measure HDMI performance.

### Feedback and display scaling trials

[Feedback optimizations](https://github.com/bbangert/projectm/commit/e7c99771cbb31649efb795fb7f6d4a3713619c4b) are selected by a bit mask.
The renderer accepts `--feedback-options N` with the following additive bits.
Zero keeps the original feedback passes. Any explicit value enables stats.

| Bit | Change |
| --- | --- |
| 1 | Reuse the previous composite input for the warp if the scratch image is intact and vectors have not modified feedback. Classic effects that swap the scratch texture still flip. |
| 2 | On GLES3, omit the RG16F vector attachment for zero-alpha presets with no reference to mv_a in init or per-frame code. |
| 4 | Upload mesh positions, radius/angle and indices only on geometry changes. GLES2 already does this. |

The separate `--plane-scale` trial keeps full-size GBM buffers. It draws
only the internal-size image in the top left and has the primary DRM plane
scale that rectangle to the HDMI mode. This reduces fragment work while
retaining a presentation draw. After the initial full-size frame, each
ladder size is checked with an atomic test-only commit. Unsupported sizes
use GL. A failed scaled submission discards the cropped frame and disables
scaling for the rest of that take. The next full-size submission restores
the whole source rectangle. Check `scaled_flips` against `frames` in stats
to confirm hardware use. Each queued frame retains its own source size.

The `:milkdrop_benchmark` application setting
accepts `:feedback` for borrowed output plus all three bits and `:plane_scale`
for the same configuration plus hardware scaling. Neither is a default.
The optional EGL test now also compares feedback-dependent pixels and a
preset enabling motion vectors after startup, individually and combined.

### Direct composite and adaptive mesh trials

[Direct output](https://github.com/bbangert/projectm/commit/fd12c8c062df6e98fe47384c19c3ed62cf7dd416) adds two runtime options.

* `--direct-output` enables the plane scaling and borrowed output trials.
  When the internal size matches the screen or has passed the plane test,
  projectM can draw a programmable composite directly into the scanout
  surface. This removes the last textured quad. No framebuffer readback
  is required. At a preset switch the previous shader, uniforms and mesh
  can replay just that composite into a texture to seed the incoming
  preset. Warm-up checks, blends, sprites and unsupported scaling retain
  the existing paths.
* [Classic direct output](https://github.com/bbangert/projectm/commit/e03af4f742bc38b4f9c41583ee70ac56265b00d1) adds feedback bit 256.
  Use `:classic_direct` (mask 511) and compare with
  `:predictive_intermediate` (mask 255) to isolate this change.
  With folded flips enabled, classic gamma or video echo starts
  with a full-screen overwrite and subsequent filters blend in place.
  At a preset switch the renderer redraws those effects into the internal
  texture from the retained frame state. Warps that discard pixels still
  require the original target contents. Programmable composite eligibility
  stays unchanged.
* `--adaptive-mesh` enables timing and borrowed output. It can be combined
  with either scaler and excludes `--mesh`. An uncached activation starts at
  48×36. After 30 presented samples, a mean interval over 110% of budget
  with mesh evaluation consuming at least 30% of budget triggers a trial
  of 32×24, then potentially 24×18. A trial saving less than 5% of mean
  frame interval reverts one step. The normal guard resettles after each
  change. This changes warp detail and the number of expression evaluations.
  The heuristic excludes empty vertex programs, explicit mesh references,
  and common random, shared-register and buffer expressions. It cannot
  prove visual equivalence for arbitrary preset code.
* `direct_frames` counts frames drawn directly during the reporting period.
  Compare it to `rendered_frames` and check `scaled_flips` for presentation.
  `mesh_ms` measures elapsed CPU-side mesh calculation before buffer uploads,
  averaged across rendered frames. It includes zero on unmeasured frames
  such as blends. `mesh_changes` includes reversions. `mesh` reports the
  current grid. Exclude mixed windows from comparisons.

The `:milkdrop_benchmark` setting accepts `:direct` or `:adaptive` (direct
plus adaptive mesh). Both include all three feedback options. Keep the
same HDMI mode, ladder and preset when comparing with `:plane_scale`.
The EGL test exercises an offset destination, compares feedback and
dynamic vector frames, compares the first frame after a cut and checks
that a blend falls back. Physical panel image quality still needs review.

For a Pi 4 high-refresh session, set
`Application.put_env(:universal_proxy, :milkdrop_benchmark, :high_refresh)`
before entering MilkDrop. This adds
`--high-refresh` to the adaptive configuration. When the active refresh
is at least 99 Hz, the renderer uses GLES3, the ladder matches the Pi 4
default and no interval was specified, it tries 960×540 and then 768×432
at full refresh. At half refresh it starts again at 960×540 and can step
down through 768×432, 640×360 and 480×270. Thermal limits still apply.
The timing stays fixed throughout. Delete the application setting before
restarting MilkDrop to return to normal operation.

### Internal-size scanout trial

Use `:compact_scanout` in place of `:high_refresh` to add
`--compact-scanout`. The flag also works alone with the normal compositor.
It enables benchmark stats and plane scaling. The first frame and each
new DRM takeover still use the full HDMI-size window. After the normal
plane probe, the renderer lazily creates an XRGB8888 GBM/EGL window at
each supported internal size. It validates the actual smaller framebuffer
with an atomic test commit before submitting a flip. Compare
`compact_flips` with `scaled_flips` and `frames` in settled windows.

Each frame stays associated with its own window until released. The
renderer retains up to four smaller windows across size changes, plus
the full-size window. Smaller active buffers do not guarantee lower
total memory use. Failure to allocate, swap, register or present a
smaller buffer disables the trial for that process. The full-size crop
path remains available, with GL scaling if the plane cannot scale.

### Refresh-aware pacing trial

Set
`Application.put_env(:universal_proxy, :milkdrop_benchmark, :refresh_aware)`
before starting MilkDrop. Compare with `:high_refresh` using the same
preset and HDMI timing. Both include the adaptive mesh, direct output
and feedback options. The standalone `--refresh-aware` flag enables
the high-refresh ladder and cadence checks independently of projectM
settings. Explicit `--interval` keeps the original pacing policy.

The guard measures DRM presentation timestamps after settling. Each
window spans at least two seconds. At 120 Hz, interval 1 targets 120 FPS
and interval 2 targets 60 FPS. Each window must reach 98% of its target
with at most 2% of flips more than half a vblank late. Two consecutive
misses move to the next eligible level. Two consecutive passes cache
the level for the session. Blends, mesh changes, takeovers and level
changes restart measurement. A gross overload at full refresh still
steps down after 60 flips below 90% of refresh, ignoring the worst flip
for that quick check.

Once no eligible lower level remains, only the configured minimum FPS
with its usual 1 FPS slack determines whether to skip. The GLES2 path
still starts at interval 2 and respects preset hints. The policy changes
the internal render size and presentation interval without changing
HDMI timing. Short presets can rotate before the search completes.

### Faster resolution selection

Use `:fast_selection` in place of `:refresh_aware` for the optimized
renderer trial. The standalone `--fast-selection` flag includes
`--refresh-aware` and its ladder. Explicit `--interval` still takes
precedence. Firmware enables fast selection.

After the usual settling period, the guard can reject an overloaded
level early if another eligible level exists. It looks for misses
throughout the sample to avoid reducing detail after one brief stall.

| Presentation interval | Sample | Required late flips |
| --- | --- | --- |
| Every vblank | 30 flips | At least 5 in each group of 10 |
| Every second vblank | 30 flips | At least 2 in each group of 10 |
| Every second vblank | 90 flips | At least 5 overall and at least 1 in each group of 30 |

These checks only run during the first two-second measurement window
after settling and only on uncached trials. The 90-flip check applies
only if that many frames fit before the window closes. Misses during
blends or before a mesh change do not carry over. Each rejection moves
one level at a time. Acceptance, sustained borderline misses and the
final minimum-FPS decision still use the refresh-aware policy, including
its existing 60-flip full-rate check. No shortcut skips a preset.

### Performance and Quality

Use **Audio → MilkDrop → Rendering mode** on Pi 4 and Pi 5. Only the
preference is saved. A live `{"cmd":"set_profile","value":"quality"}` or
`"performance"` change keeps the preset and HDMI mode, clears the RAM
timing history and restarts selection subject to any thermal limit.
The separate minimum frame rate still controls skipping.

* **Performance** (default) targets 120 FPS on a 120 Hz display.
  Pi 4 considers 1024×576, 960×540, 896×504, 832×468, 768×432 and 704×396.
  Pi 5 considers 1280×720, 960×540, 768×432 and 704×396.
  If these miss cadence, selection restarts at the largest Performance
  size at half refresh. The extra 704×396 attempt can increase startup
  time for presets that need half refresh.
* **Quality** starts at 1280×720 on both boards and tries 960×540,
  768×432, 704×396 and 640×360 in order. Pi 4 adds 1024×576 before 960×540,
  896×504 and 832×468 before 768×432, and 480×270 after 640×360.
  On 120 Hz HDMI it presents every second vblank to target 60 FPS.
  On 100 Hz HDMI it targets 50 FPS for even frame spacing.
* At 60 Hz both profiles try every available size at 60 FPS before
  considering 30 FPS. At 50 Hz they follow the same rule at 50 FPS.

`--profile performance` and `--profile quality` imply `--fast-selection`.
Only standard board ladders get new sizes. An explicit `--interval`
overrides automatic pacing. The app omits profiles for legacy benchmark
overrides so previous experiments retain their original selection rules.

The `--predictive-selection` option works with either GLES3
profile and automatic pacing. Set `:milkdrop_benchmark` to
`:predictive_selection` to try it with the normal profile controls.
After sustained missed flips on a new level, the renderer uses the lower
quartile of GPU times after subtracting mesh time. It skips a candidate
only if scaling that estimate by pixel count still exceeds the candidate's
frame budget by more than 10%. It assumes no extra cost for a larger
size when switching to half refresh. Missing or invalid GPU samples
fall back to sequential trials if fewer than 80% of frames have usable
timings. The last available level is always tested. Acceptance and the
RAM-only cache still depend on measured presentation cadence.

### Renderer-local performance cache

The cost guard remembers each preset's level (internal size and vblank
interval) in RAM. With adaptive mesh enabled, an accepted level also
records the grid used by the presented frame. The renderer reuses that
grid on the next activation, with fresh timing samples. A blend keeps
the shared grid at 48×36 until the outgoing preset has finished.
Fixed mesh settings are unaffected. No additional option is needed.

Benchmark stats include `cache_hit` for the current activation. It
indicates whether the renderer started with a remembered level. It
does not change when that activation subsequently earns a cache entry.
The guard continues to measure performance and can step down again.
A change to the minimum FPS clears the choices. Replacing or removing
a user preset forgets its entry. A thermal clamp cannot reuse a grid
from a different level. HDMI timing and the ladder belong to a single
renderer instance, so a new instance always starts empty.

There is no file, database, pack update or background save for these
choices. The lifetime is one renderer process, including any release
and retake within that process. This is separate from the pack's shader
cache and existing preset settings.

### Fold texture flips into sampling

The [folded flips commit](https://github.com/bbangert/projectm/commit/252979340d5b6d8ee0a4ce1bfa4e6b43a26e4b0c) also modifies the embedded default warp shaders.

Feedback bit 8 enables this trial. Compare mask 15 with mask 7, or
`:folded_flips` with `:fast_selection` in the application benchmark
setting. Firmware includes folded flips. In benchmark
stats, `flip_draws` counts actual full-frame orientation passes in
MilkDrop since the last report. It includes warm-ups and both sides
of a blend, and excludes copies for other purposes. Compare against
`rendered_frames` after settling.

For supported translated GLSL, flip only the coordinates at direct
filtered reads of the main image. The transformation happens after
reading the shader cache and never writes it back. The default warp
keeps motion-vector UVs unchanged. Textured shapes adjust their UVs
only when reading the native feedback image. Classic echo and gamma
draws reflect the geometry and texture coordinates together so the
final image needs no correction pass. Unsupported sampler uses,
including point reads, retain the original copy for that stage.
If the variant fails to compile or link, projectM logs debug diagnostics
and retries the original GLSL. Failure of the original still counts as a
shader error during warm-up.

### Skip tile loads before full overwrites

[Feedback bit 16](https://github.com/bbangert/projectm/commit/ee36483cd83943ca9096538a107148b3a69c0ad1) clears the internal destination before full warp and
composite draws so tile GPUs can skip loading its previous contents.
The feedback source is a separate texture. On GLES3 the direct path
invalidates the default framebuffer before drawing the scanout crop.
Only use this option when pixels outside that crop are disposable.
Caller-owned direct FBOs and GLES2 direct output skip invalidation.
Shaders containing GLSL `discard`, including translated HLSL `clip`,
retain their destination. If either stage can discard pixels, the
composite stays offscreen. Its target becomes the next warp destination
after the framebuffer swap, so discarded warp pixels need that history.
Composites using nearest filtering also stay
offscreen because a viewport offset can change which texel wins a tie.
Compare mask 31 with 15, or `:tile_discard`
with `:folded_flips` in the application benchmark setting. Firmware includes tile discard.

### Per-vertex arithmetic trial

[Mesh arithmetic](https://github.com/bbangert/projectm/commit/68b468866b383661d05c2b9f4ba113793ae6c922) uses the internal tree representation
of the pinned, bundled projectM-eval.

Feedback bit 32 lowers straight-line per-vertex assignments to a list of
operations once at preset load. Variables stay live. Each vertex still
executes the original statements in order using the original grid.
Arithmetic, sine, cosine, absolute value and simple comparisons are
supported. Unsupported programs, including branches, loops and buffer
operations, use the original evaluator throughout. The list is owned by
the preset in RAM and is released with it.

Compare masks 31 and 63 with the same mesh and interval to isolate
`mesh_ms`. Compare `:tile_discard` and `:mesh_arithmetic` for adaptive
selection. For Pi 4 performance sweeps,
always include `flexi - gone wrong [visitation 39].milk` in every
variant and report its resolution, mesh, FPS and late frames separately.

### Reusing per-frame mesh calculations

The [mesh invariants commit](https://github.com/bbangert/projectm/commit/5790cf925283f4ae907724fe63d0efb80a1abd9c) adds bit 64
to the arithmetic evaluator. Compare feedback masks 63 and 127 with
identical profiles, or set `:milkdrop_benchmark` to `:mesh_invariants`
for the trial. Predictive resolution selection remains separate.

At preset load the evaluator partitions supported instructions into
two ordered lists. The first runs once per mesh after frame inputs are
available. The second runs for each vertex. Coordinates, warp outputs,
multiple assignments, reads before assignment and all operations
depending on those values stay in the vertex loop. This preserves
state carried between vertices. Both lists live in the preset's RAM.

In Performance at 100 Hz or higher, moving calculations out of the
vertex loop can lower measured mesh time enough to suppress a useful
grid trial. With bits 32 and 64 enabled, a 48×36 grid missing cadence
can try 32×24 when the mesh costs at least 15% of the frame budget.
The existing 5% improvement test and the 30% threshold for trying
24×18 still apply. Fixed grids and Quality use their existing rules.

### Retrying a finer mesh

The `--refine-mesh` setting implies `--adaptive-mesh` and is
incompatible with a fixed `--mesh`. The application benchmark
`:refine_mesh` uses the same profile and feedback settings as
`:mesh_invariants` and enables this trial.

After the adaptive search finishes on a reduced grid, the renderer
checks 30 flips at that resolution and cadence. It requires no missed
slots and at least 24 valid GPU timings. The estimate adds the extra
mesh time, scaled by the increase in grid cells, to mean GPU time.
If the total fits within 90% of the frame budget, try one step finer
for 30 flips. A missed slot during that trial immediately restores
the prior grid. Normal cadence checks continue after the trial.
A resolution or presentation interval change resets the comparison.
The renderer skips refinement for an accepted RAM cache entry and
during a blend.

### Extended mesh arithmetic

The [mesh math commit](https://github.com/bbangert/projectm/commit/eae96fb5b765c2e37ee5e9e696d634bf473cf463) adds feedback bit
128 to the bit 32 arithmetic evaluator. It supports `sqr`, `sqrt`,
`atan`, `min`, `max` and `if` with pure operands. Square root uses the
absolute value of its input, as in the bundled interpreter. Both arms
of a supported conditional are evaluated before selecting the result.
Assignments inside an arm, random calls, memory accesses and other
unsupported expressions keep the entire program on the interpreter.
Frame reuse tracks dependencies from the condition and both arms.

Compare application benchmarks `:refine_mesh` and `:mesh_math` (feedback
masks 127 and 255) to isolate this option with mesh refinement enabled.

### Intermediate render sizes

With a profile and the standard Pi 4 ladder, `--intermediate-size`
adds 1024×576, 896×504 and 832×468. The top Performance size renders
13.8% more pixels than 960×540. Pi 5 adds only 832×468 with this flag.
All of these sizes preserve the 16:9 aspect ratio. Performance still tries down to 704×396
at high refresh before considering half refresh. Quality and 50/60 Hz
displays keep their existing cadence rules. GLES2, custom ladders,
fixed intervals and runs without profiles retain their original sizes.

Compare `:mesh_math` with `:intermediate_size` to isolate the additional
sizes. A cold start may take extra trials. A successful choice uses
the same renderer-local RAM cache as the other sizes.

### Predictive selection with the intermediate size

Pi 4 automatically combines the expanded ladder with GPU-based prediction
when no `:milkdrop_benchmark` override is set. For benchmarks,
`:predictive_intermediate` adds only
`--predictive-selection` to `:intermediate_size`, retaining the selected
Performance or Quality profile, mesh refinement and feedback mask 255.
Compare these two settings to isolate prediction on the expanded ladder.

The renderer builds the predictor's pixel counts from the configured
ladder. At 120 Hz in Performance, it can skip 832×468 at full refresh
and still consider it at 60 FPS. Insufficient timer samples lead to
sequential selection. The normal presentation checks and RAM-only
cache still decide which level to reuse.

### Sampling GPU timing queries

Set `:milkdrop_benchmark` to `:sample_gpu` to add `--sample-gpu` to
the classic direct pipeline. Pi 4 enables sampling by default.
This option requests a timer query for each frame while the predictor
or mesh refinement needs timings. Otherwise it requests one every 17
rendered frames, starting with the first frame of each stats window.
Headless tests retain full timing. Frames without a query have no GPU
ticket, so the next decision cannot reuse a stale duration.

With this option, `gpu_ms` averages just the available samples and can
overrepresent the selection phase. Use presented FPS, late flips, mesh
and resolution to compare the paths. Every presentation is still measured.

### Double-precision NEON mesh equations

Set `:milkdrop_benchmark` to `:neon_mesh` to add feedback bit 512 to
`:sample_gpu` (mask 1023 instead of 511). The [projectM commit](https://github.com/bbangert/projectm/commit/94f4c9514246be00ae65c07905adb975df11239d)
requires the arithmetic evaluator (bit 32), AArch64 NEON, GLES3 and
double-precision projectM variables. Other builds retain scalar evaluation.

The compiler checks both branches of conditional expressions and rejects
reads that can depend on a previous vertex. Eligible programs evaluate two
vertices at a time, broadcasting frame inputs and keeping separate double
values for each lane. Sine, cosine and arctangent use scalar libm in each
lane. The final vertex always runs through the scalar path to leave the
preset variables in the same state for the next frame.

For verification, configure an optimized AArch64 GLES3 build with
`-DMILKDROP_VERIFY_NEON=ON`. Build and run `milkdrop_neon_test` on the
board. The verifier evaluates each lane again with the scalar program
and compares the final double values of all destinations bit for bit.
It reports the first pair on stderr and aborts on mismatch. Keep this
option off for timing runs.

### Separate composite size for HDMI benchmarks

Use `--direct-output --interval 1 --ladder 816x459 --composite-size 832x468`
with the usual HDMI arguments to keep feedback at 816×459 and draw the
final composite at 832×468. Use a single feedback size and a larger
same-aspect composite size up to the HDMI resolution. Use interval 2 for
60 fps on a 120 Hz mode. This experiment has no automatic rollback.

The larger viewport uses the full scanout buffer. Native resolution needs
no crop. Smaller viewports require KMS plane scaling for the requested
crop. Shader texture sizes and feedback remain
at the ladder size. Transitions, unsupported presets and unavailable
crops retain the normal path. Stats report feedback as `rung` and include
`split_frames` only when the larger viewport was used. Check this count
against `rendered_frames` after settling.

### Automatic composite probing on Pi 4

For a live HDMI benchmark add `--probe-composite` to the Pi 4
`--probe-resolution` configuration with direct output, refresh-aware
timing, predictive selection, intermediate sizes and a profile.
Leave out the fixed interval and composite size. The Pi 4 firmware
passes both probe flags by default.

After the feedback controller accepts a level and declines a further
increase, try the next larger supported viewport on direct frames.
Native resolution is eligible even without KMS scaling. Use the
selected cadence, including half refresh. Keep the feedback size and
mesh fixed. Each two-second window must deliver 98% of the target
and at most 2% late flips. A clean trial can advance another step.
Three or more late flips above 10% end a window early. A failure
backs off one step and stops further increases at this level.
Accepted composites remain under observation. Falling back to the
feedback size returns control to the normal resolution guard. Loss of
direct output or thermal headroom cancels the extra size immediately.

Stats report the requested viewport in `composite` and whether it is
under test in `composite_trial`. Use `split_frames` to check actual
coverage. Queued frames can straddle a change. No composite choice
is written to disk or reused on the next preset activation.

### Feedback-first HDMI benchmark

Add `--probe-feedback` to the automatic composite probing arguments to
test larger feedback textures while keeping the direct composite at the
accepted base resolution. This replaces the extra composite trials for
this run. KMS must support the base crop. The feedback texture can grow
up to the screen limit without requiring a larger KMS crop. Five flips
after a resize are excluded from timing. The normal cadence and rollback
rules then apply. Stats report the feedback size in `rung`, the display
crop in `composite` and the active trial in `composite_trial`.
The Pi 4 firmware default is unchanged by this experiment.

### Adaptive upward resolution probes

For the standard Pi 4 ladder, `:milkdrop_benchmark` value
`:probe_resolution` adds `--probe-resolution` to `:fine_selection`.
It requires predictive selection, intermediate sizes and a profile.
Performance starts at 1024×576 and Quality at up to 1280×720.
The expanded ladder includes 1152×648, 1280×720, 1440×810, 1600×900
and 1920×1080 where the HDMI output can accommodate them. The HDMI
mode stays fixed.

At the profile's preferred interval, the guard requires two passing
two-second windows. The latest must have zero late flips and at least
five valid GPU samples. It projects mean GPU time by the pixel ratio
and requires the result to fit under 98% of the frame budget. A thermal
limit, unknown temperature, temperature of 76 °C or higher, or a blend
prevents a new trial. The mesh stays fixed during a trial. After the
normal settling period, a late flip or loss of thermal headroom returns
to the accepted size and blocks that retry until the next activation.

The renderer emits a preset event with cause `step_up` on a probe and
`step_down` on a rollback. Only accepted choices enter the RAM cache.
The [resize commit](https://github.com/bbangert/projectm/commit/548e4246ca1eb5197fa9e9f34965786988142111) copies the feedback image at
a size change to retain trails. It also copies the other attachment for
shaders that may discard pixels. The renderer sets projectM bit 1024
internally for this mode. Stats report the requested feedback mask.

With sampled GPU timing, a full-rate trial can miss slots during the
first 30 frames of dense prediction queries. Before the 60-frame
shortcut rejects a resolution, the guard checks for recovery to 98%
of target in the subsequent frames, discounting one hitch. This only
defers early rejection. All measured flips count toward the regular
cadence verdict. See the [Absinthe trial](../../docs/plans/11_milkdrop_performance.md#absinthe-and-gpu-timing-during-resolution-selection).

### Precomputed texel offsets on GLES3

Pi 4 firmware enables [CPU-computed offsets](https://github.com/bbangert/projectm/commit/0af9ac520ee019ff175aba66e31e342925446f2d) by
default for both Performance and Quality. Pi 3 and Pi 5 leave them off.
Standalone optimized GLES3 builds can opt in with
`-DMILKDROP_TEXEL_OFFSETS=ON`. This requires folded flips (feedback bit 8). The shader loader recognizes
the pinned translator's four- and twelve-texel expressions, including a
single-use local `pixelDistance` initialized to four. The CPU supplies
the offsets from the same viewport as `_c7` on every uniform update,
including resizes. UVs, feedback format, sample count, wave rendering
and decay arithmetic stay unchanged. The variant is constructed in
memory after loading translated GLSL. A compile or link failure retries
ordinary folded sampling, with the usual fallback to the original shader.

Enable `MILKDROP_BORROW_TEST` in this build to run the offset fixture.
It compares multiple frames against a forced rejection of the added
uniform in both stages and checks that a mutable distance stays in GLSL.

### Anti-aliased custom waveforms

Firmware disables line anti-aliasing on all boards in both profiles. The
extra coverage made Gone Wrong’s trails too bright during HDMI testing.
Standalone optimized GLES3 builds can opt in with
`-DMILKDROP_LINE_AA=ON`. Keep `-DMILKDROP_TEXEL_OFFSETS=ON` on both
sides of a Pi 4 comparison. Anti-aliasing affects
custom waveform lines drawn into feedback. Dots, built-in waves, shapes
and preset shader code keep their existing rendering paths.

The [line commit](https://github.com/bbangert/projectm/commit/e7b180c6f36d3230ce5bb7fec8993b861d150f21) expands the smoothed wave into a connected
triangle strip in feedback-pixel units. The fragment shader weights alpha
by coverage across a one-pixel edge. The core is one or two pixels wide.
Thick additive waves draw the same strip twice to approximate the energy
of four offset strokes. Thick source-over waves combine alpha instead.
These approximations can change brightness, especially at crossings.
The join length is capped at sharp turns. A rejected shader falls back to
the original line renderer. No full-screen filter or additional feedback
texture is needed.

With `MILKDROP_BORROW_TEST=ON`, the GLES3 test checks partial coverage
and brightness across a diagonal, then forces a shader compile failure
and checks that the original line still renders.
