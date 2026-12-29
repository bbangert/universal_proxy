# MilkDrop performance on Raspberry Pi 3, 4 and 5

Pi 3, Pi 4 and Pi 5 firmware use the [optimized pipeline](../../c_src/milkdrop_renderer/README.md#firmware-defaults). Pi 4 and Pi 5 offer Performance and Quality. Pi 3 retains its GLES2 timing and pack hints. The [physical HDMI results](11_milkdrop_pi4_profiles_summary.csv) are from Pi 4. Pi 3 and Pi 5 still need on-device measurements. Earlier opt-in notes describe individual experiments.

## Goal and decisions

Maximize sustained, evenly paced **presented frames per second** at a useful image quality. Aim for one new frame per HDMI refresh, including 120 Hz on Pi 4 when the complete display path supports it. A 120 Hz signal with every frame shown twice counts as 60 FPS. Select one HDMI timing for the display session. Adapt rendering per preset without changing that timing under live HDMI audio.

Keep three quantities separate in settings, logs and benchmarks.

- The HDMI mode determines the output size and available refresh rate.
- The internal resolution determines how much detail the feedback and composite passes render. Upscaling 540p to 1080p still gives 540p of source detail.
- The presentation interval determines how many refresh periods each frame occupies. At 120 Hz, intervals 1, 2, 3 and 4 target 120, 60, 40 and 30 FPS. Use the measured mode rate, including fractional rates.

Provisional quality thresholds for testing follow. The minimum internal size here applies only when trading resolution for full refresh. Slower fallback levels remain available for demanding presets.

| Target | Current highest internal size | Full-refresh trials, highest first | HDMI modes to exercise when advertised |
| --- | --- | --- | --- |
| Pi 3, GLES2 | 640×360 | 640×360 | 720p50/60 and higher available rates |
| Pi 4, GLES3 | 960×540 | 1280×720, 960×540 | 1080p60/120, 720p120 |
| Pi 5, GLES3 | 1280×720 | 1920×1080, 1280×720 | 1080p60/120 and higher available rates |

Treat larger sizes as trials. Check allocation, heat and visual quality before adding them to defaults. Use capabilities and actual refresh for future targets. Keep today's board defaults as the control. The existing user minimum FPS setting is an acceptance floor and does not cap the initial target.

Use `flexi - gone wrong [visitation 39].milk` as a standing reference in
every board benchmark and variant. Report its settled FPS, source size,
mesh and late flips separately. Record a missing preset or unsupported
path explicitly. Keep additional presets representative of the change.

## 1. Establish a reproducible baseline

- [ ] Extend [the device sweep](../../tools/milkdrop_pack/device_sweep.py) with a separate presentation benchmark. Preserve the existing headless 720p60 pack workflow and its manifest semantics. Use the real take, page-flip and release path with the existing display handover. Keep benchmark results and skips separate from production state.
- [ ] Add optional aggregate telemetry in [the renderer](../../c_src/milkdrop_renderer/src/main.cpp) and projectM. Record actual mode, internal size, mesh, interval, presented FPS, late slots, p50/p95/p99 flip intervals, CPU mesh time, render/submit time, pass counts, temperature and clocks. Include GPU timings only when supported and valid. Avoid synchronous readback during timed runs. Keep protocol lines within the existing limit.
- [ ] Pin firmware, fork SHA, pack, preset IDs, seed, audio, cooling and display. Cover classic effects, custom warp/composite, heavy equations, blur, motion vectors off/on/dynamic, textures and transitions. Respect preset safety filters and Pi 3 exclusions. Run three paired 60-second samples per case after warm-up. Report transitions separately. Run a 30-minute mixed rotation on finalists.
- [ ] Capture reference sequences separately at fixed simulation times and fixed inputs. Compare orientation, edges, feedback evolution, blur, vector direction, waveform alignment and cuts. Include real HDMI audio and repeated display take/release in integration tests.

**Exit** — reproduce today's results on each board. Identify whether missed slots correlate with mesh CPU time, pixel work or presentation. At 120 Hz the frame period is 8.33 ms. CPU submission time alone cannot establish that the GPU met it.

## 2. Remove redundant full-screen draws on both backends

Implement fork changes in a projectM checkout via `MILKDROP_PROJECTM_SOURCE_DIR`. Test both GLES builds and then update the pinned SHA in [CMake](../../c_src/milkdrop_renderer/CMakeLists.txt). Do not edit FetchContent build artifacts. Land and measure each change separately.

- [ ] Start with the ordinary single-preset path in `ProjectM::RenderFrame`. Expose a borrowed output texture valid through presentation so [GlOutput](../../c_src/milkdrop_renderer/src/gl_output.cpp) can sample it directly. Specify lifetime, sampler state and ownership. Keep rendering to the existing internal FBO for transitions, sprites, sentinel checks and any unsupported path. Verify the copy draw actually disappears.
- [ ] Trace attachment ownership in `MilkdropPreset::RenderFrame` and `CopyTexture`. Reuse the already flipped feedback image only while its source and destination are unchanged. Invalidate on vector writes, attachment swaps, first frame, resize, preset activation and warm-up. Classic effects can swap the scratch attachment. Never sample a texture attached for writing.
- [ ] Separately evaluate folding remaining flips into sampling coordinates. Check custom shader samplers, wrap/clamp, blur and old-style effects. Preserve feedback order and the fork's direct-render blur fix. Keep the original path wherever equivalence is uncertain.

**Exit** — fewer verified full-screen draws on eligible frames, equivalent reference output and no regression in blends, warm-up detection or preset changes.

## 3. Reduce GLES3 work on Pi 4 and Pi 5

- [ ] In `PerPixelMesh`, verify actual buffer traffic. Move invariant mesh geometry and radius/angle uploads to initialization and geometry changes. Ensure resize, aspect and mesh changes invalidate them. Test constant vertex attributes for presets without per-vertex code before adding shader variants.
- [ ] In `MilkdropPreset`, omit the full-size RG16F motion-vector attachment only for presets proven never to use it. A zero alpha this frame is insufficient because the next frame can consume this frame's UVs. Keep the existing path for dynamic or unknown cases. Check framebuffer completeness, shader outputs and the first visible vector frame.
- [ ] If the attachment remains expensive, compare a mesh-based vector path against the existing GLES3 path. Include CPU cost of reconstructing UVs, which GLES3 currently computes on the GPU. Retain it only with a measured net gain.

**Exit** — verify upload and attachment reductions and compare on both boards. Build and smoke-test GLES2 after shared fork changes.

## 4. Make the performance guard refresh-aware

- [ ] Replace the implicit ordering in [CostGuard](../../c_src/milkdrop_renderer/src/cost_guard.cpp) with explicit candidates containing internal size, interval and mesh policy. Generate sustainable integer divisors of the active refresh. Try full refresh at each qualifying size before reducing cadence. At a slower cadence allow a return to higher detail if thermal and preset limits permit.
- [ ] Example Pi 4 search at 120 Hz with a 20 FPS floor, subject to benchmark results — try 720p120, 540p120, 720p60, 540p60, then lower quality or cadence. Compare 540p40 with 360p60 visually before fixing that order. Keep lower fallback levels down to the user's floor. Do not accept 40 FPS as a successful 60 FPS trial merely because it clears a 20 FPS floor.
- [ ] Replace assumptions that rung indices only increase in hint, thermal, reachability and cache logic. Filter candidates by constraints before selecting. Preserve Pi 3 pack exclusions and hints, explicit interval overrides and minimum-FPS behavior. Trial interval 1 on Pi 3 behind a switch. Keep interval 2 available.
- [ ] Judge each candidate by DRM flip timestamps and missed slots over time-based windows. Start by testing a 98% cadence threshold with at most 2% late slots over two consecutive two-second windows. Exclude settling, warm-up and fades. Keep a separate last-resort floor check before skipping. Bound search time per preset, remember stable choices and retry upgrades only after sustained headroom or a changed constraint.
- [ ] Update projectM's reported FPS, predicted presentation time and audio alignment together. Invalidate cached decisions when mode, minimum FPS, thermal constraints or available paths change. Avoid resizing during a blend. Test whether resizing clears visible feedback and defer disruptive upgrades to the next activation.

**Exit** — deterministic tests for 50, 59.94, 60, 100, 119.88, 120 and 144 Hz, missed slots, floor changes, thermal drops, hints, cache invalidation and bounded fallback. Verify actual cadence and audio sync on hardware.

## 5. Adapt mesh work for CPU-heavy presets

- [ ] Use the [web renderer's mesh timing approach](https://www.geisswerks.com/milkdrop2web/milkdrop_preset.js) as a reference. Measure per-vertex evaluation separately from upload and GPU work. When the preset misses cadence and mesh work dominates, try 48×36 → 32×24 → 24×18 before dropping image resolution. Respect explicit mesh overrides.
- [ ] Compare a smaller native mesh with evaluating alternate vertices and interpolating the missing UVs on GLES2. On GLES3, interpolating warp parameters before nonlinear shader math can produce a different result. Validate each path independently. Preserve the previous mesh used by motion vectors.
- [ ] Test expressions using mesh dimensions, randomness, registers and shared memory. Fewer evaluations can change preset behavior. Keep the full mesh for unsafe or visually degraded presets. Revert trials that do not improve cadence.

**Exit** — demonstrate improved sustained cadence on equation-heavy presets without reducing detail on GPU-bound presets.

## 6. Select HDMI modes and evaluate hardware scaling

- [ ] Extend [OutputMode](../../lib/universal_proxy/display/output_mode.ex) at initial display setup. Prefer the fastest progressive mode above a validated output-size floor, then the higher resolution at equal refresh. Test 1080p120 first when available. Compare 720p120 against 1080p60 including text readability in Emerge. Preserve explicit user modes, connector selection and existing fallback behavior. Keep current defaults until the tradeoff is validated.
- [ ] Confirm the selected mode is accepted and actually scanned out. If it fails, fall back during display initialization. Keep MilkDrop on Emerge's active timing to protect HDMI audio. Never switch modes per preset.
- [ ] Prototype DRM plane scaling separately in [KMS](../../c_src/milkdrop_renderer/src/kms.cpp). The current path uses legacy SetCrtc/PageFlip. Probe atomic modesetting, compatible planes, formats, modifiers and source/destination rectangles. Test-only commit each candidate before using it. Render directly to a scanout-capable buffer at internal size and let the plane scale it. Sampling projectM's borrowed texture alone does not make it scanout-capable.
- [ ] Preserve flip events, fences, buffer lifetime, release and recovery. Keep the GLES scaler available for unsupported hardware, failed commits or poor scaling quality. Verify changes of internal size without modesetting or dropping HDMI audio.

**Exit** — adopt plane scaling independently per board only if it removes a draw and improves measured performance or thermal headroom with acceptable image quality.

## Rollout and acceptance

1. Ship instrumentation first. Use independent opt-in switches for experiments and retain a baseline configuration for paired runs.
2. Run the [renderer unit suite](../../test/milkdrop_renderer_unit_test.exs), display mode and MilkDrop integration tests, pack tool tests and firmware builds for all three targets. Add regression cases beside each change.
3. Publish per-board, per-mode results with the share of presets sustaining full refresh at the quality threshold, actual frame intervals, internal sizes, skips, late frames and thermal drops. Report unavailable HDMI modes separately from rendering failures.
4. Enable improvements independently when gains exceed run-to-run variation. Require no new GPU resets, display handover failures, audio dropouts or unexplained visual regressions. Recheck previously budget-skipped presets without clearing unrelated safety exclusions.
5. Update the renderer documentation, pack measurements where affected and board defaults. Keep the old path available for rollback until each target passes a sustained rotation.

The first deliverable is a baseline report and a measured single-preset output-copy experiment. That gives all three boards a common comparison before changing quality policy.


## First Pi 4 trial

The Pi 4 Model B Rev 1.5 ran the patched GLES3 binary on V3D 4.2.14.0
with Mesa 26.1.8. All seven handovers retained the active 1920×1080 at
120 Hz timing. The preset was `flexi - gone wrong [visitation 39].milk`
from pack 2026.11.1, locked with a 48×36 mesh and live PCM. The audio
varied between runs. No measured window reported missing PCM.

[Five-second samples](11_milkdrop_pi4_samples.csv) include the first window
of each run for inspection. Exclude window 1 when calculating the following
means. The reported p95 is the mean of window p95 values.

| Internal size | Path | Measured seconds | FPS | p95 flip ms | Late vs 60 FPS |
| --- | --- | ---: | ---: | ---: | ---: |
| 960×540 | Baseline | 40 | 39.33 | 33.34 | 79.5% |
| 960×540 | Borrowed | 40 | 39.99 | 25.02 | 99.1% |
| 640×360 | Baseline | 10 | 52.20 | 25.01 | 29.8% |
| 640×360 | Borrowed | 10 | 53.50 | 25.01 | 24.3% |

The `results` trials used interval 2 in baseline, borrowed, borrowed,
baseline order. All 1,602 measured borrowed frames skipped the copy.
At 540p the borrowed path clustered around three refresh periods per
frame. This tightened spacing while increasing the fraction missing the
two-period target. The separate `rates` trials started at interval 1 and
all stepped down to interval 2. The extra 540p borrowed trial averaged
40.0 FPS and is excluded from the paired comparison above.

Keep the path experimental. One live preset cannot establish pack-wide
gains. Test a 40 FPS cadence at 540p and measure the cost of the final
1080p upscale before lowering the quality floor.

## Pi 4 feedback and scaling trials

The [follow-up samples](11_milkdrop_pi4_feedback.csv) use the same Pi,
1080p120 HDMI timing, 48×36 mesh and live PCM input. All variants include
the earlier borrowed output change. The same renderer binary ran both
sides of each comparison. Exclude the first five-second window after
each launch and any window spanning a size change. These are short
observations with changing audio, not pack-wide estimates.

At 960×540 on the locked flexi preset, the initial seven runs
(`fbresults`, interval 2) averaged 39.95 FPS with the original borrowed
output path, 41.40 with flip reuse alone, 40.25 with the vector map
optimization alone, 40.05 with static geometry alone and 42.93 combined.
Only flip reuse showed a clear individual gain in this sample. With flip
reuse alone, mean window p95 rose from 25 to 33 ms despite higher FPS.

The next trials started at full refresh and stepped down to interval 2.
All scaled windows used hardware scaling on every measured flip.

| Preset and internal size | Comparison | Before FPS | After FPS |
| --- | --- | ---: | ---: |
| flexi - gone wrong [visitation 39], 960×540 | Add plane scaling to all three feedback changes | 42.65 | 49.20 |
| Same preset, 640×360 | Add plane scaling to all three feedback changes | 54.45 | 59.95 |
| _Mig_304 - geiss remix, 960×540 | Add feedback changes and plane scaling | 45.70 | 54.30 |
| shifter + Geiss - molten glass wrap, 960×540 | Add feedback changes and plane scaling | 51.45 | 60.05 |

Each variant contributed ten seconds after warm-up, except the two
960×540 scaled flexi runs which contributed twenty seconds together.
The final ladder test used a 60 FPS floor. It moved from 960×540 through
800×450 to 768×432. At 768×432 the final two windows recorded 601 flips
and no late frames. Consider this size for the Pi 4 ladder before dropping
to 640×360. The kernel accepted scaling across those size changes without
a timing switch. No trial sustained 120 FPS.

Keep these controls experimental pending TV image inspection (crop,
filtering and edges), extended thermal runs and more presets. The plane
prototype retains the full-size scanout buffer and a smaller GL copy.
See [the renderer instructions](../../c_src/milkdrop_renderer/README.md#feedback-and-display-scaling-trials)
for the fork and renderer switches. The original renderer and preset were
restored after testing.

## Pi 4 direct composite, mesh and refresh trials

[Measured windows](11_milkdrop_pi4_direct.csv) cover 15 launches on the
same 1080p120 display. All trials used live audio, all three feedback
options and plane scaling. The first five seconds of each run include
startup and guard decisions. Exclude those windows for the means below.
A zero mesh time on the original path means measurement was disabled.

| Preset and internal size | Renderer configuration | Mean presented FPS |
| --- | --- | ---: |
| Flexi, 960×540 | Prior plane scaler, 48×36 | 49.55 |
| Flexi, 960×540 | Direct composite, 48×36 | 52.85 |
| Flexi, 960×540 | Direct composite, fixed 32×24 | 59.95 |
| Flexi, 960×540 | Adaptive mesh and prior plane scaler | 59.95 |
| Flexi, 960×540 | Direct composite and adaptive mesh | 60.05 |
| Molten Glass, 960×540 | Prior plane scaler or combined | 60.00 |
| Molten Glass, 768×432 | Combined, 60-second run | 120.00 |

The first six rows come from the direct and isolate series. Trials
contributed ten seconds each, with two repeats each for the original and
combined Flexi paths. In the long series, Molten Glass retained its full
48×36 mesh. All 7,205 presented frames met their slots and every rendered
frame received PCM. The prior scaler also reached 120 FPS in a ten-second
control at 768×432. Direct rendering reduced reported GPU time from 8.0
to about 7.3 ms there. The resolution choice was the key to reaching
full refresh. At 960×540 on Flexi the mesh change provided the larger
gain and settled at either 32×24 or 24×18 in repeated trials.

The last two control runs started with the Pi 4 default ladder and
the experimental high-refresh option. Molten Glass selected 768×432
at 120 FPS. Flexi tried the smaller size and returned to 960×540 at
60 FPS with a 32×24 mesh. Both held their final cadence for ten measured
seconds. Keep this policy opt-in pending broader preset and visual testing.
A lower mesh resolution can change fine warp detail. Software pixel tests
cover the direct path at equal mesh sizes, not the visual effect of reducing
the mesh or the TV's final scaled image.

## Pi 4 broad preset comparison

[Per-window measurements](11_milkdrop_pi4_broad.csv) cover 24 presets
from pack 2026.11.1 on V3D 4.2, GLES 3.1, Mesa 26.1.8. HDMI stayed at
1920×1080 at 120 Hz. Both runs used borrowed output, feedback mask 7
and primary-plane scaling. The adaptive run added direct output, mesh
adaptation and the high-refresh ladder. The comparison measures their
combined effect, including any reduction in internal resolution.

From 990 top-level candidates with usable manifest timings and outside
the device exclusion lists, group by the first matching source marker
in this order — animated vector alpha, positive vector alpha, over 400
bytes of per-pixel equations, blur references, warp without composite,
then composite. Select four per group near the quartile midpoints of
manifest evaluation time. These are workload hints, not proof that a
particular shader feature ran. Shuffle with seed 119 and alternate the
order of the two variants by preset. This deliberately varied sample
does not estimate the distribution of the entire pack.

Each launch used live audio and seed 1. Exclude startup, windows crossing
a ladder change and the first window after the final change. Use the
remaining three two-second windows per preset (settled = 1). There were
no mesh changes or silent PCM reads in the measured windows. After the
original renderer restarted during the sixth pair, resume with a handback
between launches. Repeat both runs of Bass With Flover after missing PCM
in one run. The CSV contains only completed, accepted pairs. Peak reported
temperature was 57.5 °C. No accepted launch changed HDMI timing.

| Metric | Plane scaling | Adaptive |
| --- | ---: | ---: |
| Mean of preset FPS | 52.77 | 69.33 |
| Median of preset FPS | 49.94 | 51.62 |
| Median preset late-flip percentage | 40.6% | 32.7% |
| Held 120 FPS | 1 | 6 |
| Held 60 FPS at interval 2 | 7 | 1 |
| Missed selected cadence | 16 | 17 |

For this comparison, holding cadence requires mean FPS ≥98% of the
selected rate and ≤2% late flips across the six seconds. The median
paired gain was 2.34 FPS. Seventeen gained over 1 FPS and none lost
over 1 FPS. Direct output ran on 18 presets. Four reduced mesh detail.
Five of the six 120 FPS successes used 768×432, with only Bass With
Flover holding 120 at 960×540. EVET's 3D Paint Splashes went from
60.1 to 116.5 FPS at 960×540 but missed 3% of flips. That explains
why more 120 FPS successes did not increase the total meeting cadence.

The remaining constraint is the guard accepting irregular presentation
above the minimum FPS. For example Fickle Will improved from 40.1 to
51.4 FPS at 960×540 with a 24×18 mesh yet missed 34% of slots. Test
a sustained late-flip threshold at interval 2 before promoting this
policy. Live input varied between runs and the test did not assess
perceived detail, long-term thermal stability or HDMI audio continuity.

## Pi 4 internal-size scanout

[Six paired trials](11_milkdrop_pi4_compact.csv) repeated the adaptive
configuration with and without `--compact-scanout`. Same HDMI timing,
sampling and settling rules as above. Every one of the 2,656 measured
compact flips used a smaller buffer. Both configurations held 120 FPS
on two presets and 60 FPS on one. The six-preset mean changed from
73.91 to 73.63 FPS. Median paired change was zero. Average reported GPU
time changed from 15.25 to 15.32 ms. A separate release and retake
on Bass With Flover resumed compact flips with the ordinary compositor.

At equal internal sizes the plane was already reading only the requested
source rectangle. A smaller window reduces pixel storage per active
buffer, but retaining the takeover window and lazily cached windows
can increase total allocation. Keep this experiment opt-in.

Fickle Will accounted for the largest drop, 50.83 to 48.37 FPS, but
the adaptive mesh settled at 24×18 on full-size buffers and 32×24 on
compact ones. A [separate fixed 24×18 repeat](11_milkdrop_pi4_fixed_mesh.csv)
reversed the result, 48.3 to 50.8 FPS. In that file the adaptive label
identifies the full-size control with mesh adaptation disabled on both
sides. These short live-input runs show no consistent buffer-size gain.

## Refresh-aware pacing on Pi 4

[Eight paired trials](11_milkdrop_pi4_pacing.csv) used the same patched
renderer, feedback mask 7, direct composite, adaptive mesh and high-refresh
ladder on both sides. Only the paced run enabled `--refresh-aware`.
The panel stayed at 1920×1080 at 120 Hz. The sample targeted five
presets that repeatedly missed 60 FPS, two stable 120 FPS controls and
one borderline 120 FPS preset. Alternate the launch order, exclude
startup and the first reporting window after the final change, and
compare the next six seconds per preset. All 16 launches completed
without missing PCM reads or a timing change. Peak temperature was
57.9 °C. Mesh sizes matched within each pair.

| Settled metric | High refresh | Refresh-aware |
| --- | ---: | ---: |
| Mean of preset FPS | 73.39 | 82.37 |
| Median of preset FPS | 49.40 | 60.10 |
| Late flips across all presets | 826 / 3,530 | 7 / 3,961 |
| Presets holding selected cadence | 2 / 8 | 8 / 8 |

The five slower presets all held 60 FPS without a late flip. Fractal
Descent and Getting Beat needed 768×432, while Fickle Will, Barium
Titanate and Strange Attractor needed 640×360. All five previously
ran at 960×540. The three full-rate trials kept their previous sizes.
3D Paint Splashes accounted for all seven late flips and crossed the
98% FPS / 2% late threshold without changing size. The narrow difference
on that preset could reflect normal variation with live audio.

The initial search has a visible cost. The final step on the three
360p trials occurred roughly 10–14 seconds after startup, estimated
from the two-second reporting windows. The two 432p half-rate trials
reached their final step around 6–8 seconds. Short rotations can end
before a stable choice is cached. Keep the policy opt-in pending visual
review, longer rotations and tests on other boards. The next useful
experiment is to shorten clearly overloaded half-rate trials without
lowering detail in response to brief hitches.

## Faster resolution selection on Pi 4

[Eight paired trials](11_milkdrop_pi4_fast_selection.csv) compared
`--refresh-aware` (paced) and `--fast-selection` (fast) in one build.
Both used feedback mask 7, direct output, adaptive mesh, the Pi 4
high-refresh ladder, seed 1 and live audio. Trial order alternated.
HDMI stayed at 1920×1080 at 120 Hz. The Pi reported no missing PCM
reads, no mode changes and a peak of 62.3 °C.

The test process timestamped renderer events on the Pi's monotonic
clock. For each launch, `step_times_s` lists changes since the
`presenting` event. The last change is `last_step_s`, zero if the
initial level held. This measures the end of the observed level search,
excluding startup and the later time to confirm and cache a choice.
For steady performance, discard the reporting window crossing the
last change (or the initial window), then measure six seconds.

| Preset targeting 60 FPS | Previous seconds | Fast seconds | Both final sizes |
| --- | ---: | ---: | --- |
| Strange Attractor | 11.49 | 7.09 | 640×360 |
| Fickle Will | 15.13 | 8.50 | 640×360 |
| Barium Titanate | 12.02 | 4.98 | 640×360 |
| Fractal Descent | 6.82 | 2.45 | 768×432 |
| Getting Beat | 6.75 | 2.78 | 768×432 |

Mean time across these five fell 50.6%, from 10.44 to 5.16 seconds.
Among the three presets holding 120 FPS, Airhandler took 1.25 versus
1.19 seconds to reach 768×432. Bass With Flover and 3D Paint Splashes
stayed at 960×540 throughout. Across all eight, the prior policy had
9 late flips out of 3,960 and fast selection had 8 out of 3,961.
All eight met the same cadence threshold on both paths. These short
samples measure search time and do not establish a steady FPS advantage.

Fickle Will was the only pair where mesh detail differed (32×24
previously, 24×18 with fast selection). In a [fixed 24×18 repeat](11_milkdrop_pi4_fast_fixed.csv)
with reversed run order, both selected 768×432. The last change took
6.75 versus 2.76 seconds. The fast run had five late flips versus one
in the control, still within the 2% limit. Live inputs varied. This
repeat demonstrates why a single run cannot predict exact quality for
every activation. Keep fast selection opt-in pending longer visual
tests, especially with transient workload spikes and other boards.

## Pi 4 RAM-only performance cache

The cost guard already retained resolution and presentation interval
for the life of the renderer. Its per-preset choice now includes the
accepted adaptive grid. No persistence or pack changes are involved.

Two tests used live audio, 1080p120, fast selection, adaptive mesh,
direct output, feedback mask 7 and a 0.5-second blend setting. Timing
starts at the take or play notification and ends at the final level
change. Zero indicates that the starting level held. It excludes time
needed to load the preset. Steady results use the last three two-second
windows of each visit.

* [Revisits, invalidation and restart](11_milkdrop_pi4_ram.csv).
  Airhandler and Fickle Will initially took 1.19 and 4.58 seconds to
  reach 768×432. Both reused a 32×24 mesh. Airhandler started its
  revisit at interval 1 and Fickle Will at interval 2. Changing the
  minimum from 30 to 29 FPS caused Airhandler to start fresh. After
  relearning it, a separate renderer process also started cold.
* [Independent render sizes](11_milkdrop_pi4_ram_sizes.csv).
  Barium Titanate, Bass With Flover and Airhandler returned at 640×360,
  960×540 and 768×432 respectively. The first two retained 48×36
  meshes and Airhandler reused 32×24.

All five revisits reported cache hits with no further level or mesh
changes. There were no late flips in the measured steady windows.
These tests cover four distinct presets on one board. The CSV files
are development measurements only. The renderer neither creates nor
reads them.

## Pi 4 texture orientation passes

[Fixed-size measurements](11_milkdrop_pi4_flips.csv) compare the same
patched renderer with feedback masks 7 and 15, direct output enabled,
a 48×36 mesh, 960×540 internally and interval 2 on 1080p120 HDMI.
Alternate trial order per preset, use live PCM and seed 1, discard the
first two-second window and measure the next six seconds. The new
counter records the actual Y-flip draws in the preset renderer.

Five of six presets removed all orientation draws. Across all six,
the control performed 3,249 draws for 1,786 rendered frames. The new
path performed 456 for 1,840, all on Barium Titanate. Mean GPU time
per preset fell from 18.32 to 16.89 ms (7.8%). Mean FPS increased
from 49.43 to 50.97 with the 60 FPS cap. Strange Attractor went from
41.9 to 47.3 FPS. Swirlie 2 held 60 FPS on both, with GPU time falling
from 11.17 to 7.67 ms.

Barium Titanate uses point-wrapped main reads. An experimental shader
that reflected the centre of the selected row produced a one-pixel
error of 127/255 per frame on a high-contrast boundary test. Discard
that variant and retain the original copies for unsupported reads.
The retained patch passed software EGL tests on GLES2 and GLES3,
including feedback, vector changes, a textured shape, point fallback,
direct output, cuts and blend fallback. Classic filters and echo use
asymmetric orientation checks because their corner colours vary by run.
These checks do not establish pixel identity for every preset on V3D.

[Four adaptive pairs](11_milkdrop_pi4_flips_adaptive.csv) used the
fast-selection policy with adaptive mesh and the default Pi 4 ladder.
The optimized renderer performed zero orientation draws over 2,164
settled frames versus 2,886 draws for the same frame count previously.
Bass With Flover and Airhandler held 120 FPS at 960×540 and 768×432
respectively. Fractal Descent held 60 FPS at 768×432. Strange Attractor
held 60 FPS at 768×432 instead of 640×360, a 44% increase in source
pixels. Neither series changed HDMI timing or recorded missing PCM.
Peak reported temperature was 67.7 °C. Keep the new mask opt-in
pending longer trials and visual checks on the physical display.

## Pi 4 multi-pass blur (discarded)

[Eight paired trials](11_milkdrop_pi4_blur.csv) compared folded flips
with and without a blur optimization at 960×540, 48×36 mesh and a 60 FPS
cap on 1080p120 HDMI. Each run used six settled seconds of live audio.
Skipping inactive edge calculations, retaining constant uniforms and
pruning unused blur levels left the draw count per frame unchanged on
every preset. Mean GPU time went from 19.98 to 20.03 ms and mean FPS
from 50.16 to 50.05. A narrower scratch texture changed high-contrast
pixels by up to 8/255. The trial code was removed. Mask 31 and
`blur_draws` in the historical data refer only to that experiment.

## Pi 4 tile loads before warp and composite

A [six-preset pilot](11_milkdrop_pi4_tiles_pilot.csv) used mask 15 with
a temporary environment switch for clears and invalidation. At 960×540
and a 60 FPS cap, mean GPU time fell from 16.89 to 16.24 ms and FPS
rose from 50.98 to 51.71. Keep the trial opt-in for its larger savings
near the 8.33 ms budget at 120 Hz.

The [guarded build](11_milkdrop_pi4_tiles.csv) compared masks 15 and 31
with adaptive mesh and fast selection on 1080p120 HDMI. Alternate order
per preset, seed 1, live PCM, six settled seconds per run. All three
held 120 FPS with zero late flips and unchanged source sizes. Mean GPU
time fell from 7.17 to 6.54 ms (8.7%). Bass With Flover and Swirlie 2
used 960×540, Airhandler 768×432. Peak temperature was 70.6 °C.
These are short runs on selected presets. No higher rung was demonstrated.

GLES2 and GLES3 software tests compare each output path with itself
before and after enabling tile discard. They include feedback, vectors,
point sampling, a textured shape and cuts. A clip fixture checks that
partially written targets retain prior pixels. The GLES3 point fixture
already differs between direct and borrowed output on mask 15 (176
channel values, maximum difference 127/255). Tile discard did not
change either path. Direct default-framebuffer invalidation needs
physical display inspection. The host test uses an offset FBO.

## Butterchurn shader conversion review

[Butterchurn](https://github.com/jberg/butterchurn/blob/fbac2f6bab62fd9c6a50ebbeb29359c5eb05903e/src/rendering/shaders/warp.js#L154-L335)
wraps converted shader bodies and compiles and links WebGL programs.
The [browser converter](https://github.com/jberg/milkdrop-preset-converter/blob/df7b41c3573ce78b857d123a7f633717bdd57ef3/src/index.js#L9-L23)
uses hlslparser-js. The [Node converter](https://github.com/jberg/milkdrop-preset-converter-node/blob/b9de8b925a1ad2f58f4ba20fd4429b2f5a5321bf/src/index.js#L63-L70)
uses an [ES 3.00 translator and GLSL optimizer](https://github.com/jberg/milkdrop-shader-converter/blob/291c8851d2ed0769fce5d06cf32b39d51d027875/src/main.cpp#L124-L162).
The resulting GLSL still needs driver compilation. A different optimizer
could change steady GPU cost, but there is no Pi measurement of that here.

Our [pack builder](../../tools/milkdrop_pack/milkpack/translate.py)
already pretranslates ES 1.00 for Pi 3. Pi 4 and 5 use ES 3.00.
The Pi 4 reported zero pack cache hits across 40 translated stage loads
in the fixed pilot and two adaptive sweeps (20 + 10 + 10, including
repeats). This counts source translations, separate from driver caching.
Profile translation and driver compile/link separately before adding
a bounded RAM-only reuse path. Retain projectM's target-specific
sampler, motion vector and feedback handling. No new disk cache.

## Pi 4 GLSL optimizer (discarded)

Tested the [optimizer revision pinned by Butterchurn's Node converter](https://github.com/jberg/glsl-optimizer/tree/b8eba1e4c67b6c38c14c4a2cf473133181faca0a)
with the ES 3.00 fragment target after projectM translation and flip
folding. The original build stalled in recursion detection on the host
and timed out on the Pi. Rebuilding with `-fno-strict-aliasing` resolved
the stalls in this sample. Each optimizer invocation ran in an isolated
child with a 350 ms alarm and returned source through shared memory.
No shader files or new runtime dependencies were installed.

[Five complete pairs](11_milkdrop_pi4_glsl.csv) used the same temporary
binary, mask 31, direct output enabled, seed 1, 48×36 mesh, live PCM,
960×540 source and 1080p120 HDMI. Alternate order per preset. Start at
interval one, allow the guard to step down, discard the first reporting
window and compare six settled seconds. Both paths held 120 FPS on Bass
With Flover and Swirlie 2. The other three selected interval two.
Mean GPU time was 14.11 ms baseline and 14.12 ms optimized. Mean FPS was
78.75 and 78.68 respectively. Peak temperature was 72.1 °C with zero
silent PCM windows. The sixth preset, Barium Titanate, was skipped after
the optimized composite failed compilation with an invalid integer
`mod` call. The renderer recorded the error even after retrying the
original shader. Exclude this preset from both timing averages.

[Stage timings](11_milkdrop_pi4_glsl_stages.csv) are in microseconds,
with input/output lengths in bytes. Across eight paired stages, total
driver compile/link time fell from 380 to 202 ms. The optimizer added
758 ms including process isolation. Translation, optimization and
compile/link together averaged 87 ms per preset before and 203 ms after.
These timings exclude other loading and first-draw work.

Offscreen Pi 4 V3D checks compared four 160×90 frames without live
audio. All six deterministic fixtures matched exactly. Fractal Descent
and Bass With Flover also matched. The other four pack presets varied
between baseline repeats, so pixel equivalence is unresolved for them.
No optimizer code was retained.

## Pi 4 per-vertex arithmetic

The [mesh arithmetic patch](https://github.com/bbangert/projectm/commit/68b468866b383661d05c2b9f4ba113793ae6c922)
converts eligible arithmetic trees to ordered operations at load time.
Compare mask 31 with 63 in the same binary on 1080p120 HDMI with live
PCM, seed 1 and direct output. No preset data is persisted.

[Fixed-grid pairs](11_milkdrop_pi4_arithmetic_fixed.csv) used 960×540,
48×36 mesh and a 60 FPS cap. Alternate order and ignore the first two
seconds, then average six seconds. Mesh time on Gone Wrong fell from
5.55 to 2.92 ms, FPS rose from 56.2 to 60.1 and late flips fell from
46/339 to 0/362. Airhandler held 60 FPS as mesh time fell from 5.18
to 3.19 ms. Fickle Will improved from 43.5 to 48.1 FPS with mesh time
falling from 8.12 to 4.21 ms.

[Adaptive pairs](11_milkdrop_pi4_arithmetic_adaptive.csv) reversed
order and used fast selection. Gone Wrong held 60 FPS at 960×540
with a 32×24 mesh and no late flips on either path. It did not sustain
120 FPS. Airhandler held 120 FPS at 768×432. Fickle Will stayed at
768×432 but selected 32×24 instead of 24×18, with three late flips out
of 359 versus zero out of 362. Selection varies with timing and audio.

A separate Pi 4 comparison used each preset's actual per-vertex program
with controlled inputs over 16 full grids. All ten warp parameters were
bit-identical at each of 87,024 vertices. Host GLES2 and GLES3 tests
also compare pixels for arithmetic and conditional fallback fixtures.
These tests do not establish equivalence for the full preset pack.

A [longer full-grid repeat](11_milkdrop_pi4_arithmetic_repeat.csv)
on Gone Wrong reversed the first pair's order and used 16 settled
seconds per variant. Mesh time fell from 5.29 to 3.09 ms, FPS rose
from 57.16 to 60.00, and late flips fell from 92/918 to 0/962. Peak
reported temperature across all three sweeps was 72.5 °C. No reporting
window recorded silent PCM. Keep the new option experimental.

## Pi 4 full arithmetic comparison

The [standing suite](11_milkdrop_pi4_suite.csv) preserves all 24 presets
from the broad sweep, four additional presets from focused trials and
Gone Wrong. The [paired summary](11_milkdrop_pi4_arithmetic_summary.csv)
and [raw HDMI windows](11_milkdrop_pi4_arithmetic_hdmi.csv) include the
three original adaptive pairs and 26 more using the same renderer and
settings. Compare mask 31 with mask 63, both with direct output, adaptive
mesh and fast selection on 1080p120 HDMI. This isolates the option within
the adaptive policy. It does not compare against stock firmware.

Each variant contributes six settled seconds per preset. Live PCM varied.
Two interrupted Oscilloscope pairs with missing audio were discarded and
both variants rerun after playback resumed. No accepted window recorded
missing PCM. Offscreen checks are excluded. Peak temperature was 72.5 °C.
The [summary tool](../../tools/milkdrop_pack/presentation_summary.py)
checks both variants against the complete roster.

The mean rose from 76.38 to 78.44 FPS, but the median paired change was
zero. 27 of 29 changed by less than one FPS. Eight presets held the
120 FPS target before and nine after, using the 98% rate and 2% late
thresholds. Oscilloscope moved from 60.0 at 960×540 to 118.03 at 768×432.
This accounts for most of the mean gain. Start From a Cat Head also
selected a smaller image, from 768×432 to 640×360 at about 60 FPS.
Fickle Will used a finer mesh. Only 007 missed cadence on both paths,
improving from 54.90 to 57.97 FPS at 480×270. The short runs do not
establish that the selection changes repeat under other audio or load.

### Performance and Quality on Pi 4

The [29-preset comparison](11_milkdrop_pi4_intermediate_summary.csv)
uses the installed mask 63, direct output, adaptive mesh and fast
selection on 1920×1080 at 120 Hz. Each pair ran on the same test binary,
alternating order across presets. The only change was the 704×396 step
after 768×432 at full and half refresh (`tier`, now Performance).
Each result uses three settled two-second windows with seed 1 and live
audio. A held target requires at least 98% of its rate and at most 2%
late flips. The [raw HDMI samples](11_milkdrop_pi4_intermediate_hdmi.csv)
contain no silent audio windows.

The mean rose from 78.57 to 82.67 FPS. Gone Wrong and Altar to a Shadow
moved from 960×540 at 60 FPS to 704×396 at 120 FPS. This increased the
count holding 120 from 9 to 11. Squeakers kept 60 FPS with more pixels
and Pulsecube kept 60 FPS with fewer. Only 007 missed cadence in both
runs. The [time to the last resolution change](11_milkdrop_pi4_intermediate_timing.csv)
is measured from the presenting event, with zero for an unchanged size.
Among 18 presets that selected half refresh both times, the median
paired delay was 0.87 seconds. The mean time rose from 3.34 to 4.86
seconds. The renderer caches the choice in RAM for subsequent plays.

The [mode comparison](11_milkdrop_pi4_profiles_summary.csv) reuses those
Performance samples and adds a [Quality sweep](11_milkdrop_pi4_quality_hdmi.csv)
on the same output, with the profile-aware binary. Quality tried
1280×720 first and paced every other vblank. All 29 held 60 FPS
(mean 59.95). Eight selected 1280×720, seven 960×540, twelve 768×432,
one 704×396 and one 480×270. Quality raised the source size on 12 and
matched Performance on 17. Gone Wrong held 60.0 FPS at 960×540 with a
48×36 mesh versus 119.97 FPS at 704×396 with a 32×24 mesh in Performance.
Both samples had zero late flips. The peak across all three settings
was 70.6 °C. Live audio varied across runs. In particular, 007 used
480×270 at half refresh in both modes, so its change in cadence cannot
be attributed to the mode alone.

A [30-second repeat](11_milkdrop_pi4_intermediate_repeat.csv) on Gone
Wrong reversed the original test order and used the final profile
binary. Installed settings presented 1,804 frames at 60.00 FPS at
960×540. Performance presented 3,607 at 119.99 FPS at 704×396.
Both used a 32×24 mesh with zero late frames or silent audio samples.

A live Performance → Quality → Performance switch kept Gone Wrong locked
on 1080p120 HDMI. During selection some flips were late. Once settled,
the renderer returned to 704×396 at 120 FPS after 960×540 at 60 FPS.
A separate 1080p60 simulated KMS check on the same Pi used one vblank
per frame throughout both switches and settled at 960×540 in both
modes. This checks selection and pacing without a physical 60 Hz TV.

### Predictive resolution selection on Pi 4

The opt-in `--predictive-selection` trial uses per-frame GPU timer
queries to bypass unlikely sizes during fast selection. It pairs each
presented frame with a query ticket so unavailable, disjoint or reused
queries cannot supply another frame's timing. The selector still needs
sustained missed flips and measures the destination before accepting it.
See the [renderer options](../../c_src/milkdrop_renderer/README.md#performance-and-quality)
for the estimator and fallback. All timing history stays in RAM.

The [29-preset comparison](11_milkdrop_pi4_predictive_summary.csv) used
Performance, physical 1920×1080 at 120 Hz, feedback mask 63, seed 1 and
live audio. Each run started a fresh renderer with the same binary and
a locked preset. Only the prediction flag changed. The first variant
alternated by preset. Time runs from the presenting event to the final
step-down event, including changes of frame interval. Zero means the
starting size held. The path columns list the internal sizes after each
step. These times exclude loading, shader compilation and the final
cadence confirmation.

The [HDMI samples](11_milkdrop_pi4_predictive_hdmi.csv) exclude the first
two-second window ending after the last step from settled measurements.
The next three windows determine steady performance. Reproduce the
cadence check with the following command from the repository root.

```sh
python3 tools/milkdrop_pack/presentation_summary.py docs/plans/11_milkdrop_pi4_predictive_hdmi.csv original predict
```

| Metric | Sequential | Predictive |
| --- | ---: | ---: |
| Mean seconds to last change | 3.66 | 2.86 |
| Mean seconds for 18 presets targeting 60 FPS | 4.76 | 3.51 |
| Total level changes | 81 | 50 |
| Presets taking over five seconds | 8 | 5 |
| Mean settled FPS across presets | 82.67 | 82.67 |
| Presets meeting the suite's cadence threshold | 27 | 29 |

Twelve presets saved over half a second and one took over half a
second longer. The median paired saving was only 0.06 seconds. All
11 presets targeting 120 FPS held that cadence in both runs. Gone
Wrong followed the same path to 704×396 with a 32×24 mesh and no late
settled flips. The new selector reached that size in 5.24 seconds
versus 5.60. The full suite peaked at 67.7 °C with no silent audio
samples.

A [six-preset repeat](11_milkdrop_pi4_predictive_repeat.csv) reversed
the variant order after limiting extra query checks to initial trials.
The mean time to the last change fell from 6.14 to 3.95 seconds in
this deliberately selected subset. Strange Attractor again saved
about two seconds and 007 saved about three. Gone Wrong again held
120 FPS at 704×396. Each variant missed the cadence threshold once
in the repeat, sequential on 007 and predictive on Pulsecube.

Final sizes matched on 26 of 29 presets in the full run. Prediction
chose a smaller size on Pulsecube and Squeakers and a larger one on
Fickle Will. In the repeat, Squeakers and Fickle Will matched, while
Pulsecube reversed the difference. Both selectors tried 960×540 at
60 FPS on Pulsecube each time. Prediction kept it on the repeat with
2.24% late flips. Live audio varied between runs, so these differences
cannot be attributed to prediction alone. Keep the option experimental.
Only Performance on Pi 4 has physical HDMI results here.

### Reusing frame-invariant warp equations on Pi 4

The [mesh invariants patch](https://github.com/bbangert/projectm/commit/5790cf925283f4ae907724fe63d0efb80a1abd9c)
evaluates supported operations shared by all vertices once per mesh.
The benchmark uses bit 64 together with arithmetic bit 32. No programs,
results or preset settings are persisted by the renderer.

The [controlled Pi 4 test](11_milkdrop_pi4_invariants_cpu.csv) used the
standing roster's per-pixel programs. For each preset, compare all ten
warp outputs bit-for-bit with the original interpreter over 16 frames
of 49×37 vertices with controlled time, Q variables and audio inputs.
All 841,232 vertex comparisons matched, including fallback programs.
This checks equations, not visual equivalence between different grids.

For timings, compare the current arithmetic evaluator with and without
reuse at a fixed 48×36 grid. Precompute radius and angle, alternate
order, discard a warm-up batch and take the median of 15 batches of six
grids per variant. This includes vertex setup and excludes GL work.
The mean across the 29 per-preset medians fell from 0.681 to 0.616 ms
per grid (9.6%). Gone Wrong fell from 1.636 to 0.953 ms, Airhandler
from 1.635 to 1.127 ms and Fickle Will from 2.681 to 1.836 ms.
Squeakers took 5.9% longer in this sample. Most presets saved little.

In the initial live trial, Gone Wrong stayed on 48×36 and dropped to
60 FPS because mesh cost fell below the 30% threshold for testing a
smaller grid. The experimental Performance path now allows a first
grid trial at 15% of the budget at high refresh. It still requires
measured improvement. The first two pairs were rerun on this build.

The [HDMI summary](11_milkdrop_pi4_invariants_summary.csv) and
[raw windows](11_milkdrop_pi4_invariants_hdmi.csv) compare masks 63 and
127 on physical 1080p120 HDMI with live audio, Performance, seed 1,
adaptive mesh and sequential resolution selection. Alternate variant
order, discard the first window after the final step and measure the
next three two-second windows. Reproduce the summary with the following
command.

```sh
python3 tools/milkdrop_pack/presentation_summary.py docs/plans/11_milkdrop_pi4_invariants_hdmi.csv original invariants
```

Both paths held 120 FPS on 11 presets. Mean settled FPS was 82.67
versus 82.73. Only the control missed the suite threshold on 007,
whose mesh cost barely changed. The paired run peaked at 69.6 °C and
recorded no silent PCM. Live audio varied across runs.

Gone Wrong held 120.03 FPS with a 32×24 grid and zero late flips on
both paths. The new path used 768×432 instead of 704×396. Airhandler
went from 768×432 to 960×540 with a smaller grid. Squeakers used a
finer grid at 704×396 versus 768×432. Inf Fin Bnd and Bass With Flover
used smaller grids at unchanged resolution and cadence.

The [reverse-order repeat](11_milkdrop_pi4_invariants_repeat.csv)
reproduced both resolution gains on Gone Wrong and Airhandler at
120 FPS without late flips. Gone Wrong's settled mesh time fell
from 1.101 to 0.654 ms. Keep this opt-in pending wider evaluation
of the grid tradeoffs. Physical testing covered Pi 4 Performance only.

### Retrying a finer mesh on Pi 4

A smaller grid selected during a slow 120 FPS trial can outlive that
trial even after a change to 60 FPS or a smaller render target.
The opt-in [mesh refinement](../../c_src/milkdrop_renderer/README.md#retrying-a-finer-mesh)
checks for spare GPU time and tries one step finer. It uses existing
per-frame query tickets and retains the RAM-only cache.

The [paired summary](11_milkdrop_pi4_refine_summary.csv) compares
feedback mask 127 with and without `--refine-mesh`. Both use Performance,
sequential resolution selection, physical 1080p120 HDMI, live audio and
seed 1. Alternate order across presets. Discard the two-second window
containing the last mesh change or resolution step, then measure three
settled windows. No silent PCM was reported. Peak temperature was 69.1 °C.
To check the [raw samples](11_milkdrop_pi4_refine_hdmi.csv), run the
following command from the repository root.

```sh
python3 tools/milkdrop_pack/presentation_summary.py docs/plans/11_milkdrop_pi4_refine_hdmi.csv original refine
```

Both variants met the cadence threshold on 28 of 29 presets and held
all 11 full-refresh targets. Mean settled FPS was 82.68 without and
82.67 with refinement. Gone Wrong kept 768×432, a 32×24 mesh and
120 FPS with no late flips. Three presets finished with 48×36 instead
of 32×24 at identical resolution and target cadence.

| Preset | Internal size | Original FPS | Refined FPS | Late flips with refinement |
| --- | --- | ---: | ---: | ---: |
| Fickle Will | 768×432 | 60.00 | 59.87 | 0.83% |
| Inf Fin Bnd | 768×432 | 60.00 | 60.10 | 0% |
| Bass With Flover | 960×540 | 119.97 | 119.97 | 0% |

Pulsecube and Start From a Cat Head finished one size lower with the
option enabled. Pulsecube missed the cadence threshold in the control
and 007 missed it with refinement. None of these three recorded a grid
change in either run. Live audio and system load varied between runs.

The [seven-preset repeat](11_milkdrop_pi4_refine_repeat.csv) reversed
the order after limiting cache lookups to possible refinement trials
and starting the timing window on the next flip. All three finer grid
results repeated with no late flips. Fickle Will and Bass With Flover
recorded grid changes consistent with refinement. Inf Fin Bnd stayed
on the full grid throughout its second experimental run, so that pair
does not isolate the effect of refinement. Pulsecube's resolution
difference reversed, Start From a Cat Head matched and 007 missed
cadence only in the control. Gone Wrong again held 120 FPS at 768×432
with a 32×24 grid. These short runs measure grid density and timing.
They do not establish perceptual improvement on every preset or cover
other boards. The option remains experimental.

### Extending the mesh arithmetic evaluator on Pi 4

The [extended evaluator](https://github.com/bbangert/projectm/commit/eae96fb5b765c2e37ee5e9e696d634bf473cf463)
keeps programs using square, square root, arctangent, minimum, maximum
and pure conditional expressions on the fast path. Programs with
side effects in a conditional still fall back as a unit.

The [fixed-grid results](11_milkdrop_pi4_math_cpu.csv) use the same
controlled inputs and methodology as the frame-invariant trial.
Compare all ten warp parameters with the original interpreter for
16 frames of 49×37 vertices per preset. All 841,232 comparisons
matched. For the CPU timing comparison both variants enable frame
reuse. Alternate order and measure 15 batches of six grids each after
warm-up. The mean of the 29 per-preset medians fell from 0.605 to
0.404 ms per grid. These measurements exclude GPU rendering.

| Preset | Prior ms | Extended ms |
| --- | ---: | ---: |
| Gone Wrong | 1.111 | 1.101 |
| Slime Slide | 3.372 | 1.345 |
| Squeakers | 4.876 | 1.877 |
| Inf Fin Bnd | 0.753 | 0.342 |
| Bass With Flover | 0.867 | 0.377 |

The [HDMI comparison](11_milkdrop_pi4_math_summary.csv) used the same
binary with masks 127 and 255. Both enabled refinement, sequential
resolution selection, Performance, physical 1080p120 HDMI, live PCM
and seed 1. Alternate order by preset and measure three two-second
windows after discarding the window containing the last grid or level
change. To check the [raw samples](11_milkdrop_pi4_math_hdmi.csv), run the following command.

```sh
python3 tools/milkdrop_pack/presentation_summary.py docs/plans/11_milkdrop_pi4_math_hdmi.csv original math
```

All 11 presets targeting 120 FPS held it in both variants. Mean FPS
was 82.70 in the control and 82.68 with extended math. The control
met all 29 cadence targets. Pulsecube was the one miss with extended
math at 59.4 FPS with 2.24% late flips. Peak temperature was 69.6 °C
with no silent PCM. Gone Wrong held 120 FPS on both paths at 768×432
and 32×24 with no late flips.

Slime Slide reduced live mesh time from 2.181 to 1.053 ms. Inf Fin Bnd
fell from 1.315 to 0.683 ms and Bass With Flover from 1.310 to 0.799 ms.
All three used the same grid and resolution as their respective
controls. Squeakers went from 24×18 to 32×24 at 768×432 with 0.28%
late flips on both paths. Fickle Will selected 768×432 over 704×396.

The [reverse-order repeat](11_milkdrop_pi4_math_repeat.csv) confirmed
lower mesh times on Slime Slide, Inf Fin Bnd, Bass With Flover and
Squeakers. Squeakers used 32×24 on both paths this time, with 704×396
in the control and 768×432 with extended math. Fickle Will's resolution
difference reversed. Pulsecube again missed cadence with the option
enabled (58.03 FPS at 960×540 versus 60 FPS at 768×432). Its preset has
no per-pixel equations to accelerate. Live audio varied, and the short
runs cannot isolate the cause of those misses. Keep the extension
opt-in. Physical tests covered Pi 4 Performance only.

### Testing an 832×468 intermediate size on Pi 4

The [intermediate-size option](../../c_src/milkdrop_renderer/README.md#intermediate-render-size)
places 832×468 between 960×540 and 768×432 at both full and half
refresh. Rendering at 832×468 uses 17.4% more pixels than 768×432.
The jump from 768×432 to 960×540 would require 56.25% more.

The [paired comparison](11_milkdrop_pi4_832_summary.csv) used one
binary with Performance, feedback mask 255, mesh refinement, sequential
selection, seed 1 and live audio on physical 1080p120 HDMI. Only
`--intermediate-size` changed. Alternate the starting variant across
the roster and use a fresh renderer per run. Measure time from the
presenting event to the last step-down event, reporting zero if the
starting size held. This excludes initial loading and final confirmation.
For cadence, discard the window containing the last level or grid change
and use the next three two-second windows. Check the
[raw samples](11_milkdrop_pi4_832_hdmi.csv) with the following command.

```sh
python3 tools/milkdrop_pack/presentation_summary.py docs/plans/11_milkdrop_pi4_832_hdmi.csv original step
```

| Metric | Original | With 832×468 |
| --- | ---: | ---: |
| Mean seconds to last change | 3.80 | 4.32 |
| Mean settled FPS | 82.70 | 82.66 |
| Presets holding 120 FPS | 11 | 11 |
| Presets meeting cadence | 29 | 28 |

Eight presets used the new size, two at 120 FPS and six targeting
60 FPS. Fickle Will was the only miss, at 59.17 FPS with 2.25%
late flips and a 32×24 grid instead of 48×36. Pulsecube went from
768×432 to 960×540 without settling on the new size. No preset ended
at lower resolution. Live audio and system load varied. The median
paired increase in time to the final step was 0.74 seconds. Gone Wrong
took 2.11 seconds versus 1.37 and held 119.97 FPS at 768×432 on a
32×24 grid with no late flips on either path. The full run peaked at
69.1 °C without silent audio samples.

In the [six-preset reverse-order repeat](11_milkdrop_pi4_832_repeat.csv),
Rose 4 Shifted Tiles and Geiss Remix 2 again held 832×468 at 120 FPS.
Fractal Descent and Pulsecube held it at 60 FPS. Gone Wrong was
unchanged. Fickle Will missed cadence in both runs, with 5.40% late
flips in the control and 3.95% at 832×468. Keep the option experimental
given the extra startup time and the inconsistent cadence on this preset.
Only Performance on Pi 4 has physical HDMI coverage for this option.

### Predictive selection with the 832×468 ladder on Pi 4

The [combined benchmark](../../c_src/milkdrop_renderer/README.md#predictive-selection-with-the-intermediate-size)
adds prediction to the intermediate-size trial. The [paired results](11_milkdrop_pi4_832_predictive_summary.csv)
use the same 29 presets and binary on physical 1080p120 HDMI. Both use
Performance, feedback mask 255, refinement, the 832×468 size, seed 1
and live PCM. Only prediction changes. Each launch starts with a cold
renderer cache. The starting variant alternates by preset.

Time runs from the presenting event to the last step-down event,
including interval changes. Zero means the starting size held. It
excludes loading and final confirmation. Discard the window containing
the last mesh or level change, then average three two-second windows.
To verify the [HDMI samples](11_milkdrop_pi4_832_predictive_hdmi.csv),
run the following command from the repository root.

```sh
python3 tools/milkdrop_pack/presentation_summary.py docs/plans/11_milkdrop_pi4_832_predictive_hdmi.csv original predict
```

| Metric | Sequential | Predictive |
| --- | ---: | ---: |
| Mean seconds to last change | 4.36 | 3.01 |
| Total level changes | 107 | 58 |
| Presets taking over five seconds | 13 | 4 |
| Presets settling at 832×468 | 8 | 9 |
| Mean settled FPS | 82.65 | 82.56 |
| Presets meeting cadence | 27 | 27 |

The median paired saving was 1.15 seconds. Sixteen presets saved over
half a second and two took over half a second longer. All 11 full-rate
presets held 120 FPS, including Rose 4 Shifted Tiles and Geiss Remix 2
at 832×468. Gone Wrong tried both 832×468 and 768×432 on each path.
It reached 768×432 in 2.10 seconds in both runs, with a 32×24 grid,
119.97 FPS and no late flips. Only zhuGan changed final size, rising
from 768×432 to 832×468. Mesh sizes matched throughout the roster
at settlement. Pulsecube and 007 missed cadence on both paths.
Peak temperature was 70.1 °C with no silent PCM samples.

The [reverse-order repeat](11_milkdrop_pi4_832_predictive_repeat.csv)
covered eight selected presets. Mean time to the last change was
4.88 seconds sequentially and 5.01 with prediction. Fractal Descent
and 007 again saved time. Getting Beat and zhuGan took about four
seconds longer each. The zhuGan size difference reversed, with
832×468 sequentially and 704×396 with prediction. Both paths tried
832×468. Pulsecube met cadence on both paths and 007 missed on both.
Live audio varied, and this subset was deliberately selected. Keep
the combination opt-in given the uneven timing results. Physical
testing covered Pi 4 Performance only.

### Pi 4 classic direct rendering

The [classic direct patch](https://github.com/bbangert/projectm/commit/e03af4f742bc38b4f9c41583ee70ac56265b00d1)
allows the classic video echo, gamma and filter passes to draw to the
scanout crop. This saves the final texture copy. It requires folded flips,
a full-screen first pass and a warp that cannot discard pixels. The
incoming preset can still use the previous composite as its initial
texture. Point-sampled programmable composites keep the borrowed path.

The [paired HDMI run](11_milkdrop_pi4_classic_direct_hdmi.csv) used the
same binary on a Pi 4 at 1920×1080, 120 Hz, Performance, live audio,
seed 1 and a fresh process per variant. The variants alternate order by
preset. The control uses mask 255 and the trial adds only bit 256.
Each [summary row](11_milkdrop_pi4_classic_direct_summary.csv) uses
three settled two-second windows per variant. A pass requires at least
98% of selected cadence with at most 2% late flips.

```sh
python3 tools/milkdrop_pack/presentation_summary.py docs/plans/11_milkdrop_pi4_classic_direct_hdmi.csv original classic
```

| Metric | Control | Classic direct |
| --- | ---: | ---: |
| Presets rendering directly | 19/29 | 26/29 |
| Direct frames / settled frames | 9,358/14,408 | 13,698/15,141 |
| Presets holding 120 fps | 11 | 13 |
| Presets holding selected cadence | 28 | 29 |
| Mean settled fps across presets | 82.62 | 86.85 |

In the first pass, Strange Attractor, Pulsecube and Geiss Remix 2
settled one size higher. Royal Mashup (127) and Geiss Remix went from
960×540 at 60 fps to 768×432 at 120 fps. At unchanged sizes,
Oscilloscope and Swirlie 2 held 120 fps with GPU time falling from
8.13 to 7.27 ms and 6.60 to 5.37 ms respectively. Gone Wrong held
120.03 fps at 768×432 with a 32×24 mesh on both paths. The remaining
three borrowed presets used point sampling. Peak temperature was
71.6 °C and no PCM samples were silent.

The [reverse-order repeat](11_milkdrop_pi4_classic_direct_repeat.csv)
covered all seven newly eligible presets, Gone Wrong and 007. Royal
Mashup and Geiss Remix again traded resolution for 120 fps. Strange
Attractor and Geiss Remix 2 again moved up a size. Strange Attractor
was close to the limit at 1.96% late flips. Both Pulsecube runs used
960×540 this time, with late flips falling from 2.53% to zero.
Oscilloscope and Swirlie 2 again saved 0.90 and 1.30 ms of GPU time.
Gone Wrong held 120 fps on both paths. The 007 cadence miss reversed
despite its unchanged rendering path, consistent with variable live
input or load. Both variants passed eight of these nine repeat pairs.
Pi 4 now defaults to `:classic_direct` in both profiles.
Only Pi 4 Performance has physical measurements for this change.

### Pi 4 resolution headroom with expanded direct output

The deployed Pi 4 firmware uses mask 511. The [resolution trials](11_milkdrop_pi4_resolution_trials.csv)
ran its renderer on the 29-preset suite with live audio, Performance mode
and 1920×1080 at 120 Hz. The previous expanded-direct run supplied each
preset's starting size, fixed mesh and target cadence. The first trial
requested the next larger internal size, including 1024×576 above the
standard ceiling. The second repeated successes and tried a smaller
increase for misses. These temporary overrides did not change the
firmware's automatic ladder or write preset choices to disk.

Each measurement omits the first two seconds and averages the next
three two-second windows. Passing requires at least 98% of target FPS
and at most 2% late flips. A step down ends the trial early and leaves
the measurement fields empty. Both full passes used hardware scaling
and had no silent PCM samples. The peak temperature was 71.6 °C.

Eight presets held 1024×576 twice, six at 120 fps and two at 60 fps.
Five others passed a smaller increase and repeated it successfully
in the additional trial. In total 13 of 29 held a higher size twice.
Gone Wrong stepped down at 832×468 and averaged 109.3 fps with 9.74%
late flips at 800×450. On returning to automatic selection it held
120 fps at 768×432 with zero late flips. These short trials support
testing a higher ceiling with automatic fallback. They do not establish
that the larger sizes will hold across all audio or thermal conditions.

### Pi 4 automatic ladder with 1024×576 and 896×504

With the standard Pi 4 profile and intermediate sizes enabled, Performance
starts at 1024×576. Quality keeps 1280×720 above it. Both also consider
896×504 between 960×540 and 832×468. The predictor and plane tests use
the resulting ladder. The cutoff for full refresh remains 704×396.

The [HDMI comparison](11_milkdrop_pi4_expanded_hdmi.csv) paired the deployed
mask 511 renderer with a temporary build on the same Pi 4, alternating
order by preset. Both used live audio, 1920×1080 at 120 Hz, Performance,
adaptive mesh, prediction, seed 1 and a fresh process per run. The
[summary](11_milkdrop_pi4_expanded_summary.csv) uses three settled
two-second windows per run. The [timings](11_milkdrop_pi4_expanded_timing.csv)
measure elapsed time from presentation to the final resolution or interval
step, with zero for runs that stayed at the starting level.

```sh
python3 tools/milkdrop_pack/presentation_summary.py docs/plans/11_milkdrop_pi4_expanded_hdmi.csv original wide
```

| Metric | Deployed | Expanded |
| --- | ---: | ---: |
| Mean internal pixels per frame, equally weighted by preset | 391,144 | 425,863 |
| Mean settled fps | 86.73 | 86.70 |
| Presets holding 120 fps | 13 | 13 |
| Presets holding selected cadence | 28 | 28 |
| Mean seconds to last step | 2.46 | 3.78 |

Fourteen presets settled higher, fourteen stayed at the same size and
Squeakers went down one size. Nine selected 1024×576 and four selected
896×504. Mean pixel count increased 8.9%. Median paired time to last
step increased 0.54 seconds. Gone Wrong held 768×432 with a 32×24 mesh
on both paths. Star Forge v7 remade7d 1 missed cadence with the expanded
ladder at 2.53% late flips, while 007 missed only on the deployed ladder.
Peak temperature was 72.5 °C with no silent PCM samples.

The [reverse-order repeat](11_milkdrop_pi4_expanded_repeat.csv) sampled
six presets. Gone Wrong again held 120 fps at 768×432 and Rose 4 again
rose to 896×504. Squeakers consistently chose 704×396 with a 48×36 mesh
instead of 768×432 with a 32×24 mesh, holding 60 fps either way.
Star Forge and 007 passed on both paths this time. Milkdrop Mashup
Masters missed at 896×504 with 2.52% late flips. Live audio varied
between runs. Physical testing covered Performance only.

### Earlier overload detection on the expanded Pi 4 ladder

This experiment was removed after testing. At 15 measured flips, it
required four late flips per five-frame block, at least 12 valid GPU
samples and all but two valid samples over 140% of budget after deducting
mesh time. At half refresh it also checked at 60 flips for five misses
spread across all thirds. The existing 30 and 90 flip checks stayed in
place. Both builds used the expanded ladder and mask 511.

The [29-preset HDMI comparison](11_milkdrop_pi4_early_cadence_hdmi.csv)
used the preceding live-audio Performance protocol. Mean [time to last
step](11_milkdrop_pi4_early_cadence_timing.csv) fell from 3.47 to 3.43 s.
The median paired saving was zero. Six presets saved over half a second
and five took over half a second longer. [Settled rates](11_milkdrop_pi4_early_cadence_summary.csv)
averaged 86.69 and 86.76 fps. Both builds held 120 fps on 13 presets.
Gone Wrong took 2.65 s on both and held 768×432 at 120 fps.

A [reverse-order repeat](11_milkdrop_pi4_early_cadence_repeat.csv) on
six selected presets averaged 5.61 vs 5.53 s. Oscilloscope's initial
3.44 s penalty disappeared. Fickle Will saved 1.66 s after saving
4.42 s in the main pass. The timing differences with live audio were
too variable to justify changing the existing selection policy.

### Constant warp attributes on Pi 4 (discarded)

The constant warp trial
uses current vertex attributes for presets without per-vertex equations.
At 48×36 it avoids four buffer uploads totaling 72,520 bytes per frame.
The trial was compiled into the experimental renderer only.

The [29-preset HDMI run](11_milkdrop_pi4_constant_warp_hdmi.csv) compared
fresh processes on the expanded Pi 4 ladder with mask 511, Performance,
1080p120, live audio and seed 1, alternating variant order by preset.
The [summary](11_milkdrop_pi4_constant_warp_summary.csv) uses three settled
two-second windows per run. Peak temperature was 73.5 °C with no silent PCM.

```sh
python3 tools/milkdrop_pack/presentation_summary.py docs/plans/11_milkdrop_pi4_constant_warp_hdmi.csv original sample
```

Fourteen presets used constant parameters (zero measured mesh evaluation
time). Thirteen matched on resolution, mesh and target cadence. All 13
reported lower mean GPU time, averaging 12.70 ms before and 12.47 ms
after. Median paired GPU and CPU render/submit savings were each 0.17 ms.
Those timings overlap and should not be added. Across the full roster
mean FPS was 86.69 vs 86.84. Both paths held 120 fps on 13 presets.
Gone Wrong used per-vertex equations on both and held 768×432 at 120 fps.
The control missed cadence on Pulsecube and 007. The trial held all 29
but 007 did not use the optimization, so the full difference cannot be
attributed to this change.

The [12-preset reverse-order repeat](11_milkdrop_pi4_constant_warp_repeat.csv)
included Gone Wrong as a control. Both builds met cadence on all 12.
Nine eligible pairs matched size, mesh and cadence. Median GPU savings
remained 0.17 ms. Pulsecube dropped from 1024×576 to 960×540 in the trial.
The patch and build switch were removed because the presentation gains were small.

Software EGL comparisons matched exactly with changing frame parameters
when texture orientation was held constant. A separate comparison of
folded vs ordinary sampling with the optimization disabled differed by
at most two levels per 8-bit channel on both GLES backends.

### Sampling GPU timer queries on Pi 4

The renderer normally inserts and collects an elapsed-time query for
each frame. The trial keeps dense timing during resolution prediction
and mesh refinement, then samples every 17 frames. HDMI flip timing
continues on every frame. The [raw windows](11_milkdrop_pi4_sample_gpu_hdmi.csv)
pair the full timer path with the sampled path on the expanded ladder,
using Performance, mask 511, 1080p120, live audio, alternating order
and one fresh process per run. The trial used two builds. A follow-up
compared the same executable with and without `--sample-gpu`.

Reproduce the [settled summary](11_milkdrop_pi4_sample_gpu_summary.csv)
from the repository root with the following command.

```sh
python3 tools/milkdrop_pack/presentation_summary.py docs/plans/11_milkdrop_pi4_sample_gpu_hdmi.csv original timed
```

| Metric | Every frame | Sampled |
| --- | ---: | ---: |
| Presets holding 120 fps | 13 | 14 |
| Presets meeting selected cadence | 27 | 28 |
| Mean fps across 29 presets | 86.58 | 88.77 |
| Mean internal pixels per frame per preset | 425,704 | 436,270 |
| Mean seconds to last size or interval change | 3.62 | 2.96 |

Eight presets chose higher resolutions and two went lower. Absinthe
with MC Escher accounted for most of the FPS gain by switching from
1024×576 at 60 fps to 704×396 at 120 fps. Gone Wrong moved from 768×432
to 832×468 with the same 32×24 mesh and 119.30 fps. The [selection
timings](11_milkdrop_pi4_sample_gpu_timing.csv) show a median paired
saving of 0.11 s. In the 19 pairs with matching resolution, mesh and
target, the median paired saving in CPU render and submit time was
0.40 ms. GPU averages use different sample populations across variants.
Peak temperature was 72.5 °C with zero silent PCM samples.

The [reverse-order repeat](11_milkdrop_pi4_sample_gpu_repeat.csv)
used the final runtime switch for ten selected presets. All ten held
cadence on both paths. Six moved up in size with sampling, three stayed
at the same size and Absinthe moved from 1024×576 at 60 fps to 768×432
at 120 fps. Gone Wrong again held 119.30 fps at 832×468. This was a
selected subset with varying live audio. Physical testing covered Pi 4
Performance only. The switch remains opt-in via `:sample_gpu`.

### Pi 4 double-precision NEON mesh equations

The opt-in `:neon_mesh` benchmark adds bit 512 to `:sample_gpu`.
Both paths use predictive selection, the expanded ladder and sampled
GPU timing. The scalar control uses mask 511 and the candidate uses
1023. The renderer pairs independent vertices on AArch64 GLES3 and
leaves stateful or unsupported programs on the scalar path.

On the Pi 4, the [standalone test](../../c_src/milkdrop_renderer/test/neon_test.cpp)
checked 1,542 pairs with and without frame-invariant extraction. It
also checked scalar fallback for reads of previous vertex state and
random calls. A verification build rendered 16 offscreen frames per
preset and compared the final FP64 destinations for each paired lane
against scalar execution before conversion to float. No mismatch
occurred. Twelve presets executed at least one pair. Each preset ran
in a fresh process with a one-time diagnostic for the first pair.

The [fixed mesh measurements](11_milkdrop_pi4_neon_fixed.csv) used
a build with verification disabled, a test tone, seed 1, 480×270,
a 48×36 mesh and 90 offscreen frames per run. The two passes alternated
the order between presets and reversed it for the second pass.
All 12 eligible presets reduced mesh CPU time on both passes. Their
mean dropped from 0.820 to 0.571 ms per frame and the median reduction
by preset was 26.55%. Gone Wrong dropped from 1.422 to 0.870 ms.
The other 17 presets used the same scalar evaluator in both variants.
These numbers measure mesh work only.

The [HDMI run](11_milkdrop_pi4_neon_hdmi.csv) used Performance at
1920×1080, 120 Hz with live audio. The [paired summary](11_milkdrop_pi4_neon_summary.csv)
uses three settled two-second windows per variant. Both paths held
the selected cadence on all 29 presets. The scalar control held 120 fps
on 15 presets and the candidate on 14. The sole cadence change was
pulsecube, which used scalar evaluation in both runs and selected
704×396 at 120 fps versus 1024×576 at 60 fps. The 12 eligible presets
kept the same targets. Gone Wrong, Airhandler and Hexcollie moved
from 32×24 to 48×36. Gone Wrong also dropped from 832×468 to 768×432,
while the other two kept 1024×576. Peak temperature was 73 °C and
there were no silent PCM samples.

A [reverse-order repeat](11_milkdrop_pi4_neon_repeat.csv) covered
the seven presets whose resolution or mesh changed. All seven held
the same target across variants, including pulsecube at 60 fps.
Gone Wrong and Airhandler repeated the mesh changes and Gone Wrong
again chose the lower resolution. Hexcollie kept 32×24 on both paths.
The mesh savings did not produce a consistent increase in presented
FPS. The option remains off by default. Physical tests covered Pi 4
Performance only.

### Pi 4 Performance resolution selection with NEON

Pi 4 now defaults to `:fine_selection`, which keeps NEON and sampled GPU
timing enabled and adds `--fine-selection`. The control is `:neon_mesh`.
Both use feedback mask 1023. Other boards retain their previous defaults.

At 120 Hz, fixed 832×468 with the 48×36 mesh gave Gone Wrong
116.4–117.4 fps in three settled windows. A 32×24 mesh held 120 fps.
The new 816×459 step retains 16:9 and gives the full mesh another
chance before 768×432. KMS probes the union of both profile ladders
at takeover. Previously it used the Quality ladder, which omitted
the new Performance size and forced an extra presentation draw.

Trying the new step unconditionally increased mean time to the last
size or interval change from 2.97 to 3.43 seconds in the initial trial.
The final selection rule applies to the Pi 4 Performance ladder at
99 Hz or higher. A descent can try 816×459 at full refresh after
at least 15 measured frames where a 48×36 mesh consumed 8% or more
of the refresh period. Changes of level, grid or preset clear the
count. The predictor may still skip the size. The normal cadence and
thermal checks remain in effect. Choices stay in RAM.

The [final HDMI run](11_milkdrop_pi4_fine_hdmi.csv) paired 29 presets
at 1080p120 with live audio and alternated order. The [summary](11_milkdrop_pi4_fine_summary.csv)
uses three settled two-second windows per variant. Both paths selected
15 full-rate and 14 half-rate presets. Mean FPS was 90.92 versus 90.94.
Only Gone Wrong entered the extra step. It held 120 fps with zero late
flips at 816×459 versus 768×432, a 12.9% pixel increase at the same
48×36 mesh. Other changes cannot be attributed to the extra step.
One of the 29 candidates exceeded the 2% late threshold at 2.24%.
Mean [time to the last change](11_milkdrop_pi4_fine_timing.csv)
was 2.79 versus 2.82 seconds with zero median paired difference.
Peak temperature was 70.6 °C and there were no silent PCM samples.

The [reverse-order repeat](11_milkdrop_pi4_fine_repeat.csv) covered
the four changed resolutions and the late-frame outlier. All five
held cadence in both variants. Gone Wrong repeated the resolution
gain at 119.83 fps. Anglican't again chose a lower size with the
candidate, 704×396 versus 832×468, although it bypassed 816×459.
The runs used varying live audio. Hardware testing covered Pi 4
Performance only.

### Pi 4 live profile switch on deployed firmware

With Gone Wrong locked and audio playing on firmware
`8185b1f6-b555-549c-6437-19e1655ae7a7`, the same renderer switched
from Performance to Quality and back on the 1080p120 HDMI output.
Quality selected 1024×576 at interval 2. Two settled 600-frame
windows measured 59.9 and 60.0 fps. Performance returned to 816×459
at interval 1 and measured 120.0 fps over 1,200 frames. All three
windows used mask 1023 and a 48×36 mesh with direct output and plane
scaling on every frame, zero late flips and zero silent PCM samples.
This telemetry check covers one preset and does not assess visual
artifacts by eye. The 29-preset measurements above cover Performance.

### Adaptive upward resolution probing and expanded Pi 4 ceiling

The opt-in `:probe_resolution` pipeline adds `--probe-resolution` to
`:fine_selection`. Cold starts retain their original size. The guard
can climb one step at a time to the smaller of 1920×1080 and the HDMI
output. A probe keeps the current cadence and mesh. Only a confirmed
resolution enters the existing in-memory cache. The renderer resamples
the previous feedback texture on resize so ongoing trails can survive
a probe or fallback. The offscreen regression test checks feedback
across repeated size changes on software GLES2 and GLES3.

The initial [paired Performance run](11_milkdrop_pi4_upward_hdmi.csv)
used 29 presets, seed 1, live audio, alternating order and 1080p120 HDMI.
Each run collected at least five two-second windows after the last
size change. The [summary](11_milkdrop_pi4_upward_summary.csv) uses
the final three. Both variants held 120 fps on all 15 full-rate
presets. Swirlie 2 moved from 1024×576 to 1152×648 and Bass With Flover
climbed from 1024×576 through 1152×648 and 1280×720 to 1440×810.
Both held 120 fps with zero late flips in the settled windows. Individual
resizes occasionally cost a late flip. Gone Wrong held 816×459 and a
48×36 mesh in both runs. Peak temperature was 74 °C and no PCM samples
were silent.

The initial trial also probed at half refresh in Performance. Star Forge
tried 960×540 and fell back to 896×504. It missed the late-flip limit
in the settled sample (3.09%). The final guard restricts probes to the
profile's preferred interval. This preserves Quality's 60 fps trials.
The [Performance repeat](11_milkdrop_pi4_upward_repeat.csv) reversed
order on selected presets. Swirlie 2 repeated its gain, Bass With Flover
reached 1280×720 and Gone Wrong stayed at 816×459. Absinthe selected
704×396 versus 768×432 in both comparisons without an upward probe.
The reason for this regression is unresolved. Live audio and load
varied between runs, including for presets that never probed.

In the [Quality comparison](11_milkdrop_pi4_upward_quality.csv) all
three presets held the 60 fps target. Gone Wrong descended from 1280×720
to the new 1152×648 intermediate size instead of 1024×576. Swirlie 2 and
Bass With Flover both rose from 1280×720 to 1600×900. Bass With Flover
also tried 1920×1080 and rolled back to 1600×900. Tests used temporary
renderer binaries. These measurements do not establish visual quality
by eye or guarantee the same headroom across the preset pack.

### Absinthe and GPU timing during resolution selection

The Pi 4 sometimes dropped LuxXx - Absinthe with MC Escher from
768×432 to 704×396 before any upward trial. Holding the renderer at
768×432 after the first step down and bypassing further guard decisions
gave about 120 fps in all eight diagnostic runs. The test used HDMI at
1080p120 with live audio, alternating combinations of the expanded
ladder and feedback preservation in both orders.

The [15-frame traces](11_milkdrop_pi4_absinthe_trace.csv) show what
happened with decisions enabled. Control used the existing pipeline,
feedback enabled just resize preservation, ladder enabled the expanded
ladder and probing without preservation, and full enabled both. Every
run reached 768×432. The 15 settling flips were clean. The predictor
requested dense GPU timing during the next 30 flips, with six to eight
late flips. The following 30 flips at sparse sampling had zero or one
late flip. The old 60-flip shortcut dropped the worst hitch, then
rejected all four runs with eight total misses and kept the four with
fewer misses. Even the control dropped once. The trace identifies
the rejection mechanism, without establishing why individual runs
varied by a frame.

When sparse sampling is enabled and the predictor has at least 24 valid
samples, the guard now checks the part of the window after the first
30 flips before rejecting a full-rate size early. Recovery to at least
98% of target after dropping one hitch defers that rejection. The
regular two-second windows still include every measured flip. The
30-frame severe overload check and the usual confirmation thresholds
are unchanged.

The [four paired repeats](11_milkdrop_pi4_absinthe_repeat.csv) compared
the probe-enabled renderer with and without this change in alternating
order. Each run used a fresh process and seed 1. At a 48×36 mesh,
the previous build kept 768×432 twice. The revised build kept it four
times at 119.83–120.00 fps with one late flip across 2,883 measured
frames. This recovers 19% more pixels when the alternative is 704×396.

The [full HDMI trial](11_milkdrop_pi4_absinthe_hdmi.csv) alternated
order across 29 presets on the Pi 4 with upward probing enabled on
both builds. Two interrupted runs were discarded and their pairs
restarted. The [three-window summary](11_milkdrop_pi4_absinthe_summary.csv)
has no silent PCM samples. Both builds met the selected cadence on
all 29 presets. Fourteen control runs and 17 revised runs met the
120 fps target. Pulsecube, Fickle Will and Star Forge selected smaller
sizes at full refresh instead of half refresh. Absinthe improved from
704×396 to 768×432 and Gone Wrong held 816×459 on both paths. EVET
fell from 1152×648 to 1024×576 at the same cadence. The changing live
audio and load limit comparisons outside the repeated Absinthe trials.

A final reverse-order check swapped the EVET result (1152×648 with
the fix, 1024×576 without it), with both at 120 fps. Absinthe again
held 768×432 at 120 fps versus 704×396 at 119.87 fps. Across all six
paired comparisons the revised renderer kept 768×432 six times and
the control twice.

### Pi 4 vector trigonometry experiment

The discarded `MILKDROP_VECTOR_TRIG` build used glibc's two-lane FP64
sin, cos and atan in eligible paired equations. Both builds use NEON
and mask 1023. There is no fast-math flag. The standalone pair test
and 30 frames per preset passed scalar replay for all paired vertices
at the ten float warp outputs. This checks mesh inputs, not HDMI pixels
or equality of intermediate doubles.

The [fixed-mesh comparison](11_milkdrop_pi4_trig_mesh.csv) used a test
tone, seed 1, 480×270, 48×36 mesh and two 90-frame trials per build in
opposite orders. Six of 29 presets ran paired trig. Their equally weighted
mean mesh time fell from 0.8584 to 0.8472 ms. Three improved and three
regressed. Gone Wrong used paired arithmetic without paired trig and
took 0.9160 versus 1.0435 ms. Changes outside the trig path make it
unsafe to attribute all timing differences to the math calls.

The [live HDMI trials](11_milkdrop_pi4_trig_hdmi.csv) used Performance
at 1080p120 with upward probing, live PCM and three settled two-second
windows per run. Both variants held the same cadence on all seven presets
(five at 120 and two at 60), with zero silent samples. Bass With Flover
went from 1280×720 to 1440×810, but both reached 1440×810 in reverse
order. Gone Wrong went from 816×459 to 832×468 with a smaller mesh
(48×36 to 32×24) both times. The experiment was removed because it showed no repeatable resolution gain.

### Fixed mesh cost in upward resolution prediction

The discarded predictor estimated each sample as mesh time plus
the remaining GPU timer duration multiplied by the pixel count ratio.
This assumes mesh work contributes to the timer and stays fixed during
the trial. Missing or implausible mesh samples retain full scaling.

The [Pi 4 comparison](11_milkdrop_pi4_fixed_mesh_probe.csv) used
Performance on 1080p120 HDMI with live audio, seed 1 and the same
probe ladder and rollback policy on both builds. Runs alternated order.
The summary uses the final three settled two-second windows. All 29
pairs attempted identical upward steps. Swirlie 2 and EVET tried
1152×648 and Bass With Flover tried three sizes up to 1440×810.
Gone Wrong stayed at 816×459 with a 48×36 mesh at 120 fps.

The four differing outcomes were repeated in reverse order. Three
converged, including Bass With Flover at 1280×720 after both rolled
back. Star Forge swapped which build held 120 fps at 704×396 and
which selected 60 fps at 896×504 without either attempting a step up.
The first control run of that preset missed its cadence threshold.
All 66 runs reported zero silent PCM samples and peak temperature
was 74 °C. No repeatable quality gain was demonstrated. The original full-scaling predictor was restored.

### Independent direct composite resolution on Pi 4

The [HDMI benchmark](../../c_src/milkdrop_renderer/README.md#separate-composite-size-for-hdmi-benchmarks)
changes only the final direct viewport and KMS source crop. Feedback,
mesh, texture coordinates, texture size uniforms and blur inputs retain
their original sizes. The original path handles unsupported composites
and blends. No firmware default or automatic size selection changed.

The [29 paired trials](11_milkdrop_pi4_split_composite.csv) used live
audio, seed 1, 1080p120 HDMI, mask 1023 and alternating order. Each pair
used the previous predictor control's feedback size, mesh and cadence.
The candidate requested the next larger composite. Counts and averages
cover the last three two-second windows after one warm-up window.
Passing required 98% of target fps and at most 2% late flips. All controls
passed. Of 26 presets that used the larger viewport, 12 of 15 at 120 fps
and all 11 at 60 fps passed. Fickle Will, Absinthe and _Mig_304 - geiss
remix missed 120 fps. Three presets used the normal fallback. Peak
temperature was 74 °C with no silent PCM samples.

The [Gone Wrong sweep](11_milkdrop_pi4_split_gone_wrong.csv) compared
raising both sizes together against keeping feedback at 816×459 on a
48×36 mesh. Each run began at interval 1. The normal overload guard
could drop to interval 2. At 896×504 the split version held 120 fps
while raising both sizes triggered half refresh. At 960×540 and 1024×576
the split path missed the late-flip limit. These trials measure raster
size and presentation timing. They do not establish perceived sharpness.

A longer 896×504 split confirmation logged 3,608 presented frames over
15 settled two-second windows at 120.01 fps, with no late flips or
silent PCM samples. The final pass shaded 20.6% more pixels than 816×459.

### Automatic composite probing on Pi 4

The [29-preset comparison](11_milkdrop_pi4_auto_composite.csv) used one
temporary renderer with and without `--probe-composite`, on 1080p120 HDMI
with Performance, live audio, seed 1, mask 1023 and upward feedback
probing enabled. Pairs ran in alternating order. Stats were sampled every
two seconds. The final three windows used a stable feedback size, composite,
mesh and interval with no active composite trial. The observed trials
column lists sampled trial sizes and can miss a short-lived attempt.

All 29 pairs held their selected cadence and used the same mesh. Twelve
of 16 at 120 fps and ten of 13 at 60 fps retained a larger composite,
verified by the split frame count. Peak temperature was 74.5 °C with
no silent PCM samples. Star Forge and EVET selected smaller feedback
sizes with probing enabled and Bass With Flover selected a larger one.
Live load and music varied between runs. The settled measurements exclude
transient misses during selection and do not assess visible sharpness.

Gone Wrong tried 832×468, 896×504 and 960×540 over 816×459 feedback,
then held 896×504 at 120.03 fps with no late flips. Fickle Will,
Absinthe and _Mig_304 - geiss remix all returned to feedback resolution
after an unsuccessful composite trial.

Longer Gone Wrong runs used 15 settled two-second windows per profile,
both at 48×36 mesh. Performance held 896×504 over 816×459 at 119.94 fps
with two late flips in 3,606. Quality held 1600×900 over 1152×648 at
59.93 fps with five late flips in 1,803. Every settled frame used the
larger viewport and neither run reported silent PCM.

The Pi 4 firmware now defaults to both probes in Performance and
Quality. Pi 3 and Pi 5 defaults are unchanged. In a live HDMI comparison
the viewer reported no visible difference on Airhandler, Slime Slide,
Swirlie 2 or Gone Wrong. Each preset alternated between equal sizes and
a larger composite twice, with the same feedback and mesh throughout.
The temporary labeled renderer held about 120 fps on the first three
and stepped down to 60 fps on Gone Wrong before its first size change.
The markers were confined to the demo binary.

On the installed, validated Pi 4 build Gone Wrong settled at 816×459
feedback and 896×504 composite in Performance. Two consecutive ten-second
samples each recorded 1,200 split frames, 120 fps, zero late flips and
zero silent PCM samples.

### Feedback-first probes on Pi 4

The [paired results](11_milkdrop_pi4_feedback_probe.csv) compare the Pi 4
composite default with the optional feedback-first renderer on 1080p120
HDMI, Performance, live audio, mask 1023 and seed 1. Both variants used
the same temporary binary. Each pair alternated order. The last three
two-second windows had stable sizes and no mixed split frames. Fickle Will
and Absinthe were repeated in reverse order because the first comparisons
included a rollback in the final window. Observed trials are sampled
every two seconds and may omit brief attempts.

Feedback grew on 20 presets, stayed equal on seven and fell on two.
Eleven of the 16 full-rate presets gained feedback pixels. All 29
feedback trials met the 98% fps and 2% late-flip thresholds. The control
missed on Milkdrop Mashup Masters. Mean full-rate fps went from 119.85
to 119.44 and mean late percentage rose from 0.12% to 0.42%. Peak
temperature was 75 °C with no silent PCM samples. Four pairs selected
different base sizes under live load and one changed mesh. This trades
final composite pixels for feedback detail. The measurements do not
establish visible improvement.

Longer feedback-first checks used 15 settled two-second windows.
Swirlie 2 held 1440×810 over 1152×648 at 119.97 fps with one late flip
in 3,607. Gone Wrong initially held 832×468 at 118.2 fps in the short
test. The longer run rejected that size and returned to 816×459 at
120.01 fps with no late flips in 3,607. Keep the experiment opt-in.

A live HDMI comparison alternated the measured composite-first (A)
and feedback-first (B) sizes twice per preset at ten-second intervals,
keeping the animation and live audio running. The viewer found them
hard to distinguish and slightly preferred B on some presets. Swirlie 2
stayed near 120 fps in both modes. Slime Slide fell to about 103 fps
in both B segments. Bass With Flover averaged 117 and 119 fps in B.
Gone Wrong ran near 100 fps in both modes during the labeled demo.
The temporary renderer forced the comparison sizes and drew a marker,
so these timings do not measure normal adaptive playback.

### Pi 4 V3D traffic profile

The [29-preset profile](11_milkdrop_pi4_bw29.csv) used temporary
instrumented renderers on 1080p120 HDMI with live audio, seed 1, mask
1023, and fixed sizes and mesh from the composite control in the
feedback-first comparison. No silent PCM samples were reported in the
suite. The installed renderer released HDMI for each run. After 30
frames, a V3D global performance monitor counted 60 whole frames and
then 60 more with glFinish and counter reads at the boundary after
borders and before composite preparation, and after the composite.
Feedback includes warp, blur, overlays and any earlier motion vector
or flip work. It cannot isolate an individual texture. Global counters
can include other GPU work. The scanout display engine is outside this
measurement.

Read and write MB are decimal per frame. V3D 4.2 on kernel 6.18.65
reported matching AXI watches 0 and 1. Use only watch 0, counters 41
and 40 respectively, multiplied by 16 bytes per observed increment.
The [calibration](11_milkdrop_pi4_bwcal.csv) used 40 RGBA8 clears or
fullscreen textured copies per size with a finish per operation. Tile
write counter 82 times 16 exactly matches the RGBA8 payload. AXI writes
also include command traffic. Shader copies at 1024² sustained 4.59–4.62
GB/s of counted traffic, a workload reference rather than a bus limit.
A separate blit test did not register on these counters. Treat all
bandwidth figures as estimates for monitored V3D work.

Observed GB/s uses elapsed wall time, including waits. Projected GB/s
multiplies measured bytes per frame by the requested cadence. The stage
barriers change scheduling, can force additional tile stores and can
trigger half refresh. Do not infer playback fps from those timings.
Stage sums were within 10% of whole-frame traffic on 25 of 29 presets.
Live content also varies across windows. The TMU wait index is 100
times QPU cycles waiting exclusively for texture units (17) divided
by active plus stalled fragment cycles (15 + 34). This is a diagnostic
ratio, not a percentage of frame time. Counts are raw 60-frame totals.
Counters 24/25 track texture accesses/misses, 53/54 TMU active/stalled
cycles, 38/39 AXI write/read stalls and 84 tile reads.

Gone Wrong at 816×459 with a 896×504 composite used 15.05 MB per
whole frame and 11.05 MB in feedback (7.40 read and 3.66 written).
At 120 fps that projects to 1.81 GB/s total and 1.33 GB/s in feedback.
In a [size sweep](11_milkdrop_pi4_bwsweep.csv) with the composite
fixed, whole-frame traffic rose from 12.47 MB at 704×396 to 17.56 MB
at 896×504. The sweep boundary was immediately after the warp draw.

In [separate stage measurements](11_milkdrop_pi4_bwstages.csv) extra
barriers isolated work through warp, blur update, overlays and final
composite. On Gone Wrong the first group accounted for 82% of active
fragment cycles in both runs. Its feedback TMU wait index was 0.68%
in the suite, near the median of 0.50%. Fractal Descent reached 23.09%
and warrants a separate texture locality experiment. These measurements
do not demonstrate global memory saturation. For Gone Wrong, profile
warp shader instruction and sampling cost before reducing texture precision.

### Pi 4 combined shader and mesh experiment

Tested six independent changes together on the Pi 4 at 1080p120
with the Performance profile. The mask in the trial data uses these bits.

| Bit | Experimental change |
| --- | --- |
| 1 | Reuse repeated blur and noise texture reads in straight-line code |
| 2 | Replace guarded multiply branches with selects and simplify a constant mix |
| 4 | Precompute selected time products on the CPU |
| 8 | Precompute four- and twelve-texel offsets on the CPU |
| 16 | Pack two mesh vertices' input coordinates using FP32 NEON |
| 32 | Use a mediump temporary for the final color write |

These are experiment masks, independent of the renderer feedback options.
Zero is the existing optimized renderer. The [fixed-size pairs](11_milkdrop_pi4_combo.csv)
use the prior composite benchmark's sizes, meshes and requested rates,
alternating run order. The [Gone Wrong removal trials](11_milkdrop_pi4_combo_ablation.csv)
drop one bit at a time. The [offset-only repeat](11_milkdrop_pi4_combo_offsets.csv)
uses the guarded implementation on all four matching presets.
The two active columns report V3D active fragment cycles per frame,
first for whole frames and then for work through the warp draw in a
separate window. TMU columns report texture access counts per frame.
Each counter window covers 60 frames. Instrumentation can trigger
half-rate playback, so these runs measure work and exclude timing claims.

Gone Wrong's repeated texture reads already cost the same with the
explicit reuse removed. Only removing bit 8 lost the 299,310-cycle
saving through warp. With bit 8 alone the count fell from 5,058,339
to 4,759,029, with identical TMU counts. Active cycles per whole frame
fell 4.89% on Gone Wrong, 1.92% on Altar to a Shadow Eminence, 1.73%
on Fractal Descent and 0.48% on Fickle Will. Live audio changes between
runs, so small differences need caution.

The [pixel comparisons](11_milkdrop_pi4_combo_pixels.csv) use frame
hashes of RGBA readbacks on the Pi with fixed time, test audio and
random seeds. At 480×270 the full bundle matched all ten frames on
26 of 29 presets. On Strange Attractor, Rose 4 and Grainery, repeated
controls agreed and bit 2 alone reproduced every mismatch in the bundle.
Drop that rewrite. The remaining experiments besides bit 8 did not
establish a clear benefit on Gone Wrong. Pi 4 firmware enables only the offset change from this experiment
via `MILKDROP_TEXEL_OFFSETS` in both profiles. The measurements above
cover Performance. Pi 3 and Pi 5 leave this option disabled.

On the separate [live HDMI runs](11_milkdrop_pi4_combo_hdmi.csv),
both builds used the normal display path without counter barriers or
pixel readbacks. Each row summarizes the last three two-second windows
at one settled size. The p95 column is the worst window's p95 flip time.
The automatic tests used the installed Performance flags, composite
probing, and the standard three starting sizes. Gone Wrong selected
832×468 feedback instead of 816×459 with the same 896×504 composite.
Both delivered 120 fps with zero late flips in those windows. The
other three presets kept their prior sizes and held their targets.
Fickle Will had 0.28% late flips with offsets and zero in the control.

Holding the composite at 896×504 and the mesh at 48×36, two runs in
reversed order at 832×468 improved from 114.2 and 113.3 fps to 120.0
and 119.6 fps. At 848×477 the offset build reached only 114.3 fps.
Keep the cadence guard. A single fixed size would lose frames here.
The higher accepted size adds 3.96% more pixels for the waveform and
its history. Gone Wrong draws a custom wave into feedback and its
warp shader transports and fades prior frames. The change preserves
the preset's own noise, blur and decay rules. Perceived line clarity
and fade quality still need viewing on HDMI.

The isolated offset implementation matched 240 of 240 frame hashes
at each of 816×459 and 832×468 on Gone Wrong. Each comparison uses
the control at the same size. The three other matching presets each
matched 60 of 60 at 816×459. These are deterministic offscreen checks,
separate from live HDMI. The median change in full-frame active cycles
across all 29 presets with the six experiments combined was zero.

### Pi 4 custom waveform anti-aliasing

The optional GLES3 `MILKDROP_LINE_AA` build expands custom waveform
lines into connected strips and computes fractional edge coverage in
the fragment shader before the next frame reads feedback. All boards
use the original projectM lines in both firmware profiles.
Both Pi 4 test builds included precomputed texel offsets.

[HDMI measurements](11_milkdrop_pi4_line_aa_hdmi.csv) used the Pi 4,
1080p120 Performance, live audio and temporary binaries. Gone Wrong
selected 832×468 feedback with a 896×504 composite in both automatic
runs. Each delivered 119.97 fps with no late flips across three settled
two-second windows. Fixed tests reused the earlier composite suite's
sizes and meshes for the twelve presets with custom lines. Each row
summarizes the last two two-second windows. All twelve AA runs delivered
at least 98% of their requested rate with at most 2% late flips. Eleven
controls passed. Milkdrop Mashup Masters missed on the control. Different
live audio and short windows limit performance comparisons.

[Offscreen comparisons](11_milkdrop_pi4_line_aa_pixels.csv) use RGBA
frame hashes at 832×468 with the same test audio, frame times and seeds
on both paths. Gone Wrong ran for 120 frames and the other presets
for ten each. The captured frame at 120 shows smoother curves but
also a brighter, broader blue trail in parts of Gone Wrong. Mean blue
rose from 102.33 to 108.20 on that frame. The shader leaves the preset's
decay equation intact, but the change in coverage propagates through
feedback. In three live HDMI A/B cycles on Gone Wrong, the viewer
preferred the anti-aliased curves and trails. The on-screen labels
reduced both paths to about 100 fps during that comparison.
A repeat HDMI comparison on Gone Wrong confirmed that the extra brightness
was distracting, so Pi 4 firmware now leaves anti-aliasing off.

All 170 frames across the 17 presets without custom lines matched.
Each of the 12 line presets changed at least once. The instrumented
build reported 17 successful line shader initializations. Host EGL
tests also covered thin stroke continuity and forced shader rejection.
