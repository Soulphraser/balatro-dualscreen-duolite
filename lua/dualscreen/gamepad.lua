-- balatro-dualscreen-thor -- controller navigation for the hand on screen 2.
--
-- WHY THIS EXISTS. Vanilla navigates the hand by focusing card nodes out of
-- G.DRAW_HASH. The hand is deliberately kept OUT of that hash, because
-- leaving it in made invisible cards touchable at their old screen-1
-- positions. So screen-1 focus navigation has nothing to land on and card
-- selection by controller stops working. Putting the cards back is not an
-- option -- that is the phantom-touch bug.
--
-- So this keeps its own cursor over the hand and feeds the SAME semantic
-- events the touch path uses. One handler for "select card 3", whichever
-- device asked.
--
-- THE DIVISION OF LABOUR, which is the part to get right:
--
--   left / right        ours    -- move the hand cursor
--   A                   ours    -- stage / unstage the focused card
--   X                   ours    -- play hand
--   Y                   ours    -- discard
--   up / down           VANILLA -- so the player can still reach screen-1 UI
--   B and everything    VANILLA -- back/cancel keeps its normal meaning
--
-- An earlier version gated on `G.CONTROLLER.focused.target == nil`, reasoning
-- that we should only act when the game's focus was idle. On hardware that is
-- never true -- something on screen 1 always holds focus -- so nothing was
-- ever consumed. Left/right did nothing and B fell through to vanilla's
-- deselect. Hence the explicit split above: we own the horizontal axis and the
-- action buttons, vanilla keeps the vertical axis and cancel.
--
-- INPUT ARRIVES BY MORE THAN ONE ROUTE. On this device the D-pad is delivered
-- as KEYBOARD arrow keys rather than gamepad buttons, and the analog stick as
-- axis events. All three routes are handled, because which one a given pad
-- uses is not knowable in advance.

local gamepad = {}

gamepad.cursor = 1

-- Does the hand cursor own horizontal navigation right now?
--
-- Since panel-drawn nodes became pressable, VANILLA focus
-- navigation genuinely works on jokers, consumables, pack cards -- and on the
-- hand cards themselves, which are in G.MOVEABLES and pass is_node_focusable
-- (`node.area == G.hand`, controller.lua:1090). Two navigation systems were
-- now live at once, and the result was two selections on screen: the
-- stick moved vanilla's focus onto a joker or a second hand card while this
-- module's cursor stayed lit on its own card.
--
-- So ownership is now explicit, one owner at a time:
--
--   engaged       this module owns left/right and A; vanilla's focus target
--                 is kept clear.
--   disengaged    vanilla owns everything; our cursor shows nothing.
--
-- HANDOVERS, all in sync_focus and the input hooks:
--   * vanilla focus MOVES to a non-hand node  -> disengage (the player
--     navigated up/away with the stick).
--   * vanilla focus LANDS on a hand card      -> adopt it: our cursor takes
--     its rank and vanilla's focus is cleared (the player came back down).
--   * the d-pad presses left/right            -> force re-engage. The d-pad
--     is the hand's home input and must never feel dead.
--
-- Change-detected, not presence-detected: something on screen 1 can hold a
-- stale focus target for long stretches (the cursor parked over a focusable),
-- and disengaging on mere existence made the hand cursor unusable.
gamepad.engaged = true

-- OFF for release. This gates the axis dump below, which logs ~2.5 lines a
-- second -- discovery instrumentation from working out this pad's stick
-- mapping, and the loudest thing in logcat by a distance.
--
-- Kept rather than deleted, because the next person with a different
-- controller will need exactly it. Set true, rebuild, and every axis, hat and
-- button is dumped as you move them.
gamepad.DEBUG = false

local function log(msg)
    if gamepad.DEBUG and DS and DS.log then DS.log("gamepad: " .. tostring(msg)) end
end

local function in_hand_context()
    return DS and DS.active
       and G and G.STAGE == G.STAGES.RUN
       and G.hand and G.hand.cards and #G.hand.cards > 0
       and not G.OVERLAY_MENU
       and not (G.SETTINGS and G.SETTINGS.paused)
end

function gamepad.clamp()
    local n = (G and G.hand and G.hand.cards) and #G.hand.cards or 0
    if n == 0 then
        gamepad.cursor = 1
        return
    end
    if gamepad.cursor < 1 then gamepad.cursor = n end
    if gamepad.cursor > n then gamepad.cursor = 1 end
end

--- The card the controller cursor is over, or nil.
function gamepad.focused_card()
    if not in_hand_context() then return nil end
    gamepad.clamp()
    return G.hand.cards[gamepad.cursor], gamepad.cursor
end

--- Move the cursor and drive the GAME'S OWN focus/hover, rather than drawing
--- an indicator of our own.
---
--- Card:hover (card.lua:4306) does all of it: juice_up for the flash, the
--- paper1 sound, focused_ui via G.UIDEF.card_focus_ui when states.focus.is is
--- set, and the tooltip via G.UIDEF.card_h_popup + Node.hover. Replicating any
--- of that by hand would drift from the game; asking the game to do it cannot.
local function set_focus(card, on)
    if not card then return end
    if card.states and card.states.focus then
        card.states.focus.is = on and true or false
    end
    if on then
        if card.hover then pcall(card.hover, card) end
    else
        if card.stop_hover then pcall(card.stop_hover, card) end
    end
end

local function move(delta)
    local prev = gamepad.focused_card()
    gamepad.cursor = gamepad.cursor + delta
    gamepad.clamp()
    local now = gamepad.focused_card()
    if prev ~= now then
        set_focus(prev, false)
        set_focus(now, true)
    end
    log("cursor -> " .. gamepad.cursor)
end

--- Take ownership: our cursor becomes the one selection on screen.
--- Clearing vanilla's focus target is what prevents the double indicator.
function gamepad.engage()
    gamepad.engaged = true
    local c = G and G.CONTROLLER
    local vt = c and c.focused and c.focused.target
    if vt and vt.states and vt.states.focus then
        vt.states.focus.is = false
    end
    if c and c.focused then c.focused.target = nil end
end

-- Vanilla's focus target as of the last tick, for change detection.
local last_vt = nil

--- Per-tick reconciler: negotiate ownership with vanilla's focus, then keep
--- exactly one visual selection alive.
function gamepad.sync_focus()
    local c = G and G.CONTROLLER
    local vt = c and c.focused and c.focused.target or nil

    if vt ~= last_vt then
        last_vt = vt
        if vt and in_hand_context() then
            if vt.area == G.hand then
                -- Vanilla navigated onto a hand card: adopt it. Our cursor
                -- takes over at that card and vanilla's focus is cleared, so
                -- the selection stays singular through the handover.
                for i, cd in ipairs(G.hand.cards) do
                    if cd == vt then gamepad.cursor = i break end
                end
                if vt.states and vt.states.focus then
                    vt.states.focus.is = false
                end
                c.focused.target = nil
                last_vt = nil
                gamepad.engaged = true
            else
                -- Vanilla's focus moved somewhere real -- the player
                -- navigated away from the hand. Stand down.
                gamepad.engaged = false
            end
        end
    end

    local using_pad = c and c.HID and c.HID.controller
    local card = (using_pad and gamepad.engaged) and gamepad.focused_card() or nil
    if card == gamepad._focused then
        return
    end
    set_focus(gamepad._focused, false)
    gamepad._focused = card
    set_focus(card, true)
end

--------------------------------------------------------------------------
-- HOLD A TO CARRY A CARD, left/right to move it.
--
-- Vanilla has no controller reordering at all -- it is a mouse/touch gesture
-- only -- but drag-to-reorder matters mechanically, because hand order decides
-- scoring. With the hand on screen 2 and the pad as the primary input, leaving
-- it out would make the pad strictly worse than the touchscreen.
--
-- HOW THE ORDER IS STORED. CardArea:align_cards assigns each card's T.x FROM
-- ITS ARRAY INDEX and then sorts by T.x (cardarea.lua:455 then :448), so the
-- array order is the hand order and swapping T.x alone achieves nothing -- the
-- next align overwrites it. That is why the TOUCH drag works differently: a
-- dragged card is skipped by that loop (`if not card.states.drag.is`), keeps
-- the x the finger gave it, and the sort picks up the new position. For a
-- discrete swap the array is the thing to change.
--
-- A is press-and-release rather than press-to-act, so one button can do both
-- jobs: release without having moved is a stage/unstage, release after moving
-- is the end of a carry.
--------------------------------------------------------------------------

local a_held = false
local a_moved = false

--- Swap the focused card with its neighbour and keep the cursor on it.
local function carry(delta)
    local cards = G and G.hand and G.hand.cards
    if not cards then return false end
    local i = gamepad.cursor
    local j = i + delta
    if j < 1 or j > #cards then return false end

    cards[i], cards[j] = cards[j], cards[i]
    gamepad.cursor = j
    if G.hand.align_cards then pcall(G.hand.align_cards, G.hand) end
    log(("carried card %d -> %d"):format(i, j))
    return true
end

local function act(name, arg)
    local events = require("dualscreen.events")
    log(name .. " at cursor " .. gamepad.cursor)
    events.dispatch({ name = name, arg = arg })
end

--- Shared handler. `code` is already normalised to one of
--- left / right / a / x / y. Returns true if consumed.
local function handle(code)
    if not in_hand_context() then
        return false
    end
    -- Disengaged: vanilla owns navigation and the press. Only X and Y stay
    -- ours -- play/discard are global actions, not selections.
    if not gamepad.engaged and (code == "left" or code == "right" or code == "a") then
        return false
    end
    gamepad.clamp()

    if code == "left" then
        if a_held then a_moved = carry(-1) or a_moved else move(-1) end
        return true
    elseif code == "right" then
        if a_held then a_moved = carry(1) or a_moved else move(1) end
        return true
    elseif code == "a" then
        -- Press only ARMS the carry. The stage/unstage happens on release, and
        -- only if the card was not moved -- see gamepad.released.
        a_held, a_moved = true, false
        return true
    elseif code == "x" then
        act("PLAY_HAND"); return true
    elseif code == "y" then
        act("DISCARD_HAND"); return true
    end
    return false
end

--- Hand to the rest of the UI, vertically.
---
--- While engaged, vanilla's focus target is deliberately empty (engage()
--- clears it, so only one selection shows). An up/down press then reaches
--- Controller:update_focus with no target, and vanilla measures "up" from
--- wherever G.CURSOR last was -- usually nowhere near the hand -- so up/down
--- from the hand jumped somewhere arbitrary or did nothing. Seed vanilla's
--- focus with the card our cursor is on and park the cursor there first; then
--- vanilla's own nearest-node search starts from the hand, as it does in the
--- single-screen game, and lands on Play / Discard / Sort or the jokers.
--- sync_focus takes it from there: focus that left the hand disengages us;
--- focus that stayed on a hand card is adopted back.
local function seed_vanilla_focus_from_hand()
    if not gamepad.engaged or not in_hand_context() then return end
    local c = G.CONTROLLER
    local card = gamepad.focused_card()
    if not c or not card then return end
    c.focused.target = card
    if card.states and card.states.focus then card.states.focus.is = true end
    pcall(c.update_cursor, c)
    last_vt = card   -- so sync_focus sees a CHANGE when vanilla moves off it
end

--------------------------------------------------------------------------
-- D-PAD = LEFT STICK.
--
-- The left stick and the d-pad used to take different roads: the stick goes
-- through vanilla's own conversion (update_axis -> handle_axis_buttons ->
-- button_press_update), the d-pad through love.gamepadpressed, where it
-- force-grabbed the hand cursor and diverged from the stick everywhere else
-- (shop, blind select, lower-screen buttons). Player report: the stick feels
-- right, the d-pad does not.
--
-- So the d-pad now IS the stick. Its presses are swallowed here and only
-- recorded; while Controller:update_axis runs, the gamepad object it reads
-- is a proxy whose leftx/lefty report the held d-pad as full deflection.
-- Vanilla then does exactly what it does for the stick -- navigation, hold
-- repeat, moving a dragged card -- and our button_press_update wrap routes it
-- to the hand cursor exactly as for the stick.
--------------------------------------------------------------------------

local DP = { dpleft = true, dpright = true, dpup = true, dpdown = true }
local dp_held = { dpleft = false, dpright = false, dpup = false, dpdown = false }
-- A tap shorter than one frame (press and release between two update_axis
-- calls) would never be seen; the latch keeps it alive for one read.
local dp_latch = { dpleft = false, dpright = false, dpup = false, dpdown = false }

local function on(b) return dp_held[b] or dp_latch[b] end

-- POLLED state, read straight from the hardware once per frame. Events alone
-- proved unreliable on the Duo Lite: in menus its d-pad never moved anything,
-- so whatever route its presses take, it is not the one the event hooks see.
-- Polling every source a d-pad can appear as -- gamepad dp buttons, joystick
-- hats, arrow keys -- does not care how the OS delivers them.
local polled = { dpleft = false, dpright = false, dpup = false, dpdown = false }
local sticks, sticks_at = {}, -1

local HAT_BITS = {
    u = "dpup", d = "dpdown", l = "dpleft", r = "dpright",
}

-- Android-keycode state (BalatroActivity.handlePadKey): the authoritative
-- source on the Duo Lite, whose SDL mapping is shifted. Bits:
local PAD_BITS = { dpup = 1, dpdown = 2, dpleft = 4, dpright = 8 }
local PAD_SELECT, PAD_L2, PAD_R2 = 16, 32, 64
local pad_mask = 0
local trig_l, trig_r = false, false
local select_down = false

local function pad_joystick()
    for i = 1, #sticks do
        local okg, isg = pcall(function() return sticks[i]:isGamepad() end)
        if okg and isg then return sticks[i] end
    end
    return G and G.CONTROLLER and (G.CONTROLLER.GAMEPAD.object or G.CONTROLLER.keyboard_controller)
end

--- SELECT is a plain button press for vanilla ('back' = Run Info).
local function update_select(down)
    if down == select_down then return end
    select_down = down
    local js = pad_joystick()
    if not js then return end
    if down then
        pcall(love.gamepadpressed, js, "back")
    else
        pcall(love.gamepadreleased, js, "back")
    end
end

local function poll_hardware()
    for b in pairs(polled) do polled[b] = false end
    local bridge = DS and DS.bridge
    pad_mask = bridge and bridge.pad_state and bridge.pad_state() or 0
    for b, bit in pairs(PAD_BITS) do
        if pad_mask % (bit * 2) >= bit then polled[b] = true end
    end
    trig_l = pad_mask % (PAD_L2 * 2) >= PAD_L2
    trig_r = pad_mask % (PAD_R2 * 2) >= PAD_R2
    local now = love.timer.getTime()
    if now - sticks_at > 1.0 then
        sticks = love.joystick and love.joystick.getJoysticks() or {}
        sticks_at = now
    end
    for i = 1, #sticks do
        local js = sticks[i]
        local ok = pcall(function()
            if not js:isConnected() then return end
            if js:isGamepad() then
                for b in pairs(polled) do
                    if js:isGamepadDown(b) then polled[b] = true end
                end
            end
            for h = 1, js:getHatCount() do
                local dir = js:getHat(h)
                if dir and dir ~= "c" then
                    for ch in dir:gmatch(".") do
                        local b = HAT_BITS[ch]
                        if b then polled[b] = true end
                    end
                end
            end
        end)
        if not ok then sticks_at = -1 end
    end
    if love.keyboard and not (G and G.CONTROLLER and G.CONTROLLER.text_input_hook) then
        if love.keyboard.isDown("up") then polled.dpup = true end
        if love.keyboard.isDown("down") then polled.dpdown = true end
        if love.keyboard.isDown("left") then polled.dpleft = true end
        if love.keyboard.isDown("right") then polled.dpright = true end
    end
end

--- Put the controller into button mode with a gamepad object attached.
--- Vanilla's update_axis indexes GAMEPAD.object unguarded whenever
--- HID.controller is set, and a d-pad press we swallowed never ran the
--- set_gamepad vanilla's own gamepadpressed would have -- after a touch the
--- object is nil and the next update would crash.
local function ensure_controller(c, joystick)
    if not c or not c.HID then return end
    if not c.GAMEPAD.object then
        local js = (type(joystick) == "userdata") and joystick or nil
        if not js then
            for i = 1, #sticks do
                local okg, isg = pcall(function() return sticks[i]:isGamepad() end)
                if okg and isg then js = sticks[i] break end
            end
        end
        pcall(c.set_gamepad, c, js or c.keyboard_controller)
    end
    if not c.HID.controller and c.set_HID_flags then
        pcall(c.set_HID_flags, c, "button")
    end
end

local function dpad_xy()
    local function o(b) return on(b) or polled[b] end
    local x = (o("dpright") and 1 or 0) - (o("dpleft") and 1 or 0)
    local y = (o("dpdown") and 1 or 0) - (o("dpup") and 1 or 0)
    return x, y
end

local function dpad_set(button, down, joystick)
    dp_held[button] = down
    if down then dp_latch[button] = true end
    log((down and "dpad down " or "dpad up ") .. button)
    -- update_axis only runs while the HID is a controller.
    if down then ensure_controller(G and G.CONTROLLER, joystick) end
    return true
end

function gamepad.release_dpad()
    for b in pairs(dp_held) do dp_held[b] = false; dp_latch[b] = false end
end

local proxies = setmetatable({}, { __mode = "k" })
local NULL_PAD = { getGamepadAxis = function() return 0 end }

local function proxy_for(real)
    real = real or NULL_PAD
    local p = proxies[real]
    if p then return p end
    p = setmetatable({}, { __index = function(_, k)
        local v = real[k]
        if type(v) == "function" then
            return function(_, ...) return v(real, ...) end
        end
        return v
    end })
    p.getGamepadAxis = function(_, axis)
        local v = real.getGamepadAxis and real:getGamepadAxis(axis) or 0
        if axis == "leftx" or axis == "lefty" then
            local x, y = dpad_xy()
            local d = (axis == "leftx") and x or y
            if x ~= 0 or y ~= 0 then return d end
        elseif axis == "triggerleft" and trig_l then
            return 1
        elseif axis == "triggerright" and trig_r then
            return 1
        end
        return v
    end
    proxies[real] = p
    return p
end

--- Wrap Controller:update_axis (called from init.lua's controller install).
function gamepad.install_dpad_as_stick()
    if not Controller or not Controller.update_axis or gamepad._dpad_installed then return end
    gamepad._dpad_installed = true
    -- Poll before the controller's update, and make sure it treats the
    -- input as a controller: update_axis only runs while HID.controller is
    -- set, and a d-pad press that arrives by a road vanilla does not see
    -- would otherwise never switch it on (after a touch, say).
    local orig_update = Controller.update
    Controller.update = function(self, dt, ...)
        pcall(poll_hardware)
        local x, y = dpad_xy()
        if x ~= 0 or y ~= 0 or trig_l or trig_r or pad_mask >= PAD_SELECT then
            ensure_controller(self)
        end
        pcall(update_select, pad_mask % (PAD_SELECT * 2) >= PAD_SELECT)
        -- Belt and braces for vanilla's unguarded axis reads.
        if self.HID and self.HID.controller and self.GAMEPAD and not self.GAMEPAD.object then
            pcall(self.set_gamepad, self, self.keyboard_controller)
        end
        return orig_update(self, dt, ...)
    end

    local orig = Controller.update_axis
    Controller.update_axis = function(self, dt)
        local x, y = dpad_xy()
        if (x == 0 and y == 0 and not trig_l and not trig_r) or not self.GAMEPAD then
            return orig(self, dt)
        end
        local real = self.GAMEPAD.object
        self.GAMEPAD.object = proxy_for(real)
        local ok, r = pcall(orig, self, dt)
        self.GAMEPAD.object = real
        for b in pairs(dp_latch) do dp_latch[b] = false end
        if not ok then error(r, 0) end
        return r
    end
    DS.log("gamepad: d-pad drives the left stick")
end

--- love.gamepadpressed route.
function gamepad.pressed(button)
    log("gamepadpressed " .. tostring(button))
    if DP[button] and gamepad._dpad_installed then
        return dpad_set(button, true)
    end
    if button == "dpup" or button == "dpdown" then
        seed_vanilla_focus_from_hand()
        return false   -- vanilla navigates
    end
    local code =
        (button == "dpleft"  and "left")  or
        (button == "dpright" and "right") or
        (button == "a" and "a") or
        (button == "x" and "x") or
        (button == "y" and "y") or nil
    if not code then return false end
    -- The d-pad's horizontal is the hand's home input: it re-engages the hand
    -- cursor no matter where vanilla's focus wandered.
    if (code == "left" or code == "right") and in_hand_context() then
        gamepad.engage()
    end
    return handle(code)
end

--- Route for synthetic dpleft/dpright presses -- the analog stick, which
--- vanilla converts to button presses in handle_axis_buttons. Called from the
--- Controller:button_press_update wrap in init.lua. Deliberately does NOT
--- force-engage: the stick is also how the player navigates the rest of the
--- UI, so when disengaged it stays vanilla's.
function gamepad.route(code)
    return handle(code)
end

--- Does the hand cursor currently own horizontal presses?
function gamepad.owns_horizontal()
    return gamepad.engaged and in_hand_context()
end

--- Release route. A that never moved a card is an ordinary stage/unstage.
function gamepad.released(button)
    if DP[button] and gamepad._dpad_installed then
        dpad_set(button, false)
        return true
    end
    if button ~= "a" then return false end
    local was_held, moved = a_held, a_moved
    a_held, a_moved = false, false
    if not was_held then return false end
    if not in_hand_context() or not gamepad.engaged then return false end
    if moved then
        log("carry ended")
        return true
    end
    -- 0-based over the wire, so touch and pad share one handler.
    act("TOGGLE_CARD", tostring(gamepad.cursor - 1))
    return true
end

--------------------------------------------------------------------------
-- D-PADS THAT ARE NOT GAMEPAD BUTTONS.
--
-- Handheld d-pads reach LOVE three ways, depending on how the vendor wired
-- the built-in controller: as gamepad dpup/dpdown/... buttons (fine), as
-- KEYBOARD ARROW KEYS (the AYN Thor; common on Android handhelds), or as a
-- joystick HAT with no gamepad mapping for it.
--
-- Arrow keys were the broken case. In a release build vanilla's
-- love.keypressed sends every key down the keyboard path, which first calls
-- set_HID_flags('mouse') (main.lua:141) -- so each d-pad press switched the
-- game OUT of controller mode, dropped the focused element and showed the
-- mouse pointer. Only left/right on the hand were ever caught before that,
-- which is why up/down "did nothing" and menus could not be walked.
--
-- All three now become the same thing: a gamepad d-pad press through
-- love.gamepadpressed, using vanilla's own G.CONTROLLER.keyboard_controller
-- as the device (controller.lua:86) -- exactly what a debug build does for
-- WASD (main.lua:139, globals.lua keybind_mapping). Holding repeats through
-- vanilla's button_hold_update, as for a real d-pad.
--------------------------------------------------------------------------

local ARROWS = { up = "dpup", down = "dpdown", left = "dpleft", right = "dpright" }

local function typing()
    return G and G.CONTROLLER and G.CONTROLLER.text_input_hook
end

--- love.keypressed / keyreleased route. Returns true if consumed.
function gamepad.key(key, down)
    local b = ARROWS[key]
    if not b or typing() then return false end
    local kbd = G and G.CONTROLLER and G.CONTROLLER.keyboard_controller
    if not kbd then return false end
    log((down and "key " or "keyup ") .. key .. " -> " .. b)
    if down then
        love.gamepadpressed(kbd, b)
    else
        love.gamepadreleased(kbd, b)
    end
    return true
end

-- Kept for callers of the old name.
function gamepad.keypressed(key) return gamepad.key(key, true) end

local HAT = {
    u = { "dpup" }, d = { "dpdown" }, l = { "dpleft" }, r = { "dpright" },
    lu = { "dpleft", "dpup" }, ru = { "dpright", "dpup" },
    ld = { "dpleft", "dpdown" }, rd = { "dpright", "dpdown" },
    c = {},
}
local hat_down = {}   -- [joystick] = { [button] = true }

--- love.joystickhat route, for d-pads exposed as a hat that SDL's gamepad
--- layer does not already turn into dp buttons (if it does, the hat is
--- ignored here, or every press would count twice).
function gamepad.hat(joystick, hat, dir)
    if not joystick then return false end
    local ok, mapped = pcall(function()
        return joystick:isGamepad()
            and (joystick:getGamepadMappingString() or ""):find("dpup:", 1, true) ~= nil
    end)
    if ok and mapped then return false end
    local want = {}
    for _, b in ipairs(HAT[dir] or {}) do want[b] = true end
    local cur = hat_down[joystick] or {}
    hat_down[joystick] = cur
    for b in pairs(cur) do
        if not want[b] then cur[b] = nil; love.gamepadreleased(joystick, b) end
    end
    for b in pairs(want) do
        if not cur[b] then cur[b] = true; love.gamepadpressed(joystick, b) end
    end
    return true
end

--- The analog stick needs no polling here any more.
---
--- poll_axis is retired. Vanilla already converts stick deflection
--- into dpleft/dpright button presses every frame (update_axis ->
--- handle_axis_buttons, controller.lua:561-573), and those now arrive at this
--- module through the Controller:button_press_update wrap in init.lua. Polling
--- the axis here AS WELL meant one stick flick was handled twice -- once by
--- us, once by vanilla's conversion -- which is precisely the "second
--- selection appears when moving left/right on the stick" report.

return gamepad
