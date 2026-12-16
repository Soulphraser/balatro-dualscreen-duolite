-- balatro-dualscreen-thor -- a "Dual Screen" tab in Options > Settings.
--
-- Replaces the double-tap-to-hide gesture ported from BanjoRecomp. Double-tap
-- worked, but on a panel you rest your hands on it fires by accident, and
-- accidentally losing the hand mid-round is a bad failure. A settings toggle is
-- deliberate, discoverable, and gives later options somewhere to live.
--
-- WRAP, DON'T REPLACE. create_UIBox_settings and G.UIDEF.settings_tab are both
-- globals: the wrapper calls through and appends, so any tab LocalThunk adds
-- later still appears.
--
-- The flag lives in G.SETTINGS so Balatro's own save_settings persists it --
-- no separate settings file, and it survives a restart for free.

local settings = {}

local DEFAULT = true

function settings.enabled()
    if not G or not G.SETTINGS then return DEFAULT end
    if G.SETTINGS.dualscreen_enabled == nil then
        G.SETTINGS.dualscreen_enabled = DEFAULT
    end
    -- Everything defaults ON (decided for the 1.0 release): a fresh install
    -- should show the mod at its best, and every toggle is one tap from off.
    -- Seeds only fill in nil, so nobody's saved choices are overwritten by
    -- an update -- only genuinely new installs (and new settings) see these.
    if G.SETTINGS.dualscreen_hand_score == nil then
        G.SETTINGS.dualscreen_hand_score = true
    end
    if G.SETTINGS.dualscreen_consumables == nil then
        G.SETTINGS.dualscreen_consumables = true
    end
    if G.SETTINGS.dualscreen_larger_jokers == nil then
        G.SETTINGS.dualscreen_larger_jokers = true
    end
    -- Panel CRT defaults OFF. It is a second full-screen post pass plus a
    -- second canvas, on the panel that is already the expensive one (it is
    -- rendered, read back and blitted every frame). On an entry-level GPU
    -- such as the Adreno 610 it is the single most expensive optional effect.
    if G.SETTINGS.dualscreen_crt == nil then
        G.SETTINGS.dualscreen_crt = false
    end
    -- Performance options. See perf.lua for what each one does and why.
    if G.SETTINGS.dualscreen_lite == nil then
        G.SETTINGS.dualscreen_lite = true
    end
    if G.SETTINGS.dualscreen_crt_main == nil then
        G.SETTINGS.dualscreen_crt_main = true
    end
    if G.SETTINGS.dualscreen_async_copy == nil then
        G.SETTINGS.dualscreen_async_copy = true
    end
    if G.SETTINGS.dualscreen_fast_bg == nil then
        G.SETTINGS.dualscreen_fast_bg = true
    end
    -- Resolution lists grew from 3 steps to 8; the old indices are carried
    -- over into new keys so a saved choice keeps meaning the same percentage.
    if G.SETTINGS.dualscreen_bottom_res2 == nil then
        local old = G.SETTINGS.dualscreen_bottom_res
        G.SETTINGS.dualscreen_bottom_res2 = ({ 1, 5, 8 })[old or 2] or 5
    end
    if G.SETTINGS.dualscreen_top_res2 == nil then
        local old = G.SETTINGS.dualscreen_top_res
        G.SETTINGS.dualscreen_top_res2 = ({ 1, 3, 5 })[old or 1] or 1
    end
    if G.SETTINGS.dualscreen_bottom_res == nil then
        G.SETTINGS.dualscreen_bottom_res = 2      -- 75%
    end
    if G.SETTINGS.dualscreen_top_res == nil then
        G.SETTINGS.dualscreen_top_res = 1         -- 100%
    end
    if G.SETTINGS.dualscreen_text_scale == nil then
        G.SETTINGS.dualscreen_text_scale = 1      -- 100%
    end
    if G.SETTINGS.dualscreen_lua_jit == nil then
        G.SETTINGS.dualscreen_lua_jit = true
    end
    if G.SETTINGS.dualscreen_fps_counter == nil then
        G.SETTINGS.dualscreen_fps_counter = false
    end
    -- The list gained "Medium" between Full and Half; a saved index from the
    -- 5-step list is carried into the new key so it keeps its meaning.
    if G.SETTINGS.dualscreen_bg_quality2 == nil and G.SETTINGS.dualscreen_bg_quality ~= nil then
        G.SETTINGS.dualscreen_bg_quality2 =
            ({ 1, 2, 4, 5, 6 })[G.SETTINGS.dualscreen_bg_quality] or 2
    end
    if G.SETTINGS.dualscreen_bg_quality == nil then
        -- Carry an older "Fast background: off" over as "Original".
        G.SETTINGS.dualscreen_bg_quality = (G.SETTINGS.dualscreen_fast_bg == false) and 1 or 2
    end
    if G.SETTINGS.dualscreen_crt_style == nil then
        G.SETTINGS.dualscreen_crt_style = 2       -- Light
    end
    if G.SETTINGS.dualscreen_panel_hz == nil then
        G.SETTINGS.dualscreen_panel_hz = 1        -- 60 Hz
    end
    if G.SETTINGS.dualscreen_rgb_leds == nil then
        G.SETTINGS.dualscreen_rgb_leds = true
    end
    -- Default TRUE: this is a battery-powered handheld, and 60 fps halves
    -- CPU/GPU work (measured ~119 fps free-running in a run). The 120 fps
    -- crowd is one tap away.
    if G.SETTINGS.dualscreen_fps60 == nil then
        G.SETTINGS.dualscreen_fps60 = true
    end
    return G.SETTINGS.dualscreen_enabled and true or false
end

--- Is the hand score meant to be on screen 2? Only meaningful when the whole
--- dual-screen mode is on, so it is gated on that rather than checked twice.
function settings.hand_score()
    return settings.enabled()
       and G.SETTINGS and G.SETTINGS.dualscreen_hand_score and true or false
end

--- Likewise for the consumables row.
function settings.consumables()
    return settings.enabled()
       and G.SETTINGS and G.SETTINGS.dualscreen_consumables and true or false
end

--- Grow the joker row to the full width of the top screen. Independent of
--- where the consumables live -- the row size and the consumables' screen are
--- two separate choices, and layout.reconcile combines them.
function settings.larger_jokers()
    return settings.enabled()
       and G.SETTINGS and G.SETTINGS.dualscreen_larger_jokers and true or false
end

--- Apply the top screen's CRT effect to the panel as well. Lite mode
--- overrides it: the panel CRT is a whole extra full-screen pass.
--- Lower-panel CRT. Lite mode used to force this off silently, which made
--- the toggle look broken; it is the user's explicit choice, so it wins.
function settings.crt2()
    return settings.enabled()
       and G.SETTINGS and G.SETTINGS.dualscreen_crt and true or false
end

--- Main-screen CRT (perf.lua swaps the final pass for a plain one when off).
function settings.crt_main()
    return not (G and G.SETTINGS and G.SETTINGS.dualscreen_crt_main == false)
end

-- Option tables for the cycles. Index is what G.SETTINGS stores, so a value
-- persisted by one build stays meaningful to the next.
-- Both screens share one list. Every step is a multiple of 5%, which keeps
-- the lower panel's width (1280 * scale) a multiple of 64 pixels -- the row
-- size Adreno needs for its asynchronous readback (asyncread.lua).
settings.BOTTOM_RES = { 1.0, 0.9, 0.85, 0.8, 0.75, 0.7, 0.6, 0.5 }
settings.BOTTOM_RES_LABELS = { "100%", "90%", "85%", "80%", "75%", "70%", "60%", "50%" }
settings.TOP_RES = settings.BOTTOM_RES
settings.TOP_RES_LABELS = settings.BOTTOM_RES_LABELS
settings.TEXT_SCALE = { 1.0, 1.1, 1.2, 1.3 }
settings.TEXT_SCALE_LABELS = { "100%", "110%", "120%", "130%" }
settings.PANEL_HZ = { 60, 30 }
settings.PANEL_HZ_LABELS = { "60 Hz", "30 Hz" }

local function pick(tbl, idx, default)
    return tbl[tonumber(idx) or 0] or default
end

--- Performance ("Lite") mode: panel CRT off, cheaper background shader,
--- no LED frame sampling. Independent of the master toggle, like the FPS
--- cap: it is about the device, not about the second screen.
function settings.lite()
    return not (G and G.SETTINGS and G.SETTINGS.dualscreen_lite == false)
end

--- Copy the lower panel off the GPU asynchronously (asyncread.lua).
function settings.async_copy()
    return not (G and G.SETTINGS and G.SETTINGS.dualscreen_async_copy == false)
end

--- Background quality. 1 = Original (vanilla shader at full resolution),
--- 2 = Full (rendered at its own block size -- looks identical, much cheaper),
--- 3/4/5 = progressively lower resolution / half-rate animation.
--- { resolution divisor, animate at 30 fps }
settings.BG_QUALITY = {
    { 1, false }, { 1, false }, { 1.5, false }, { 2, false }, { 2, true }, { 4, true },
}
settings.BG_QUALITY_LABELS = { "Original", "Full", "Medium", "Half", "Half, 30fps", "Low, 30fps" }

local function bg_q()
    local q = G and G.SETTINGS and G.SETTINGS.dualscreen_bg_quality2
    if type(q) ~= "number" or not settings.BG_QUALITY[q] then
        return (G and G.SETTINGS and G.SETTINGS.dualscreen_fast_bg == false) and 1 or 2
    end
    return q
end

--- Render the swirl background at its own block resolution and upscale it.
function settings.fast_bg()
    return bg_q() ~= 1
end

--- Extra background resolution divisor and half-rate flag.
function settings.bg_params()
    local p = settings.BG_QUALITY[bg_q()]
    return p[1], p[2]
end

--- CRT look: 1 = the game's own shader, 2 = the light one (perf.lua).
settings.CRT_STYLE_LABELS = { "Original", "Light" }
function settings.crt_light()
    return not (G and G.SETTINGS and G.SETTINGS.dualscreen_crt_style == 1)
end

--- Internal render scale of the lower panel (1.0 = native panel pixels).
function settings.bottom_scale()
    return pick(settings.BOTTOM_RES,
                G and G.SETTINGS and G.SETTINGS.dualscreen_bottom_res2, 0.75)
end

--- Internal render scale of the top screen's game canvas.
function settings.top_scale()
    return pick(settings.TOP_RES,
                G and G.SETTINGS and G.SETTINGS.dualscreen_top_res2, 1.0)
end

--- Multiplier on every font's size. Read when the game sets its language,
--- i.e. at start-up -- see perf.apply_text_scale for why not live.
function settings.text_scale()
    return pick(settings.TEXT_SCALE,
                G and G.SETTINGS and G.SETTINGS.dualscreen_text_scale, 1.0)
end

--- Run Lua through LuaJIT's compiler (love-android disables it on ARM).
function settings.lua_jit()
    return not (G and G.SETTINGS and G.SETTINGS.dualscreen_lua_jit == false)
end

--- Draw the performance counter in the top screen's corner.
function settings.fps_counter()
    return G and G.SETTINGS and G.SETTINGS.dualscreen_fps_counter and true or false
end

--- How often the lower panel is refreshed.
function settings.panel_hz()
    return pick(settings.PANEL_HZ,
                G and G.SETTINGS and G.SETTINGS.dualscreen_panel_hz, 60)
end

--- Cap the game at 60 fps (off = 120). Independent of the master toggle:
--- like the LEDs, it is about the device, not the second screen.
function settings.fps60()
    return not (G.SETTINGS and G.SETTINGS.dualscreen_fps60 == false)
end

--- Drive the joystick RGB LEDs from the game background. DELIBERATELY not
--- gated on enabled(): the LEDs have nothing to do with the second screen and
--- the feature is useful either way.
---
--- Also gated on the hardware actually being there. The sampler does a
--- synchronous GPU readback of the whole frame ten times a second; on a
--- device with no LED service (anything but the Thor) that stall bought
--- nothing and showed up as a periodic dropped frame.
function settings.rgb_leds()
    if not settings.leds_present() then return false end
    return G.SETTINGS and G.SETTINGS.dualscreen_rgb_leds and true or false
end

local leds_present = nil
function settings.leds_present()
    if leds_present == nil then
        local ok, res = pcall(function()
            return require("dualscreen.bridge").leds_available()
        end)
        leds_present = (ok and res) and true or false
    end
    return leds_present
end

--- Called by the toggle. Persists immediately so the choice survives a crash
--- as well as a clean exit.
-- The master toggle's last-seen value, so on_change can tell a master
-- transition apart from a sub-toggle change. Seeded on install.
local last_master = nil

--- Rebuild the Dual Screen tab's contents in place, exactly as
--- G.FUNCS.change_tab does when a tab button is pressed
--- (button_callbacks.lua:1299): replace the tab_contents object with a fresh
--- box built from the definition, and recalculate.
---
--- Run through an E_MANAGER event rather than inline: the toggle that
--- triggered this lives INSIDE the box being replaced, and its click handler
--- has not finished executing yet -- vanilla only ever runs this pattern from
--- tab buttons, which live outside the contents.
local function queue_tab_rebuild()
    if not G or not G.E_MANAGER or not G.OVERLAY_MENU then return end
    G.E_MANAGER:add_event(Event({
        trigger = "immediate",
        blockable = false,
        func = function()
            local ok = pcall(function()
                if not G.OVERLAY_MENU then return end
                local tc = G.OVERLAY_MENU:get_UIE_by_ID("tab_contents")
                if not tc or not tc.config or not tc.config.object then return end
                tc.config.object:remove()
                tc.config.object = UIBox{
                    definition = G.UIDEF.settings_tab("DualScreen"),
                    config = { offset = { x = 0, y = 0 }, parent = tc, type = "cm" },
                }
                tc.UIBox:recalculate()
            end)
            if not ok then DS.log("settings: tab rebuild failed") end
            return true
        end,
    }))
end

function settings.on_change()
    -- Master transitions carry the sub-toggles with them: turning the second
    -- screen OFF stashes their values and clears them (so everything reads
    -- off, honestly); turning it back ON restores what the player had. The
    -- stash lives in G.SETTINGS, so it survives restarts via the game's own
    -- settings save.
    local master = G.SETTINGS.dualscreen_enabled and true or false
    if last_master ~= nil and master ~= last_master then
        if not master then
            G.SETTINGS.dualscreen_stash = {
                score  = G.SETTINGS.dualscreen_hand_score and true or false,
                cons   = G.SETTINGS.dualscreen_consumables and true or false,
                jokers = G.SETTINGS.dualscreen_larger_jokers and true or false,
                crt    = G.SETTINGS.dualscreen_crt and true or false,
            }
            G.SETTINGS.dualscreen_hand_score    = false
            G.SETTINGS.dualscreen_consumables   = false
            G.SETTINGS.dualscreen_larger_jokers = false
            G.SETTINGS.dualscreen_crt           = false
        else
            local st = G.SETTINGS.dualscreen_stash
            if st then
                G.SETTINGS.dualscreen_hand_score    = st.score and true or false
                G.SETTINGS.dualscreen_consumables   = st.cons and true or false
                G.SETTINGS.dualscreen_larger_jokers = st.jokers and true or false
                G.SETTINGS.dualscreen_crt           = st.crt and true or false
            end
            G.SETTINGS.dualscreen_stash = nil
        end
        -- The tab shows the sub-toggles only while the master is on, so its
        -- contents have to be rebuilt for the change to be visible.
        queue_tab_rebuild()
    end
    last_master = master

    -- Persist through the game's own save. (This call was once dropped in a
    -- rewrite and all three toggles silently stopped saving -- it stays.)
    DS.log("settings: enabled=" .. tostring(settings.enabled())
           .. " score=" .. tostring(settings.hand_score())
           .. " cons=" .. tostring(settings.consumables())
           .. " jokers=" .. tostring(settings.larger_jokers())
           .. " crt2=" .. tostring(settings.crt2())
           .. " rgb=" .. tostring(settings.rgb_leds())
           .. " lite=" .. tostring(settings.lite())
           .. " fastbg=" .. tostring(settings.fast_bg())
           .. " bottom=" .. tostring(settings.bottom_scale())
           .. " top=" .. tostring(settings.top_scale())
           .. " panelhz=" .. tostring(settings.panel_hz()))
    if G and G.save_settings then
        pcall(G.save_settings, G)
    end

    -- Nothing else to do. The hand score and the top-screen layout are
    -- converged by per-tick reconcilers (hud.reconcile, layout.reconcile),
    -- so every toggle applies on the next frame -- including mid-run.
end


-- The badge IMAGE is cached for the session; the Sprite wrapping it is not
-- (see the tab builder). false = tried and failed, so a missing file costs
-- one attempt rather than one per tab open.
local kofi_image = nil

local UI_K = 1   -- widget scale for the tab being built (see settings_tab)

function settings.kofi_badge()
    if kofi_image == nil then
        local ok, img = pcall(love.graphics.newImage,
                              "dualscreen/support_me_on_kofi_dark.png")
        kofi_image = (ok and img) or false
    end
    if not kofi_image then return nil end
    local ok, sprite = pcall(function()
        local w = 3.0 * UI_K
        local h = w * kofi_image:getHeight() / kofi_image:getWidth()
        return Sprite(0, 0, w, h, {
            image = kofi_image,
            px = kofi_image:getWidth(),
            py = kofi_image:getHeight(),
        }, { x = 0, y = 0 })
    end)
    if not ok then
        DS.log("kofi badge sprite failed: " .. tostring(sprite))
        return nil
    end
    return sprite
end

--- A create_option_cycle with arrows sized for fingers.
---
--- Vanilla's < > arrows are 0.6*scale tiles wide (UI_definitions.lua,
--- create_option_cycle) -- about 22x36 px on a 1280x960 4.2" panel, a few
--- millimetres. Same definition, bigger targets: the two arrow columns get a
--- wider and taller minimum and a larger glyph. Behaviour is untouched; the
--- arrows still fire vanilla's option_cycle.
local function big_cycle(args)
    if UI_K ~= 1 then
        args.w = (args.w or 3.2) * UI_K
        -- The cycle's value text sits inside its pill and shrank to
        -- unreadable at the full factor; it gets a little of it back.
        args.scale = (args.scale or 0.62) * math.min(1, UI_K * 1.35)
    end
    local t = create_option_cycle(args)
    local function walk(n)
        if type(n) ~= "table" then return end
        local c = n.config
        if c and c.button == "option_cycle" then
            c.minw = 1.0 * UI_K
            c.minh = 0.75 * UI_K
            for _, ch in ipairs(n.nodes or {}) do
                if ch.config and ch.config.ref_value then
                    ch.config.scale = (ch.config.scale or 0.4) * 1.5
                end
            end
        end
        for _, ch in ipairs(n.nodes or {}) do walk(ch) end
    end
    walk(t)
    return t
end

function settings.install()
    if type(create_tabs) ~= "function"
       or not G or not G.UIDEF or type(G.UIDEF.settings_tab) ~= "function" then
        DS.log("settings: hooks unavailable, tab not installed")
        return
    end

    -- Seed the flag so the toggle has something to bind to.
    settings.enabled()
    last_master = G.SETTINGS.dualscreen_enabled and true or false

    -- Append our tab by wrapping create_tabs rather than create_UIBox_settings.
    -- The settings box builds its list inline and passes it straight to
    -- create_tabs, so intercepting there means we never reproduce LocalThunk's
    -- list -- any tab added upstream still appears, in its original order,
    -- with ours after it.
    --
    -- A settings tab list is identified by its entries pointing at
    -- G.UIDEF.settings_tab. That is our own wrapper by this point, which is
    -- exactly what makes the comparison work: create_UIBox_settings reads the
    -- field at call time.
    -- The Ko-fi button's callback. pcall'd: openURL can be refused by the
    -- OS, and a settings button must never take the game down.
    G.FUNCS.dualscreen_cycle_bottom_res = function(args)
        G.SETTINGS.dualscreen_bottom_res2 = args.to_key
        settings.on_change()
    end
    G.FUNCS.dualscreen_cycle_top_res = function(args)
        G.SETTINGS.dualscreen_top_res2 = args.to_key
        settings.on_change()
    end
    G.FUNCS.dualscreen_cycle_text_scale = function(args)
        G.SETTINGS.dualscreen_text_scale = args.to_key
        settings.on_change()
    end
    G.FUNCS.dualscreen_cycle_bg_quality = function(args)
        G.SETTINGS.dualscreen_bg_quality2 = args.to_key
        G.SETTINGS.dualscreen_fast_bg = args.to_key ~= 1
        settings.on_change()
    end
    G.FUNCS.dualscreen_cycle_crt_style = function(args)
        G.SETTINGS.dualscreen_crt_style = args.to_key
        settings.on_change()
    end
    G.FUNCS.dualscreen_cycle_panel_hz = function(args)
        G.SETTINGS.dualscreen_panel_hz = args.to_key
        settings.on_change()
    end

    G.FUNCS.dualscreen_kofi = function()
        pcall(love.system.openURL, "https://ko-fi.com/rosbean")
    end

    local orig_create_tabs = create_tabs
    function create_tabs(args)
        if args and type(args.tabs) == "table" then
            local is_settings, already = false, false
            for _, t in ipairs(args.tabs) do
                if t.tab_definition_function == G.UIDEF.settings_tab then
                    is_settings = true
                end
                if t.tab_definition_function_args == "DualScreen" then
                    already = true
                end
            end
            if is_settings and not already then
                args.tabs[#args.tabs + 1] = {
                    label = "Dual Screen",
                    tab_definition_function = G.UIDEF.settings_tab,
                    tab_definition_function_args = "DualScreen",
                }
            end
        end
        return orig_create_tabs(args)
    end

    local orig_settings_tab = G.UIDEF.settings_tab
    G.UIDEF.settings_tab = function(tab)
        if tab == "DualScreen" then
            -- IN A RUN this menu opens on the TOP screen, where nothing fits
            -- it to the display (the lower panel's overlay section does). At
            -- 120-130% text it ran off the top and bottom there. So inside a
            -- run, scale the tab's own widgets back by the text size and a
            -- little more; on the lower screen it keeps its big targets.
            local in_run = G.STAGE and G.STAGES and G.STAGE == G.STAGES.RUN
            UI_K = in_run and (0.82 / settings.text_scale()) or 1
            local function tog(args)
                if UI_K ~= 1 then
                    args.w = 3 * UI_K
                    args.h = 0.5 * UI_K
                    args.scale = UI_K
                    args.label_scale = 0.4 * UI_K
                end
                return create_toggle(args)
            end
            -- The sub-toggles appear only while the master is on: with the
            -- second screen disabled they are all forced off (and stashed for
            -- restore), and dead toggles would only mislead.
            local nodes = {
                tog({
                    label = "Use second screen",
                    ref_table = G.SETTINGS,
                    ref_value = "dualscreen_enabled",
                    callback = settings.on_change,
                }),
            }
            if G.SETTINGS.dualscreen_enabled then
                nodes[#nodes + 1] = tog({
                    label = "Hand score on second screen",
                    ref_table = G.SETTINGS,
                    ref_value = "dualscreen_hand_score",
                    callback = settings.on_change,
                })
                nodes[#nodes + 1] = tog({
                    label = "Consumables on second screen",
                    ref_table = G.SETTINGS,
                    ref_value = "dualscreen_consumables",
                    callback = settings.on_change,
                })
                nodes[#nodes + 1] = tog({
                    label = "Larger joker area",
                    ref_table = G.SETTINGS,
                    ref_value = "dualscreen_larger_jokers",
                    callback = settings.on_change,
                })
                nodes[#nodes + 1] = tog({
                    label = "CRT effect on lower screen",
                    ref_table = G.SETTINGS,
                    ref_value = "dualscreen_crt",
                    callback = settings.on_change,
                })
            end
            -- Independent of the master toggle: the LEDs are hardware on the
            -- device itself, not a second-screen feature. Visible always,
            -- never stashed.
            -- Only offered where the LED service exists.
            if settings.leds_present() then
                nodes[#nodes + 1] = tog({
                    label = "AYN Thor: Enable RGB effects.",
                    ref_table = G.SETTINGS,
                    ref_value = "dualscreen_rgb_leds",
                    callback = settings.on_change,
                })
            end
            nodes[#nodes + 1] = tog({
                label = "Limit to 60 FPS (saves battery)",
                ref_table = G.SETTINGS,
                ref_value = "dualscreen_fps60",
                callback = settings.on_change,
            })

            -- Performance column. Built separately and placed beside the
            -- toggles: one long column no longer fits the settings box.
            local perf = {
                { n = G.UIT.R, config = { align = "cm", padding = 0.05 }, nodes = {
                    { n = G.UIT.T, config = {
                        text = "Performance", scale = 0.4 * UI_K,
                        colour = G.C.UI.TEXT_LIGHT, shadow = true,
                    } },
                } },
                tog({
                    label = "Lite mode (low-end GPUs)",
                    ref_table = G.SETTINGS,
                    ref_value = "dualscreen_lite",
                    callback = settings.on_change,
                }),
                tog({
                    label = "Lua JIT compiler (faster)",
                    ref_table = G.SETTINGS,
                    ref_value = "dualscreen_lua_jit",
                    callback = settings.on_change,
                }),
                tog({
                    label = "Show FPS counter",
                    ref_table = G.SETTINGS,
                    ref_value = "dualscreen_fps_counter",
                    callback = settings.on_change,
                }),
                tog({
                    label = "CRT effect on main screen",
                    ref_table = G.SETTINGS,
                    ref_value = "dualscreen_crt_main",
                    callback = settings.on_change,
                }),
                tog({
                    label = "Fast lower-screen copy",
                    ref_table = G.SETTINGS,
                    ref_value = "dualscreen_async_copy",
                    callback = settings.on_change,
                }),
                big_cycle({
                    w = 3.2, scale = 0.62,
                    label = "CRT style (both screens)",
                    options = settings.CRT_STYLE_LABELS,
                    current_option = G.SETTINGS.dualscreen_crt_style or 2,
                    opt_callback = "dualscreen_cycle_crt_style",
                }),
                big_cycle({
                    w = 3.2, scale = 0.62,
                    label = "Lower screen resolution",
                    options = settings.BOTTOM_RES_LABELS,
                    current_option = G.SETTINGS.dualscreen_bottom_res2 or 5,
                    opt_callback = "dualscreen_cycle_bottom_res",
                }),
                big_cycle({
                    w = 3.2, scale = 0.62,
                    label = "Upper screen resolution",
                    options = settings.TOP_RES_LABELS,
                    current_option = G.SETTINGS.dualscreen_top_res2 or 1,
                    opt_callback = "dualscreen_cycle_top_res",
                }),
            }
            -- Text size and refresh live in the LEFT column: with all four
            -- cycles on the right, that column ran past the 4:3 panel at
            -- 130% text (the tab row and the Back button were clipped).
            for _, c in ipairs({
                big_cycle({
                    w = 3.2, scale = 0.62,
                    label = "Text size (applies on restart)",
                    options = settings.TEXT_SCALE_LABELS,
                    current_option = G.SETTINGS.dualscreen_text_scale or 1,
                    opt_callback = "dualscreen_cycle_text_scale",
                }),
                big_cycle({
                    w = 3.2, scale = 0.62,
                    label = "Background quality",
                    options = settings.BG_QUALITY_LABELS,
                    current_option = bg_q(),
                    opt_callback = "dualscreen_cycle_bg_quality",
                }),
                big_cycle({
                    w = 3.2, scale = 0.62,
                    label = "Lower screen refresh",
                    options = settings.PANEL_HZ_LABELS,
                    current_option = G.SETTINGS.dualscreen_panel_hz or 1,
                    opt_callback = "dualscreen_cycle_panel_hz",
                }),
            }) do nodes[#nodes + 1] = c end
            local toggles = nodes
            nodes = {
                { n = G.UIT.R, config = { align = "cm", padding = 0.05 }, nodes = {
                    { n = G.UIT.C, config = { align = "cm", padding = 0.05 },
                      nodes = toggles },
                    { n = G.UIT.C, config = { align = "cm", padding = 0.05 },
                      nodes = perf },
                } },
            }
            -- Credit and a Ko-fi link. The button goes through
            -- love.system.openURL, which Android routes to the default
            -- browser; G.FUNCS.dualscreen_kofi is defined in install().
            -- Credit and Ko-fi link on ONE row (text column left, badge
            -- right): stacked, they made the tab taller than the screen once
            -- the Text size option enlarged everything.
            local credit = {
                n = G.UIT.C, config = { align = "cm", padding = 0.02 },
                nodes = {
                    { n = G.UIT.R, config = { align = "cm" }, nodes = {
                        { n = G.UIT.T, config = {
                            text = "Balatro Dual Screen mod by Rosbean.",
                            scale = 0.3 * UI_K, colour = G.C.UI.TEXT_LIGHT, shadow = true,
                        } },
                    } },
                    { n = G.UIT.R, config = { align = "cm" }, nodes = {
                        { n = G.UIT.T, config = {
                            text = "Say thanks on Ko-Fi!",
                            scale = 0.3 * UI_K, colour = G.C.UI.TEXT_LIGHT, shadow = true,
                        } },
                    } },
                },
            }
            -- The real Ko-fi badge when its image is available (shipped at
            -- dualscreen/support_me_on_kofi_dark.png), a styled pill when not.
            -- A Sprite accepts any {image, px, py} table as its atlas, and a
            -- single-image "atlas" with cell (0,0) is just the image -- no
            -- game asset involved. Built fresh per tab open: removing the tab
            -- destroys the object node's Sprite with it.
            local badge = settings.kofi_badge()
            local button
            if badge then
                button = { n = G.UIT.C, config = {
                    align = "cm", padding = 0.03, r = 0.1,
                    colour = G.C.CLEAR,
                    button = "dualscreen_kofi",
                    hover = true,
                }, nodes = {
                    { n = G.UIT.O, config = { object = badge } },
                } }
            else
                button = { n = G.UIT.C, config = {
                    align = "cm", padding = 0.1, r = 0.1,
                    minw = 3.0, minh = 0.55,
                    -- The Ko-fi badge's near-black pill.
                    colour = { 0.09, 0.09, 0.11, 1 },
                    button = "dualscreen_kofi",
                    hover = true, shadow = true,
                }, nodes = {
                    { n = G.UIT.T, config = {
                        text = "Support me on Ko-fi",
                        scale = 0.35, colour = G.C.WHITE, shadow = true,
                    } },
                } }
            end
            nodes[#nodes + 1] = {
                n = G.UIT.R,
                config = { align = "cm", padding = 0.06 },
                nodes = { credit, { n = G.UIT.C, config = { minw = 0.3 } }, button },
            }
            return {
                n = G.UIT.ROOT,
                config = { align = "cm", padding = 0.05, colour = G.C.CLEAR },
                nodes = nodes,
            }
        end
        return orig_settings_tab(tab)
    end

    DS.log("settings: Dual Screen tab installed")
end

return settings
