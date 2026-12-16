-- balatro-dualscreen -- performance layer for entry-level GPUs.
--
-- Tuned against the Retroid Pocket Duo Lite (Adreno 610, 4 GB RAM, two 60 Hz
-- panels: 1920x1080 top, 1280x960 bottom), where the original Thor-tuned
-- pipeline could not hold 60 fps. Everything here is a WRAPPER around a
-- vanilla global or an engine call, per the project rule; nothing reproduces
-- game code. Every feature has a settings toggle (Options > Settings > Dual
-- Screen) and an "off" path that is exactly the previous behaviour.
--
-- What lives here:
--
--   * Fast background. background.fs (and splash.fs) quantise the screen into
--     blocks of length(love_ScreenSize)/700 pixels -- ~3.15 px at 1080p --
--     and compute ONE colour per block. Rendering that at full resolution
--     runs the whole 5-iteration swirl for every pixel of every block, ~10x
--     the work that is visible. We render the sprite into a canvas whose
--     pixels ARE the blocks and upscale it with nearest filtering. Same
--     shader, same uniforms, same transform; ~1/10 the fragment cost, on both
--     screens.
--
--   * Top-screen render scale. G.CANVAS is rebuilt with a lower dpiscale, so
--     the game draws fewer pixels with the exact same unit-space coordinates,
--     and vanilla's CRT pass upscales it to the backbuffer for free.
--
--   * Lite background shader. In Lite mode with Fast background OFF, a
--     3-iteration build of the swirl (compiled from the game's own file at
--     load, by substitution -- the shader source never enters this repo).
--     Not used when Fast background is on: at 1/10 the pixels the two extra
--     iterations cost almost nothing, and they are most of the look.
--
--   * GC pacing. Vanilla stops the collector and steps it for a fixed 0.3 ms
--     per frame (nuGC, misc_functions.lua:645, called from game.lua:2450),
--     with a full stop-the-world collect at 300 MB as the safety net. On a
--     slower core the fixed budget cannot keep up, the heap climbs, and the
--     safety net eventually fires as a hitch of a few hundred ms. We hand the
--     collector the frame's measured slack instead, so it keeps pace in the
--     idle part of each 16.6 ms frame and the safety net never trips.
--
--   * Frame pacing. With vsync on a 60 Hz panel, a sleep-based cap of exactly
--     60 fights the vsync clock: love.timer.sleep overshoots by a millisecond
--     or so, and a frame that overshoots past the vblank repeats -- a
--     periodic judder. Capping a little above the refresh rate lets vsync be
--     the clock, which it is anyway.

local perf = {}

local settings = require("dualscreen.settings")

perf.bg_full = nil   -- the game's own background shader
perf.bg_lite = nil   -- our reduced-iteration build of it, or nil

--------------------------------------------------------------------------
-- Frame cost, for GC pacing.
--------------------------------------------------------------------------

local frame_start = 0
perf.last_cost = 0        -- seconds of CPU work in the last update+draw

-- Rolling half-second window, published to perf.stats for the counter and
-- used by the pacing heuristic. Plain numbers only: nothing here allocates
-- per frame.
local win = {
    t0 = 0, last = 0, n = 0, sum = 0, max = 0, drops = 0,
    cost = 0, present = 0, present_n = 0, gc = 0, pushes = 0,
    update = 0, draw = 0, lower = 0, readback = 0, tick = 0, counter = 0,
}
perf.stats = {
    fps = 0, avg_ms = 0, max_ms = 0, drops = 0, cpu_ms = 0,
    present_ms = 0, gc_ms = 0, panel_sent = 0, heap_mb = 0,
    update_ms = 0, draw_ms = 0, lower_ms = 0, readback_ms = 0,
    mod_ms = 0, counter_ms = 0, other_ms = 0, wait_ms = 0,
}

--- Accumulate time for one phase of the frame (update / draw / lower /
--- readback), for the counter's breakdown line.
function perf.add_time(phase, dt)
    win[phase] = (win[phase] or 0) + dt
end
perf.vsync_paced = nil    -- nil until measured

local DROP_S = 1.5 / 60   -- a frame longer than this showed twice on a 60 Hz panel

local function publish(now)
    local span = now - win.t0
    local st = perf.stats
    if win.n > 0 and span > 0 then
        st.fps     = win.n / span
        st.avg_ms  = win.sum / win.n * 1000
        st.max_ms  = win.max * 1000
        st.drops   = win.drops / span
        st.cpu_ms  = win.cost / win.n * 1000
        st.gc_ms   = win.gc / win.n * 1000
        st.panel_sent = win.pushes / span
        st.update_ms   = win.update / win.n * 1000
        st.draw_ms     = win.draw / win.n * 1000
        st.lower_ms    = win.lower / win.n * 1000
        st.readback_ms = win.readback / win.n * 1000
        -- The mod's own per-frame work: all of love.update except vanilla's.
        st.mod_ms      = math.max(0, (win.tick - win.update) / win.n * 1000)
        st.counter_ms  = win.counter / win.n * 1000
        st.wait_ms     = (win.wait or 0) / win.n * 1000
        -- Whatever the lines above do not cover (driver stalls, clear, LEDs).
        st.other_ms    = math.max(0, st.cpu_ms - st.update_ms - st.mod_ms
                                     - st.draw_ms - st.lower_ms - st.readback_ms)
    end
    st.present_ms = win.present_n > 0 and (win.present / win.present_n * 1000) or 0
    st.heap_mb = collectgarbage("count") / 1024
    -- Is the swap the clock? With vsync working, a frame that finished early
    -- waits inside present(); a loop that never waits there and still runs
    -- past the panel rate is not being held by vsync at all.
    if win.present_n > 10 then
        if st.present_ms > 1.0 then
            perf.vsync_paced = true
        elseif st.fps > 62 then
            perf.vsync_paced = false
        end
    end
    win.t0, win.n, win.sum, win.max, win.drops = now, 0, 0, 0, 0
    win.cost, win.present, win.present_n, win.gc, win.pushes = 0, 0, 0, 0, 0
    win.update, win.draw, win.lower, win.readback = 0, 0, 0, 0
    win.tick, win.counter, win.wait = 0, 0, 0
end

function perf.frame_begin()
    local now = love.timer.getTime()
    if win.last > 0 then
        local dt = now - win.last
        win.n = win.n + 1
        win.sum = win.sum + dt
        if dt > win.max then win.max = dt end
        if dt > DROP_S then win.drops = win.drops + 1 end
    else
        win.t0 = now
    end
    win.last = now
    frame_start = now
    if now - win.t0 >= 0.5 then publish(now) end
end

perf.hint_live = false
local hint_bridge = nil

function perf.frame_end()
    if frame_start > 0 then
        perf.last_cost = love.timer.getTime() - frame_start
        win.cost = win.cost + perf.last_cost
        -- Tell Android how long this frame's work took against a 60 fps
        -- target (or the cap, if uncapped), so the CPU is clocked to make it.
        hint_bridge = hint_bridge or require("dualscreen.bridge")
        local cap = (G and G.FPS_CAP) or 60
        if cap > 66 and cap < 1000 then cap = cap else cap = 60 end
        perf.hint_live = hint_bridge.perf_hint(perf.last_cost, 1 / cap)
    end
end

function perf.note_panel_push()
    win.pushes = win.pushes + 1
end

--------------------------------------------------------------------------
-- GC pacing (wraps vanilla nuGC).
--------------------------------------------------------------------------

local GC_MIN     = 3e-4     -- vanilla's own budget; never go below it
local GC_MAX     = 2.5e-3   -- normal ceiling
local GC_HOT     = 4e-3     -- heap is running away: catch up harder
local SOFT_MB    = 160
local HOT_MB     = 220      -- well under vanilla's 300 MB full-collect net
local MARGIN     = 3e-3     -- leave this much of the frame untouched

function perf.gc_budget(base)
    base = math.max(base or GC_MIN, GC_MIN)
    local cap = (G and G.FPS_CAP and G.FPS_CAP > 0) and G.FPS_CAP or 60
    if cap > 60 then cap = 60 end   -- budget against a 60 fps frame
    local slack = 1 / cap - perf.last_cost - MARGIN
    local budget = slack * 0.5
    if budget < base then budget = base end
    if budget > GC_MAX then budget = GC_MAX end
    local mb = collectgarbage("count") / 1024
    if mb > HOT_MB then
        budget = GC_HOT
    elseif mb > SOFT_MB and budget < 1.5e-3 then
        budget = 1.5e-3
    end
    return budget
end

--------------------------------------------------------------------------
-- Frame pacing.
--------------------------------------------------------------------------

local refresh_rate = nil

local function display_refresh()
    if refresh_rate == nil then
        refresh_rate = 0
        if love.window and love.window.getMode then
            local ok, _, _, flags = pcall(love.window.getMode)
            if ok and type(flags) == "table" and tonumber(flags.refreshrate) then
                refresh_rate = tonumber(flags.refreshrate)
            end
        end
    end
    return refresh_rate
end

--- The value for G.FPS_CAP (vanilla's love.run sleeps to it, main.lua:81).
function perf.fps_cap()
    local vsync = 0
    if love.window and love.window.getVSync then
        local ok, v = pcall(love.window.getVSync)
        if ok then vsync = v or 0 end
    end
    local rr = display_refresh()
    if settings.fps60() then
        -- vsync on a ~60 Hz panel already locks 60; the cap only has to keep
        -- the loop from free-running if present() ever returns early. That
        -- assumption is CHECKED (perf.vsync_paced, from how long present()
        -- blocks): if the swap turns out not to wait, the loop would render
        -- ~66 fps into a 60 Hz panel and drop a frame every ~10 -- a steady
        -- judder -- so fall back to the plain 60 cap.
        if vsync ~= 0 and rr > 0 and rr <= 61 and perf.vsync_paced ~= false then
            return 66
        end
        return 60
    end
    return 120
end

--------------------------------------------------------------------------
-- Fast background.
--------------------------------------------------------------------------

-- Shaders that quantise to length(love_ScreenSize)/700-pixel blocks.
local BLOCK_SHADERS = { background = true, splash = true }
local BLOCK_FAC = 700

-- One low-res canvas per render target, weakly keyed so a recreated
-- G.CANVAS or panel canvas lets the old entry go.
local small_cache = setmetatable({}, { __mode = "k" })
local in_fast = false

local function small_for(target, f, soft)
    local e = small_cache[target]
    local tw, th = target:getDimensions()
    local dpi = target:getDPIScale() / f
    if e and e.tw == tw and e.th == th and math.abs(e.dpi - dpi) < 1e-4 then
        if e.soft ~= soft then
            e.c:setFilter(soft and "linear" or "nearest", "nearest")
            e.soft = soft
        end
        return e.c, e
    end
    if e and e.c then e.c:release() end
    local ok, c = pcall(love.graphics.newCanvas, tw, th, { dpiscale = dpi })
    if not ok or not c then
        small_cache[target] = nil
        return nil
    end
    -- Whole-number steps keep the shader's crisp square blocks. Medium's
    -- 1.5x would make nearest-neighbour blocks alternate between one and two
    -- pixels wide, which reads as shimmer while the swirl moves; a soft
    -- upscale hides it.
    c:setFilter(soft and "linear" or "nearest", "nearest")
    e = { c = c, tw = tw, th = th, dpi = dpi, t = -1, soft = soft }
    small_cache[target] = e
    return c, e
end

local function fast_bg_eligible(sprite)
    if sprite ~= (G and G.SPLASH_BACK) then return false end
    if not settings.fast_bg() then return false end
    if not sprite.states or not sprite.states.visible then return false end
    local steps = sprite.draw_steps
    if not steps or #steps ~= 1 then return false end
    return BLOCK_SHADERS[steps[1].shader] and true or false
end

local function install_fast_bg()
    if not Sprite or not Sprite.draw then return end
    local orig_draw = Sprite.draw
    function Sprite:draw(...)
        if in_fast or not fast_bg_eligible(self) then
            return orig_draw(self, ...)
        end
        local target = love.graphics.getCanvas()
        if not target then
            return orig_draw(self, ...)
        end
        local pw, ph = target:getPixelDimensions()
        -- f = the shader's block size in target pixels. Below ~1.5 there is
        -- nothing to save (the 0.75x panel is ~1.7; skip it there).
        -- Background quality (settings.bg_params): k divides the resolution
        -- further -- the swirl's blocks get k times chunkier -- and the
        -- half-rate modes re-render it at most ~30 times a second, reusing
        -- the last picture in between (it is a slow drift; at 30 fps it
        -- still moves smoothly). k > 1 also takes the 75% lower panel, which
        -- the block-size test alone leaves on the full-cost shader.
        local k, half_rate = settings.bg_params()
        local f = math.sqrt(pw * pw + ph * ph) / BLOCK_FAC * k
        if f < 1.5 then
            return orig_draw(self, ...)
        end
        local small, entry = small_for(target, f, k ~= math.floor(k))
        if not small then
            return orig_draw(self, ...)
        end
        local now = love.timer.getTime()
        if half_rate and entry and now - entry.t < 0.030 and entry.t >= 0 then
            love.graphics.push()
            love.graphics.origin()
            local prev_shader = love.graphics.getShader()
            love.graphics.setShader()
            love.graphics.setColor(1, 1, 1, 1)
            love.graphics.draw(small, 0, 0)
            love.graphics.setShader(prev_shader)
            love.graphics.pop()
            return
        end
        if entry then entry.t = now end

        -- Same unit dimensions as the target, so the transform stack the
        -- caller built (translate_container, the panel's zoom) applies
        -- unchanged; only the pixel density differs. Inside, the shader sees
        -- love_ScreenSize = target/f, so its block size comes out at ~1 px.
        in_fast = true
        love.graphics.setCanvas(small)
        love.graphics.clear(0, 0, 0, 1)
        local ok, err = pcall(orig_draw, self, ...)
        love.graphics.setCanvas(target)
        in_fast = false

        love.graphics.push()
        love.graphics.origin()
        local prev_shader = love.graphics.getShader()
        love.graphics.setShader()
        love.graphics.setColor(1, 1, 1, 1)
        love.graphics.draw(small, 0, 0)
        love.graphics.setShader(prev_shader)
        love.graphics.pop()

        if not ok then
            DS.log("fast background failed, falling back: " .. tostring(err))
            G.SETTINGS.dualscreen_fast_bg = false
        end
    end
    DS.log("perf: fast background installed")
end

--------------------------------------------------------------------------
-- Lite background shader.
--------------------------------------------------------------------------

local function install_shader_variants()
    local orig_new = love.graphics.newShader
    love.graphics.newShader = function(code, ...)
        local sh = orig_new(code, ...)
        if type(code) == "string" and code:match("resources/shaders/background%.fs$") then
            local ok, err = pcall(function()
                local src = love.filesystem.read(code)
                if not src then return end
                -- The paint loop's iteration count. If upstream ever changes
                -- the loop, the pattern misses and there is simply no lite
                -- variant -- never a broken one.
                local lite, n = src:gsub("(for%s*%(%s*int%s+i%s*=%s*0%s*;%s*i%s*<%s*)5(%s*;)",
                                         "%13%2", 1)
                if n ~= 1 then return end
                perf.bg_full = sh
                perf.bg_lite = orig_new(lite)
            end)
            if not ok then DS.log("perf: lite shader build failed: " .. tostring(err)) end
            DS.log("perf: lite background shader " .. (perf.bg_lite and "built" or "unavailable"))
        elseif type(code) == "string" and code:match("resources/shaders/CRT%.fs$") then
            -- Lite CRT: the bloom kernel (only live when Graphics > Bloom is
            -- on) is a 7x7 = 49-sample loop per pixel at 1920x1080. 3x3 =
            -- 9 samples, renormalised so the glow has the same strength:
            -- the 7x7 weights sum to 79.33 over a divisor of 9; the 3x3
            -- weights sum to 14, so divide by 14 * 9 / 79.33 = 1.588.
            local ok, err = pcall(function()
                local src = love.filesystem.read(code)
                if not src then return end
                local lite, n1 = src:gsub("#define%s+BLOOM_AMT%s+3", "#define BLOOM_AMT 1", 1)
                local n2
                lite, n2 = lite:gsub("col%s*/=%s*float%(BLOOM_AMT%*BLOOM_AMT%);",
                                     "col /= 1.588235;", 1)
                if n1 ~= 1 or n2 ~= 1 then return end
                perf.crt_full = sh
                perf.crt_lite = orig_new(lite)
            end)
            if not ok then DS.log("perf: lite CRT build failed: " .. tostring(err)) end
            -- "CRT off" for the main screen. The CRT pass is also where the
            -- game applies its contrast curve (even at CRT 0 it does
            -- (c - 0.55) * 1.14 + 0.5), so dropping the shader outright
            -- would wash the picture out. This is that curve alone: one
            -- texture read per pixel instead of the full effect.
            pcall(function()
                perf.crt_plain = orig_new([[
vec4 effect(vec4 color, Image tex, vec2 tc, vec2 pc)
{
    vec3 c = Texel(tex, tc).rgb;
    return vec4((c - vec3(0.55)) * 1.14 + vec3(0.5), 1.0);
}
]])
            end)
            -- LIGHT CRT: the look of resources/shaders/CRT.fs at a fraction of
            -- the cost. Kept: the barrel bulge, the soft black edge, the
            -- scanlines, the darkening/contrast curve. Dropped: chromatic
            -- aberration (2 extra reads), noise (invisible at 0.1%), glitch
            -- branches (never on), the 49-read bloom, and the per-pixel
            -- horizontal phosphor mask (6 trig calls -> 1). One texture read
            -- and one cosine per pixel.
            pcall(function()
                perf.crt_light = orig_new([[
#ifdef GL_FRAGMENT_PRECISION_HIGH
#define HP highp
#else
#define HP mediump
#endif
extern HP vec2 distortion_fac;
extern HP vec2 scale_fac;
extern HP float feather_fac;
extern HP float crt_intensity;
extern HP float scanlines;
vec4 effect(vec4 color, Image tex, vec2 tc_in, vec2 pc)
{
    HP vec2 tc = tc_in * 2.0 - vec2(1.0);
    tc *= scale_fac;
    tc += (tc.yx * tc.yx) * tc * (distortion_fac - 1.0);
    HP float mask = (1.0 - smoothstep(1.0 - feather_fac, 1.0, abs(tc.x) - 0.01))
                  * (1.0 - smoothstep(1.0 - feather_fac, 1.0, abs(tc.y) - 0.01));
    tc = (tc + vec2(1.0)) * 0.5;
    vec3 c = Texel(tex, tc).rgb;
    float amt = max(0.0, crt_intensity / 0.048);
    vec3 rgb = c * (1.0 - crt_intensity);
    float scan = clamp(-0.3 + 2.0 * cos(tc.y * scanlines) - 0.4, -1.0, 2.0);
    rgb += c * scan * crt_intensity;
    rgb -= vec3(0.55);
    rgb *= 1.14 + amt * 0.012;
    rgb += vec3(0.5);
    return vec4(rgb, 1.0) * mask;
}
]])
            end)
            DS.log("perf: CRT variants lite=" .. tostring(perf.crt_lite ~= nil)
                   .. " light=" .. tostring(perf.crt_light ~= nil)
                   .. " plain=" .. tostring(perf.crt_plain ~= nil))
        end
        return sh
    end
end

local function reconcile_shader()
    if not perf.bg_full or not perf.bg_lite or not G or not G.SHADERS then return end
    local cur = G.SHADERS.background
    -- Only ever swap between our two; anything else installed there is
    -- someone else's and is left alone.
    if cur ~= perf.bg_full and cur ~= perf.bg_lite then return end
    local want = (settings.lite() and not settings.fast_bg()) and perf.bg_lite or perf.bg_full
    if cur ~= want then G.SHADERS.background = want end
end

--------------------------------------------------------------------------
-- Top-screen render scale.
--------------------------------------------------------------------------

local our_canvas, our_scale = nil, 1.0

local function reconcile_top_scale()
    if not G or not G.CANVAS or not G.WINDOWTRANS then return end
    local want = settings.top_scale()
    -- If vanilla rebuilt G.CANVAS (love.resize, main.lua:386) it is native
    -- again, whatever we last did.
    local applied = (G.CANVAS == our_canvas) and our_scale or 1.0
    if math.abs(applied - want) < 1e-3 then return end

    local w = G.WINDOWTRANS.real_window_w
    local h = G.WINDOWTRANS.real_window_h
    if not w or not h or w <= 0 or h <= 0 then return end
    local cs = G.CANV_SCALE or 1
    local opts = { type = "2d", readable = true }
    if want < 0.999 then
        opts.dpiscale = love.graphics.getDPIScale() * want
    end
    local ok, c = pcall(love.graphics.newCanvas, w * cs, h * cs, opts)
    if not ok or not c then
        DS.log("perf: top canvas rebuild failed: " .. tostring(c))
        return
    end
    c:setFilter("linear", "linear")
    local old = G.CANVAS
    G.CANVAS = c
    our_canvas, our_scale = c, want
    if old and old.release then old:release() end
    local pw, ph = c:getPixelDimensions()
    DS.log(("perf: top canvas %dx%d (scale %.2f)"):format(pw, ph, want))
end

--------------------------------------------------------------------------

--------------------------------------------------------------------------
-- FPS counter (Options > Settings > Dual Screen > Show FPS counter).
--
-- Drawn last, straight onto the top screen's backbuffer after the CRT pass,
-- so it is never curved, scanlined or scaled by the render-scale option. The
-- text is rebuilt twice a second, not per frame.
--------------------------------------------------------------------------

local counter_font, counter_text, counter_at = nil, nil, -1
local panel_shown, panel_blit = nil, nil

local sysstat = require("dualscreen.sysstat")
perf.sysstat = sysstat

local function pct(v) return v and ("%.0f%%"):format(v) or "n/a" end

local function build_counter_text()
    local st = perf.stats
    local pacing = perf.vsync_paced == true and "vsync"
                   or (perf.vsync_paced == false and "timer" or "?")
    local lines = {
        ("%d FPS   %.1f ms   worst %.1f ms"):format(st.fps + 0.5, st.avg_ms, st.max_ms),
        ("dropped %.0f/s   cpu %.1f ms   gc %.2f ms"):format(st.drops, st.cpu_ms, st.gc_ms),
        ("update %.1f  mod %.1f  top %.1f  lower %.1f  readback %.1f  other %.1f ms")
            :format(st.update_ms, st.mod_ms, st.draw_ms, st.lower_ms,
                    st.readback_ms, st.other_ms),
        ("pacing %s (present %.1f ms, screen wait %.1f ms)   cpu boost %s   lua jit %s")
            :format(pacing, st.present_ms, st.wait_ms, perf.hint_live and "on" or "off",
                    perf.jit_state()),
    }
    if DS and DS.companion_present then
        local shown = panel_shown and ("%d"):format(panel_shown) or "?"
        local blit = panel_blit and ("%.1f ms"):format(panel_blit) or "?"
        lines[#lines + 1] = ("lower: sent %.0f/s  shown %s/s  blit %s")
                            :format(st.panel_sent, shown, blit)
    end
    -- CPU / GPU usage (sysstat.lua).
    lines[#lines + 1] = ("CPU: game thread %s   app %s   max clock %s")
        :format(pct(sysstat.cpu_thread), pct(sysstat.cpu_app),
                sysstat.max_mhz and ("%.0f MHz"):format(sysstat.max_mhz) or "n/a")
    local gpu
    if sysstat.gpu_ms then
        gpu = ("GPU: %.1f ms/frame   busy %s"):format(sysstat.gpu_ms, pct(sysstat.gpu_pct))
    else
        gpu = "GPU: " .. (sysstat.gpu_available() and "measuring..." or "timer n/a")
    end
    if sysstat.kgsl_pct then gpu = gpu .. ("   driver %d%%"):format(sysstat.kgsl_pct) end
    lines[#lines + 1] = gpu
    lines[#lines + 1] = ("Lua heap %.0f MB   counter %.1f ms"):format(st.heap_mb, st.counter_ms)
    return table.concat(lines, "\n")
end

local draw_overlay_inner
function perf.draw_overlay()
    if not settings.fps_counter() then return end
    local t = love.timer.getTime()
    draw_overlay_inner()
    win.counter = win.counter + (love.timer.getTime() - t)
end

draw_overlay_inner = function()
    local now = love.timer.getTime()
    if not counter_text or now - counter_at >= 0.5 then
        counter_at = now
        if DS and DS.companion_present then
            local ok, a, b = pcall(function()
                return require("dualscreen.bridge").panel_stats()
            end)
            if ok then panel_shown, panel_blit = a, b end
        end
        pcall(sysstat.sample, now)
        pcall(sysstat.publish_gpu)
        counter_text = build_counter_text()
    end
    if not counter_font then
        local ok, f = pcall(love.graphics.newFont, 14)
        if not ok then return end
        counter_font = f
    end
    love.graphics.push("all")
    love.graphics.origin()
    love.graphics.setCanvas()
    love.graphics.setShader()
    love.graphics.setFont(counter_font)
    local _, lines = counter_font:getWrap(counter_text, 10000)
    local w = 0
    for _, l in ipairs(lines) do
        local lw = counter_font:getWidth(l)
        if lw > w then w = lw end
    end
    local h = #lines * counter_font:getHeight()
    local pad = 4
    local x = love.graphics.getWidth() - w - pad * 3
    local y = pad
    love.graphics.setColor(0, 0, 0, 0.65)
    love.graphics.rectangle("fill", x - pad, y - pad, w + pad * 2, h + pad * 2, 3, 3)
    local fps = perf.stats.fps
    if fps >= 57 then
        love.graphics.setColor(0.6, 1, 0.6, 1)
    elseif fps >= 45 then
        love.graphics.setColor(1, 0.9, 0.4, 1)
    else
        love.graphics.setColor(1, 0.5, 0.5, 1)
    end
    love.graphics.print(counter_text, x, y)
    love.graphics.pop()
end

--------------------------------------------------------------------------
-- Shader warm-up.
--
-- Mobile GL drivers (Adreno included) often finish compiling a program only
-- at its FIRST DRAW, not at link time. Balatro loads every shader at start-up
-- but most are first drawn mid-game -- the first foil, holo, polychrome or
-- negative card, the first dissolve -- and that first draw stalls the frame
-- while the driver compiles: a one-off hitch exactly when something flashy
-- happens. Drawing one pixel with each shader during the first frames moves
-- that cost to loading, where nobody sees it.
--------------------------------------------------------------------------

local prewarmed = false

function perf.prewarm_shaders()
    if prewarmed or not G or not G.SHADERS then return end
    prewarmed = true
    local ok, c = pcall(love.graphics.newCanvas, 4, 4, { dpiscale = 1 })
    if not ok or not c then return end
    love.graphics.push("all")
    love.graphics.origin()
    love.graphics.setCanvas(c)
    local n = 0
    for _, sh in pairs(G.SHADERS) do
        if pcall(love.graphics.setShader, sh) then
            pcall(love.graphics.rectangle, "fill", 0, 0, 2, 2)
            n = n + 1
        end
    end
    for _, sh in ipairs({ perf.bg_lite, perf.crt_lite, perf.crt_full, perf.crt_plain, perf.crt_light }) do
        if sh then
            pcall(love.graphics.setShader, sh)
            pcall(love.graphics.rectangle, "fill", 0, 0, 2, 2)
        end
    end
    love.graphics.pop()
    c:release()
    DS.log("perf: warmed " .. n .. " shaders")
end

--------------------------------------------------------------------------
-- Text size (Options > Settings > Dual Screen > Text size).
--
-- Every piece of Balatro text -- UI labels (engine/ui.lua:143), DynaText
-- (engine/text.lua:115), card descriptions -- is sized by the language's
-- font table's FONTSCALE (game.lua:969-977). Scaling that one number enlarges
-- all of it, and because UI boxes are laid out FROM their text, the menus
-- grow to fit rather than text spilling out of them.
--
-- Applied when the game sets its language -- at start-up, and on a language
-- change -- not live: a box laid out at one size and drawn at another would
-- overflow until rebuilt, and the HUD is only rebuilt with a new run.
--------------------------------------------------------------------------

function perf.apply_text_scale()
    if not G or type(G.FONTS) ~= "table" then return end
    local m = settings.text_scale()
    for _, f in ipairs(G.FONTS) do
        if type(f) == "table" and type(f.FONTSCALE) == "number" then
            f._ds_base = f._ds_base or f.FONTSCALE
            f.FONTSCALE = f._ds_base * m
        end
    end
    if m ~= 1 then DS.log(("perf: text scale %.2f"):format(m)) end
end

--------------------------------------------------------------------------
-- LuaJIT's compiler.
--
-- love-android switches the JIT OFF on every ARM device (jitsetup.lua, in the
-- engine: "Actually just turn the whole thing off for arm(64)"), so all of
-- Balatro's game logic and UI code runs in LuaJIT's interpreter. On the
-- Thor's Snapdragon 8 Gen 2 that went unnoticed; on a Snapdragon 665 class
-- CPU it is most of the frame -- the counter showed ~36 ms of CPU per frame
-- on the title screen alone. The reason given upstream is LuaJIT issue #285:
-- on arm64, compiled code must live within a short branch range of the VM,
-- and when that address range fills, compilation fails (slowly). That is a
-- real risk, so this is a toggle (Options > Settings > Dual Screen > Lua
-- JIT compiler), ON by default because the measured win is large, and the
-- counter shows its state.
--------------------------------------------------------------------------

local jit_applied = nil

function perf.jit_state()
    if type(jit) ~= "table" or not jit.status then return "n/a" end
    local ok, on = pcall(jit.status)
    return (ok and on) and "on" or "off"
end

local function reconcile_jit()
    if type(jit) ~= "table" or not jit.on then return end
    local want = settings.lua_jit()
    if want == jit_applied then return end
    jit_applied = want
    if want then
        -- Generous limits: the game's UI code is large and branchy.
        pcall(jit.opt.start, "maxtrace=4000", "maxrecord=16000",
              "maxmcode=32768", "sizemcode=256")
        jit.on()
    else
        jit.off()
        pcall(jit.flush)
    end
    DS.log("perf: lua jit " .. perf.jit_state())
end

local function reconcile_crt_shader()
    if not perf.crt_full or not perf.crt_lite or not G or not G.SHADERS then return end
    local cur = G.SHADERS.CRT
    if cur ~= perf.crt_full and cur ~= perf.crt_lite then return end
    local want = settings.lite() and perf.crt_lite or perf.crt_full
    if cur ~= want then G.SHADERS.CRT = want end
end

--- Main-screen CRT switch. Game:draw sends the CRT uniforms and then sets the
--- shader for its final full-screen draw onto the BACKBUFFER (canvas nil);
--- when the toggle is off that one setShader is swapped for the plain
--- contrast pass. The lower panel's CRT draws into its own canvas, so it is
--- never caught by this.
--- Feed the light CRT shader the same numbers the game feeds its own.
--- `c` is the game's crt setting already pre-scaled by 0.3, as Game:draw and
--- render.apply_crt both do; `lines` is the scanline frequency.
function perf.send_light_crt(c, lines)
    local sh = perf.crt_light
    if not sh then return nil end
    pcall(sh.send, sh, "distortion_fac", { 1.0 + 0.07 * c / 100, 1.0 + 0.1 * c / 100 })
    pcall(sh.send, sh, "scale_fac", { 1.0 - 0.008 * c / 100, 1.0 - 0.008 * c / 100 })
    pcall(sh.send, sh, "feather_fac", 0.01)
    pcall(sh.send, sh, "crt_intensity", 0.16 * c / 100)
    pcall(sh.send, sh, "scanlines", lines)
    return sh
end

--- Deferred backbuffer clear (see love.draw in init.lua).
local clear_pending = false
function perf.request_clear() clear_pending = true end
--- `now`: clear immediately (true) or only drop the request (false).
function perf.flush_clear(now)
    if not clear_pending then return end
    clear_pending = false
    if now then
        local t = love.timer.getTime()
        love.graphics.clear(0, 0, 0, 1)
        win.wait = (win.wait or 0) + (love.timer.getTime() - t)
    end
end

local function install_main_crt_switch()
    local orig_set = love.graphics.setShader
    love.graphics.setShader = function(sh, ...)
        -- The first backbuffer draw of the frame: Game:draw's final pass.
        if clear_pending and love.graphics.getCanvas() == nil then
            perf.flush_clear(true)
        end
        if sh ~= nil and (sh == perf.crt_full or sh == perf.crt_lite
                or (G and G.SHADERS and sh == G.SHADERS.CRT))
           and love.graphics.getCanvas() == nil then
            if not settings.crt_main() and perf.crt_plain then
                return orig_set(perf.crt_plain)
            end
            if settings.crt_light() and perf.crt_light then
                -- Game:draw calls setShader while G.SETTINGS.GRAPHICS.crt is
                -- still its 0.3-scaled value (game.lua:2939-2953).
                local c = (G.SETTINGS and G.SETTINGS.GRAPHICS and G.SETTINGS.GRAPHICS.crt) or 0
                local lines = G.CANVAS and (G.CANVAS:getPixelHeight() * 0.75 / (G.CANV_SCALE or 1)) or 810
                local light = perf.send_light_crt(c, lines)
                if light then return orig_set(light) end
            end
        end
        return orig_set(sh, ...)
    end
end

function perf.reconcile()
    pcall(reconcile_crt_shader)
    pcall(reconcile_jit)
    pcall(reconcile_top_scale)
    pcall(reconcile_shader)
end

function perf.install()
    if Game and Game.set_language then
        local orig_set_language = Game.set_language
        function Game:set_language(...)
            local r = orig_set_language(self, ...)
            pcall(perf.apply_text_scale)
            return r
        end
    end

    pcall(install_shader_variants)
    pcall(install_main_crt_switch)
    pcall(install_fast_bg)

    -- Time the swap: how long present() waits tells whether vsync is what
    -- paces the loop (see perf.fps_cap and the counter).
    if love.graphics and love.graphics.present then
        local orig_present = love.graphics.present
        love.graphics.present = function(...)
            local t = love.timer.getTime()
            orig_present(...)
            win.present = win.present + (love.timer.getTime() - t)
            win.present_n = win.present_n + 1
        end
    end

    if type(nuGC) == "function" then
        local orig_nuGC = nuGC
        function nuGC(time_budget, memory_ceiling, disable_otherwise)
            local t = love.timer.getTime()
            local r = orig_nuGC(perf.gc_budget(time_budget), memory_ceiling,
                                disable_otherwise)
            win.gc = win.gc + (love.timer.getTime() - t)
            return r
        end
        DS.log("perf: wrapped nuGC")
    end

    -- Vsync on. LOVE defaults to it; make sure, since the pacing above
    -- relies on the swap being the clock.
    if love.window and love.window.getVSync and love.window.setVSync then
        pcall(function()
            if love.window.getVSync() == 0 then love.window.setVSync(1) end
        end)
    end
end

return perf
