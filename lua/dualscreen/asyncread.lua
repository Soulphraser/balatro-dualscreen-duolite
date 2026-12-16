-- balatro-dualscreen -- asynchronous GPU readback for the lower panel.
--
-- THE MEASUREMENT THAT DROVE THIS. On the Retroid Pocket Duo Lite (Adreno
-- 610), with the Lua JIT on, the whole frame's CPU work -- update, top screen,
-- lower-panel render -- came to ~6.5 ms, but reading the lower panel back cost
-- 24.6 ms per frame. Canvas:newImageData() is a synchronous glReadPixels into
-- client memory: the CPU stops until the GPU has finished drawing the panel
-- and copied it out, every frame. That single stall was the difference
-- between 30 and 60 fps.
--
-- THE FIX is the standard one: read into a PIXEL PACK BUFFER (PBO). With a
-- PBO bound, glReadPixels only QUEUES the copy and returns at once; a fence
-- marks when the GPU is done; a frame later the buffer is mapped and handed
-- to Java. Nothing waits. LOVE 11 exposes none of this, so it is called
-- straight through LuaJIT's FFI, on LOVE's own thread and GL context.
--
-- The panel then shows the frame a push or two behind the game -- 16 to 33
-- ms -- which on a card game is invisible, and the hit-testing is unaffected
-- (it always uses the newest render).
--
-- SAFETY. Every step is checked; any failure (no FFI, GL older than ES 3.0 /
-- GL 3.2, a missing function, a framebuffer we cannot see bound) switches
-- this off for the session and the caller falls back to newImageData. The
-- pack-buffer binding is always restored to 0, because LOVE's own
-- glReadPixels (newImageData, screenshots) assumes no PBO is bound.

local A = {}

local ok_ffi, ffi = pcall(require, "ffi")

A.failed = false        -- permanently off for this session
A.reason = nil
local gl = nil          -- table of GL function cdata
local NBUF = 3          -- ring of PBOs: one being written, one in flight, one spare

local GL_PIXEL_PACK_BUFFER          = 0x88EB
local GL_STREAM_READ                = 0x88E1
local GL_RGBA                       = 0x1908
local GL_UNSIGNED_BYTE              = 0x1401
local GL_MAP_READ_BIT               = 0x0001
local GL_SYNC_GPU_COMMANDS_COMPLETE = 0x9117
local GL_SYNC_FLUSH_COMMANDS_BIT    = 0x00000001
local GL_ALREADY_SIGNALED           = 0x911A
local GL_CONDITION_SATISFIED        = 0x911C
local GL_FRAMEBUFFER_BINDING        = 0x8CA6
local GL_PACK_ALIGNMENT             = 0x0D05

local SIGS = {
    glGenBuffers      = "void (*)(int, unsigned int *)",
    glDeleteBuffers   = "void (*)(int, const unsigned int *)",
    glBindBuffer      = "void (*)(unsigned int, unsigned int)",
    glBufferData      = "void (*)(unsigned int, intptr_t, const void *, unsigned int)",
    glReadPixels      = "void (*)(int, int, int, int, unsigned int, unsigned int, void *)",
    glMapBufferRange  = "void *(*)(unsigned int, intptr_t, intptr_t, unsigned int)",
    glUnmapBuffer     = "unsigned char (*)(unsigned int)",
    glFenceSync       = "void *(*)(unsigned int, unsigned int)",
    glClientWaitSync  = "unsigned int (*)(void *, unsigned int, uint64_t)",
    glDeleteSync      = "void (*)(void *)",
    glGetIntegerv     = "void (*)(unsigned int, int *)",
    glPixelStorei     = "void (*)(unsigned int, int)",
}

local function fail(why)
    A.failed = true
    A.reason = tostring(why)
    if DS and DS.log then DS.log("asyncread: off -- " .. A.reason) end
    return false
end

--- Resolve every GL entry point, by one of two routes:
---   Android: the system's libGLESv3.so exports them directly, and they act
---            on the thread's current EGL context -- LOVE's.
---   desktop: SDL's GL loader (for the test harness).
local function load_gl()
    if gl then return true end
    if A.failed then return false end
    if not ok_ffi then return fail("no ffi") end

    local name, version = love.graphics.getRendererInfo()
    local es = tostring(name):find("OpenGL ES", 1, true) ~= nil
    local major = tonumber(tostring(version):match("(%d+)%.")) or 0
    if es and major < 3 then return fail("needs OpenGL ES 3, have " .. tostring(version)) end
    if not es and major < 3 then return fail("needs GL 3.2, have " .. tostring(version)) end

    local t = {}
    local lib = nil
    if es then
        local okl, l = pcall(ffi.load, "GLESv3")
        if okl then lib = l end
    end
    local getproc = nil
    if not lib then
        pcall(ffi.cdef, "void *SDL_GL_GetProcAddress(const char *proc);")
        local okc, f = pcall(function() return ffi.C.SDL_GL_GetProcAddress end)
        if okc and f then getproc = f
        else
            for _, n in ipairs({ "SDL2", "libSDL2-2.0.so.0", "SDL2-2.0" }) do
                local oks, sdl = pcall(ffi.load, n)
                if oks then
                    local okf, ff = pcall(function() return sdl.SDL_GL_GetProcAddress end)
                    if okf and ff then getproc = ff break end
                end
            end
        end
        if not getproc then return fail("no GL loader") end
    end

    for fname, sig in pairs(SIGS) do
        local fn
        if lib then
            -- Declare the prototype under its real name, then look it up in
            -- libGLESv3. pcall: a name may already be declared.
            local proto = sig:gsub("%(%*%)", fname, 1) .. ";"
            pcall(ffi.cdef, proto)
            local okp, sym = pcall(function() return lib[fname] end)
            if okp and sym then fn = sym end
        else
            local p = getproc(fname)
            if p ~= nil then fn = ffi.cast(sig, p) end
        end
        if not fn then return fail("missing " .. fname) end
        t[fname] = fn
    end
    gl = t
    return true
end

-- A buffer whose mapped memory the native worker is still copying out of
-- (dsbridge.push_pixels_addr_async). It stays MAPPED until the worker says
-- done; only then is it unmapped and its fence released.
local inflight = nil
local W = nil   -- { push_async, done, wait } from the caller, or nil

-- Ring state.
local bufs = {}     -- [i] = { id, size, fence (cdata or nil), w, h, seq }
local seq = 0
local int1 = ok_ffi and ffi.new("int[1]") or nil
local uint1 = ok_ffi and ffi.new("unsigned int[1]") or nil

local function finish_inflight(block)
    if not inflight then return true end
    if not W or (not block and not W.done()) then return false end
    if block and W.wait then W.wait() end
    gl.glBindBuffer(GL_PIXEL_PACK_BUFFER, inflight.id)
    gl.glUnmapBuffer(GL_PIXEL_PACK_BUFFER)
    gl.glBindBuffer(GL_PIXEL_PACK_BUFFER, 0)
    local done_seq = inflight.seq
    for i = 1, NBUF do
        local b = bufs[i]
        if b and b.fence and b.done and b.seq <= done_seq then
            gl.glDeleteSync(b.fence)
            b.fence, b.done = nil, nil
        end
    end
    inflight = nil
    return true
end

local function ensure_buffers(size)
    for i = 1, NBUF do
        local bb = bufs[i]
        if bb and bb.size ~= 0 and bb.size ~= size and inflight then
            finish_inflight(true)   -- a resize must not respecify a mapped buffer
        end
    end
    for i = 1, NBUF do
        local b = bufs[i]
        if not b then
            gl.glGenBuffers(1, uint1)
            b = { id = uint1[0], size = 0 }
            bufs[i] = b
        end
        if b.size ~= size then
            if b.fence then gl.glDeleteSync(b.fence) b.fence = nil end
            gl.glBindBuffer(GL_PIXEL_PACK_BUFFER, b.id)
            gl.glBufferData(GL_PIXEL_PACK_BUFFER, size, nil, GL_STREAM_READ)
            gl.glBindBuffer(GL_PIXEL_PACK_BUFFER, 0)
            b.size = size
        end
    end
end

--- Queue a copy of `canvas` (w x h pixels) into a free PBO. Returns true if
--- queued; false if every buffer is still in flight (the GPU is more than
--- NBUF pushes behind -- skip this one rather than wait) or if unavailable.
function A.issue(canvas, w, h)
    if A.failed or not load_gl() then return false end
    local ok, err = pcall(function()
        -- Adreno takes the copy off the CPU only when each row is a multiple
        -- of 256 bytes (64 RGBA pixels); otherwise the driver silently does a
        -- synchronous read anyway (Mozilla bugs 1498732 / 1565827). Every
        -- panel width offered (1280/960/640) qualifies; anything else uses
        -- the old path rather than pretending to be async.
        if w % 64 ~= 0 then error("width " .. w .. " not a multiple of 64") end
        local size = w * h * 4
        ensure_buffers(size)
        local free = nil
        for i = 1, NBUF do
            if not bufs[i].fence then free = bufs[i] break end
        end
        if not free then return false end

        -- setCanvas flushes LOVE's batched draws into the canvas and binds its
        -- framebuffer; read from exactly that.
        local prev = love.graphics.getCanvas()
        love.graphics.setCanvas(canvas)
        gl.glGetIntegerv(GL_FRAMEBUFFER_BINDING, int1)
        if int1[0] == 0 then
            love.graphics.setCanvas(prev)
            error("canvas framebuffer not bound")
        end
        gl.glPixelStorei(GL_PACK_ALIGNMENT, 4)
        gl.glBindBuffer(GL_PIXEL_PACK_BUFFER, free.id)
        gl.glReadPixels(0, 0, w, h, GL_RGBA, GL_UNSIGNED_BYTE, nil)
        gl.glBindBuffer(GL_PIXEL_PACK_BUFFER, 0)
        free.fence = gl.glFenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE, 0)
        love.graphics.setCanvas(prev)
        seq = seq + 1
        free.seq, free.w, free.h = seq, w, h
        return true
    end)
    if not ok then
        fail(err)
        return false
    end
    return err
end

--- Deliver the NEWEST finished copy to `push(ptr_as_number, size, w, h)`,
--- without blocking; older finished copies are dropped unshown (the newer
--- one supersedes them). Returns true if something was pushed.
function A.poll(push, worker)
    if A.failed or not gl then return false end
    W = worker
    local ok, res = pcall(function()
        -- The previous hand-off must be finished before anything else moves.
        if inflight and not finish_inflight(false) then return false end

        local newest = nil
        for i = 1, NBUF do
            local b = bufs[i]
            if b and b.fence and not b.done then
                local r = gl.glClientWaitSync(b.fence, GL_SYNC_FLUSH_COMMANDS_BIT, 0)
                if r == GL_ALREADY_SIGNALED or r == GL_CONDITION_SATISFIED then
                    b.done = true
                end
            end
        end
        for i = 1, NBUF do
            local b = bufs[i]
            if b and b.fence and b.done and (not newest or b.seq > newest.seq) then
                newest = b
            end
        end
        if not newest then return false end
        local pushed = false
        gl.glBindBuffer(GL_PIXEL_PACK_BUFFER, newest.id)
        local size = newest.w * newest.h * 4
        local ptr = gl.glMapBufferRange(GL_PIXEL_PACK_BUFFER, 0, size, GL_MAP_READ_BIT)
        if ptr == nil then
            gl.glBindBuffer(GL_PIXEL_PACK_BUFFER, 0)
            return false
        end
        local addr = tonumber(ffi.cast("uintptr_t", ptr))
        if worker and worker.push_async(addr, size, newest.w, newest.h) then
            -- Leave it mapped; the worker copies while we carry on.
            gl.glBindBuffer(GL_PIXEL_PACK_BUFFER, 0)
            inflight = newest
            return true
        end
        pushed = push(addr, size, newest.w, newest.h) and true or false
        gl.glUnmapBuffer(GL_PIXEL_PACK_BUFFER)
        gl.glBindBuffer(GL_PIXEL_PACK_BUFFER, 0)
        for i = 1, NBUF do
            local b = bufs[i]
            if b and b.fence and b.done and b.seq <= newest.seq then
                gl.glDeleteSync(b.fence)
                b.fence, b.done = nil, nil
            end
        end
        return pushed
    end)
    if not ok then
        pcall(function()
            if inflight then finish_inflight(true) end
            gl.glBindBuffer(GL_PIXEL_PACK_BUFFER, 0)
        end)
        fail(res)
        return false
    end
    return res
end

--- Is there anything still in flight? (The caller uses this to decide when a
--- black/"off" frame has actually landed.)
function A.busy()
    for i = 1, NBUF do
        if bufs[i] and bufs[i].fence then return true end
    end
    return false
end

function A.available()
    return not A.failed and load_gl()
end

return A
