-- balatro-dualscreen -- CPU and GPU usage for the FPS counter.
--
-- Only runs while the counter is on: every reading here costs something
-- (file reads twice a second, two GL queries a frame), so nothing is sampled
-- for a player who is not looking.
--
-- CPU
--   game thread  -- the share of wall time the LOVE thread spent on a core
--                   (/proc/thread-self/stat). Near 100% means the game is
--                   CPU-bound on that thread: a faster frame needs less work
--                   there, not a faster GPU.
--   app          -- the whole process (/proc/self/stat), summed over cores,
--                   so it can exceed 100%: audio, the UI thread blitting the
--                   lower screen, the copy worker, driver threads.
--   max clock    -- the fastest core's current frequency. If it sits far
--                   below the chip's maximum while the game is busy, the
--                   device is throttling (heat) or in a power-saving mode.
-- GPU
--   time         -- GPU time per frame from GL timer queries
--                   (GL_EXT_disjoint_timer_query on Android). Results come
--                   back a few frames late and are never waited for.
--   busy         -- that time over the 16.7 ms a 60 Hz frame has.
--   kgsl         -- the Adreno driver's own busy figure, when Android lets an
--                   app read it (it usually does not; then it is omitted).

local S = {}

local ok_ffi, ffi = pcall(require, "ffi")

S.cpu_thread = nil   -- % of one core
S.cpu_app = nil      -- % of one core, summed
S.max_mhz = nil
S.gpu_ms = nil
S.gpu_pct = nil
S.kgsl_pct = nil

--------------------------------------------------------------------------
-- CPU
--------------------------------------------------------------------------

local CLK_TCK = 100   -- USER_HZ; 100 on every Android kernel

local function read_ticks(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local s = f:read("*l")
    f:close()
    if not s then return nil end
    -- Fields after the ")" that ends the command name: state is field 3, so
    -- utime (14) and stime (15) are the 12th and 13th tokens after it.
    local rest = s:match("%)%s+(.*)$")
    if not rest then return nil end
    local i, ut, st = 0, nil, nil
    for tok in rest:gmatch("%S+") do
        i = i + 1
        if i == 12 then ut = tonumber(tok) elseif i == 13 then st = tonumber(tok) break end
    end
    if not ut or not st then return nil end
    return ut + st
end

local cpu_paths = nil
local function max_core_mhz()
    if cpu_paths == nil then
        cpu_paths = {}
        for i = 0, 15 do
            local p = ("/sys/devices/system/cpu/cpu%d/cpufreq/scaling_cur_freq"):format(i)
            local f = io.open(p, "r")
            if f then f:close(); cpu_paths[#cpu_paths + 1] = p end
        end
    end
    local best = nil
    for _, p in ipairs(cpu_paths) do
        local f = io.open(p, "r")
        if f then
            local v = tonumber(f:read("*l") or "")
            f:close()
            if v and (not best or v > best) then best = v end
        end
    end
    return best and best / 1000 or nil
end

local kgsl_ok = nil
local function kgsl_busy()
    if kgsl_ok == false then return nil end
    local f = io.open("/sys/class/kgsl/kgsl-3d0/gpu_busy_percentage", "r")
    if not f then kgsl_ok = false return nil end
    local v = tonumber(((f:read("*l") or ""):match("(%d+)")))
    f:close()
    if not v then kgsl_ok = false return nil end
    kgsl_ok = true
    return v
end

local last_t, last_thr, last_app = nil, nil, nil

--- Called twice a second by perf.lua when the counter is shown.
function S.sample(now)
    local thr = read_ticks("/proc/thread-self/stat")
    local app = read_ticks("/proc/self/stat")
    if last_t and now > last_t then
        local span = now - last_t
        if thr and last_thr then
            S.cpu_thread = (thr - last_thr) / CLK_TCK / span * 100
        end
        if app and last_app then
            S.cpu_app = (app - last_app) / CLK_TCK / span * 100
        end
    end
    last_t, last_thr, last_app = now, thr, app
    S.max_mhz = max_core_mhz()
    S.kgsl_pct = kgsl_busy()
end

--------------------------------------------------------------------------
-- GPU timer queries
--------------------------------------------------------------------------

local GL_TIME_ELAPSED = 0x88BF
local GL_QUERY_RESULT = 0x8866
local GL_QUERY_RESULT_AVAILABLE = 0x8867
local GL_GPU_DISJOINT = 0x8FBB

local q = nil           -- loaded functions, or false when unavailable
local NQ = 4
local ids, state = nil, {}
local slot = 0
local acc_ns, acc_n = 0, 0
local u1, u64, i1 = nil, nil, nil

local function load_queries()
    if q ~= nil then return q end
    q = false
    if not ok_ffi then return q end
    local name, version = love.graphics.getRendererInfo()
    local es = tostring(name):find("OpenGL ES", 1, true) ~= nil
    local getproc
    local suffix = ""
    if es then
        -- EXT_disjoint_timer_query: extension entry points come from EGL.
        local ext = ""
        pcall(function()
            pcall(ffi.cdef, "const unsigned char *glGetString(unsigned int);")
            local lib = ffi.load("GLESv2")
            local p = lib.glGetString(0x1F03)   -- GL_EXTENSIONS
            if p ~= nil then ext = ffi.string(p) end
        end)
        if not ext:find("GL_EXT_disjoint_timer_query", 1, true) then return q end
        pcall(ffi.cdef, "void *eglGetProcAddress(const char *procname);")
        local okl, egl = pcall(ffi.load, "EGL")
        if not okl then return q end
        getproc = function(n) return egl.eglGetProcAddress(n) end
        suffix = "EXT"
    else
        local major = tonumber(tostring(version):match("(%d+)%.")) or 0
        if major < 3 then return q end
        pcall(ffi.cdef, "void *SDL_GL_GetProcAddress(const char *proc);")
        local okc, f = pcall(function() return ffi.C.SDL_GL_GetProcAddress end)
        if not okc then
            local oks, sdl = pcall(ffi.load, "SDL2")
            if not oks then return q end
            f = sdl.SDL_GL_GetProcAddress
        end
        getproc = function(n) return f(n) end
    end
    local sigs = {
        GenQueries = "void (*)(int, unsigned int *)",
        BeginQuery = "void (*)(unsigned int, unsigned int)",
        EndQuery = "void (*)(unsigned int)",
        GetQueryObjectuiv = "void (*)(unsigned int, unsigned int, unsigned int *)",
        GetQueryObjectui64v = "void (*)(unsigned int, unsigned int, uint64_t *)",
    }
    local t = {}
    for k, sig in pairs(sigs) do
        local p = getproc("gl" .. k .. suffix)
        if p == nil then return q end
        t[k] = ffi.cast(sig, p)
    end
    if es then
        pcall(ffi.cdef, "void glGetIntegerv(unsigned int, int *);")
        local okl, lib = pcall(ffi.load, "GLESv2")
        if okl then t.GetIntegerv = lib.glGetIntegerv end
    end
    u1 = ffi.new("unsigned int[1]")
    u64 = ffi.new("uint64_t[1]")
    i1 = ffi.new("int[1]")
    local arr = ffi.new("unsigned int[?]", NQ)
    t.GenQueries(NQ, arr)
    ids = {}
    for i = 1, NQ do ids[i] = arr[i - 1]; state[i] = false end
    q = t
    if DS and DS.log then DS.log("sysstat: GPU timer queries available") end
    return q
end

local open = false
local frame_no = 0
-- Time one frame in eight. On a tiler, a timer query around the frame can
-- itself cost a flush; sampled, the reading stays honest without the counter
-- slowing the game it measures.
local SAMPLE_EVERY = 8

--- Start of love.draw.
function S.gpu_begin()
    local t = load_queries()
    if not t then return end
    frame_no = frame_no + 1
    if frame_no % SAMPLE_EVERY ~= 0 then return end
    local ok = pcall(function()
        -- Collect every finished query first; never wait for one.
        for i = 1, NQ do
            if state[i] then
                t.GetQueryObjectuiv(ids[i], GL_QUERY_RESULT_AVAILABLE, u1)
                if u1[0] ~= 0 then
                    t.GetQueryObjectui64v(ids[i], GL_QUERY_RESULT, u64)
                    local ns = tonumber(u64[0])
                    -- A GPU clock change ("disjoint") makes a reading
                    -- garbage -- one came back as 1418 ms. Keep only
                    -- plausible ones.
                    if ns > 0 and ns < 100e6 then
                        acc_ns = acc_ns + ns
                        acc_n = acc_n + 1
                    end
                    state[i] = false
                end
            end
        end
        if t.GetIntegerv then
            t.GetIntegerv(GL_GPU_DISJOINT, i1)   -- reading clears the flag
            if i1[0] ~= 0 then
                -- Disjoint since the last check: in-flight results are
                -- unreliable. Drop them.
                for k = 1, NQ do
                    if state[k] then
                        t.GetQueryObjectuiv(ids[k], GL_QUERY_RESULT_AVAILABLE, u1)
                        if u1[0] ~= 0 then state[k] = false end
                    end
                end
            end
        end
        slot = slot % NQ + 1
        if state[slot] then return end           -- still pending: skip a frame
        t.BeginQuery(GL_TIME_ELAPSED, ids[slot])
        open = true
    end)
    if not ok then q = false end
end

--- End of love.draw, after everything (counter included) is drawn.
function S.gpu_end()
    if not open or not q then return end
    open = false
    local ok = pcall(function()
        q.EndQuery(GL_TIME_ELAPSED)
        state[slot] = true
    end)
    if not ok then q = false end
end

--- Fold the GPU samples into S.gpu_ms / S.gpu_pct (twice a second).
function S.publish_gpu()
    if acc_n > 0 then
        S.gpu_ms = acc_ns / acc_n / 1e6
        S.gpu_pct = S.gpu_ms / (1000 / 60) * 100
        acc_ns, acc_n = 0, 0
    end
end

function S.gpu_available()
    return q and true or false
end

return S
