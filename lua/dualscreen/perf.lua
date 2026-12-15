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

function perf.frame_begin()
    frame_start = love.timer.getTime()
end

function perf.frame_end()
    if frame_start > 0 then
        perf.last_cost = love.timer.getTime() - frame_start
    end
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
        -- the loop from free-running if present() ever returns early.
        if vsync ~= 0 and rr > 0 and rr <= 61 then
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

local function small_for(target, f)
    local e = small_cache[target]
    local tw, th = target:getDimensions()
    local dpi = target:getDPIScale() / f
    if e and e.tw == tw and e.th == th and math.abs(e.dpi - dpi) < 1e-4 then
        return e.c
    end
    if e and e.c then e.c:release() end
    local ok, c = pcall(love.graphics.newCanvas, tw, th, { dpiscale = dpi })
    if not ok or not c then
        small_cache[target] = nil
        return nil
    end
    c:setFilter("nearest", "nearest")
    small_cache[target] = { c = c, tw = tw, th = th, dpi = dpi }
    return c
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
        local f = math.sqrt(pw * pw + ph * ph) / BLOCK_FAC
        if f < 1.5 then
            return orig_draw(self, ...)
        end
        local small = small_for(target, f)
        if not small then
            return orig_draw(self, ...)
        end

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

function perf.reconcile()
    pcall(reconcile_top_scale)
    pcall(reconcile_shader)
end

function perf.install()
    pcall(install_shader_variants)
    pcall(install_fast_bg)

    if type(nuGC) == "function" then
        local orig_nuGC = nuGC
        function nuGC(time_budget, memory_ceiling, disable_otherwise)
            return orig_nuGC(perf.gc_budget(time_budget), memory_ceiling,
                             disable_otherwise)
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
