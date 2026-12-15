# ADR 0003 — Performance on entry-level GPUs (Retroid Pocket Duo Lite)

**Status:** Accepted, needs on-device measurement
**Decides:** how the panel pipeline, the background shader, GC and pacing are tuned so
the game can hold 60 fps on an Adreno 610-class device
**Target:** Retroid Pocket Duo Lite — QCS6125 (Snapdragon 665 class), Adreno 610, 4 GB,
top panel 1920x1080 @ 60 Hz, bottom panel 1280x960 (4:3) @ 60 Hz, Android 15

## Context

ADR 0001 chose route (b), render the panel in LÖVE and push pixels, on the
strength of numbers measured on the AYN Thor (Adreno 740). Two of its assumptions do not
hold on an Adreno 610:

1. **The readback was taken in the same frame it was rendered.** `Canvas:newImageData()`
   is a synchronous `glReadPixels`. Issued right after `Game:draw`, it makes the CPU wait
   for the GPU to finish *everything queued so far*, top screen included. On the Thor that
   wait was ~1 ms because the GPU was idle almost at once. On a GPU that needs most of the
   frame to draw the top screen, it serialises CPU and GPU completely: frame time becomes
   CPU time + GPU time.
2. **Full-resolution everything.** The panel was rendered, read back, copied into a Java
   Bitmap and re-uploaded by HWUI at native size (1280x960 = 4.9 MB per frame, every
   frame at the 60 fps cap). The swirl background shader ran at full resolution on both
   screens, even though it only produces one colour per ~3x3 pixel block.

Smaller contributors: the LED sampler did a synchronous readback of the whole frame
10 times a second on devices with no LEDs; the overlay allocated new tables for every
screen-2 hit-hash entry, every draw context and every snapshot, every frame; vanilla's
fixed 0.3 ms GC slice falls behind on a slower core until its 300 MB full-collect safety
net fires as a visible hitch.

## Decisions

| Change | Where | Default |
|---|---|---|
| Pipelined readback: render slot A this frame, read back slot B rendered last frame | `init.lua` panel pipeline, `render.lua` slots | always |
| Lower-screen internal resolution 100 / 75 / 50 %; Java upscales with bilinear filtering | `render.lua`, `CompanionProbeView` | 75 % |
| Upper-screen internal resolution 100 / 85 / 75 % via `G.CANVAS` dpiscale | `perf.lua` | 100 % |
| Fast background: draw `background.fs`/`splash.fs` at their own block resolution, nearest-upscale | `perf.lua` | on |
| Lite mode: panel CRT forced off; 3-iteration swirl when Fast background is off; | `perf.lua`, `settings.lua` | on |
| Panel CRT default off | `settings.lua` | off |
| Panel refresh 60 / 30 Hz | `init.lua` | 60 Hz |
| LED sampling only where the vendor LED service exists | `led.lua` via `settings.rgb_leds()`, `dsbridge.leds_available` | auto |
| GC slice sized from measured frame slack (wraps `nuGC`) | `perf.lua` | always |
| FPS cap 66 when vsync is on and the panel is ≤ 61 Hz (vsync is the clock) | `perf.lua` | with 60 fps cap |
| Pooled HASH2 entries, draw context, snapshot, card rects, event list | `init.lua`, `render.lua`, `snapshot.lua`, `bridge.lua` | always |
| Coalesced frame blits on the UI thread (one pending, reused Runnable) | `BalatroActivity` | always |
| jmethodID cache in the native bridge | `dsbridge.c` | always |
| Companion window hides system bars, so a 4:3 panel's view is the whole panel | `CompanionPresentation` | always |

### Why not mediump in the swirl shader

`time` is `G.TIMERS.REAL_SHADER`, which grows without bound. At fp16 it loses sub-0.1
precision within minutes and the animation steps visibly. The shader source is the game's
and is not in this repo; changing precision would mean substituting into it at load time
for a gain smaller than the Fast background's ~10x cut in shaded pixels. Not done.

### Why Fast background is (near) exact

The shader computes `pixel_size = length(love_ScreenSize)/700` and floors screen coordinates
to it. Drawing the same sprite, with the same transform, into a canvas of the same *unit*
size but `dpiscale / pixel_size` makes `pixel_size` come out at ~1 px there, so every
pixel is one block. Upscaling with nearest filtering reproduces the blocks. The only
difference is where block edges fall (block size 3.147 px either way; phase differs).

## Verification done

Desktop LÖVE 11.5 with a stubbed `dsbridge` reporting a 1280x960 companion panel, running
the real game with the overlay: menu, run start, blind select, hand on the panel, a tap on
the panel selecting a card, a sweep of every resolution / Lite / CRT / refresh setting,
the settings tab rendered and its cycle callbacks fired. No overlay errors.

| Measured (desktop, same scripted run, hand on the panel) | before | after |
|---|---|---|
| Total Lua allocation per frame, game + overlay, GC stopped, 120 frames | 41.7 KB | 6.1 KB |
| Panel push size at defaults | 1280x960 (4.9 MB) | 960x720 (2.7 MB) |
| Fast background vs full-res swirl, 1920x1080, mean abs difference | — | 0.0008 (0..1) |

## What still needs a device

Frame times on the Adreno 610 itself. Run with `DS.PACING_DEBUG = true` (logs push
interval, game fps and Lua heap every 5 s) and compare 100 % vs 75 % lower resolution and
Fast background on vs off.
