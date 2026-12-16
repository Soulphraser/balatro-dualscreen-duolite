/*
 * balatro-dualscreen-thor -- native Lua <-> Java bridge.
 * Copyright (C) 2026  balatro-dualscreen-thor contributors
 *
 * The JNI call pattern is derived from BanjoRecomp Android (GPL-3.0):
 *   src/game/recomp_api.cpp:256-310
 * Specifically: acquiring JNIEnv and the activity through SDL, resolving a
 * static method on the activity's own class, and the local-reference hygiene
 * afterwards -- DeleteLocalRef on BOTH the class and the activity, with
 * ExceptionCheck/ExceptionClear around the call. Omitting either leak is easy
 * and produces a slow reference-table exhaustion that is miserable to diagnose.
 * Upstream: https://github.com/BanjoRecomp/BanjoRecomp
 *
 * Adapted rather than copied: Banjo pushes eighteen fixed ints because its
 * stats are a fixed struct. Balatro's snapshot contains a variable-length card
 * array, so this passes a single string instead. That keeps the JNI surface at
 * two functions and means a schema change never requires touching C again.
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program.  If not, see <https://www.gnu.org/licenses/>.
 */

#include <jni.h>
#include <android/log.h>
#include <string.h>
#include <stdint.h>
#include <pthread.h>

#include "SDL_system.h"

#include "lua.h"
#include "lauxlib.h"

#define TAG "BalatroDS"
#define LOGW(...) __android_log_print(ANDROID_LOG_WARN, TAG, __VA_ARGS__)
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, TAG, __VA_ARGS__)

/*
 * Every call re-acquires env, activity and class rather than caching them.
 *
 * That is deliberate. JNIEnv is per-thread, and local references are only
 * valid for the duration of the native call that created them -- caching
 * either across calls is undefined behaviour that happens to work until it
 * does not. The cost is a few microseconds against a push that happens on hand
 * mutation, not per frame.
 */
typedef struct {
    JNIEnv *env;
    jobject activity;
    jclass  clazz;
} ds_ctx;

/*
 * The activity CLASS, resolved once and kept as a GlobalRef. Every call this
 * bridge makes is a static method on it, so the per-call SDL_AndroidGetActivity
 * (itself a Java call into SDLActivity.getContext) + GetObjectClass + two
 * DeleteLocalRefs that used to open every bridge call bought nothing -- and
 * the bridge is called several times a frame (pad state, event poll, snapshot,
 * perf hint, counter stats). The class lives as long as the process.
 */
static jclass g_ds_clazz = NULL;

static int ds_ctx_acquire(ds_ctx *c) {
    c->env = NULL;
    c->activity = NULL;
    c->clazz = NULL;

    c->env = (JNIEnv *) SDL_AndroidGetJNIEnv();
    if (c->env == NULL) {
        return 0;
    }
    if (g_ds_clazz == NULL) {
        jobject act = (jobject) SDL_AndroidGetActivity();
        if (act == NULL) {
            LOGW("dsbridge: SDL activity unavailable");
            return 0;
        }
        jclass local = (*c->env)->GetObjectClass(c->env, act);
        (*c->env)->DeleteLocalRef(c->env, act);
        if (local == NULL) {
            (*c->env)->ExceptionClear(c->env);
            LOGW("dsbridge: activity class unavailable");
            return 0;
        }
        g_ds_clazz = (jclass) (*c->env)->NewGlobalRef(c->env, local);
        (*c->env)->DeleteLocalRef(c->env, local);
        if (g_ds_clazz == NULL) {
            return 0;
        }
    }
    c->clazz = g_ds_clazz;
    return 1;
}

static void ds_ctx_release(ds_ctx *c) {
    if (c->env == NULL) {
        return;
    }
    if ((*c->env)->ExceptionCheck(c->env)) {
        LOGW("dsbridge: pending JNI exception, clearing");
        (*c->env)->ExceptionDescribe(c->env);
        (*c->env)->ExceptionClear(c->env);
    }
    /* c->clazz is the cached GlobalRef: never deleted here. */
    c->clazz = NULL;
}

/*
 * dsbridge.push(snapshot_string) -> boolean
 *
 * Hands a serialised snapshot to the Java side. Returns false if the bridge
 * could not be reached, so Lua can fall back to single-screen behaviour rather
 * than assuming the push landed.
 */

/*
 * jmethodID cache.
 *
 * Unlike JNIEnv and local references (above), a jmethodID is NOT a reference:
 * it stays valid on any thread for as long as its class is loaded, and the
 * activity class lives as long as the process. Resolving it by name on every
 * call was a string lookup per bridge call -- several per frame once the panel
 * pushes continuously (poll, push_pixels2, frameReady, panel_size) -- for an
 * answer that never changes. Each call site caches its own ID.
 */
static jmethodID ds_mid(ds_ctx *c, jmethodID *cache,
                        const char *name, const char *sig) {
    if (*cache == NULL) {
        *cache = (*c->env)->GetStaticMethodID(c->env, c->clazz, name, sig);
        if (*cache == NULL) {
            (*c->env)->ExceptionClear(c->env);
        }
    }
    return *cache;
}

static jmethodID s_mid_pushSnapshotFromNative = NULL;
static jmethodID s_mid_pollEventFromNative = NULL;
static jmethodID s_mid_isCompanionShowingFromNative = NULL;
static jmethodID s_mid_pushFrameFromNative = NULL;
static jmethodID s_mid_acquireFrameBufferFromNative = NULL;
static jmethodID s_mid_frameReadyFromNative = NULL;
static jmethodID s_mid_getCompanionSizeFromNative = NULL;
static jmethodID s_mid_setLedsFromNative = NULL;


static int l_push(lua_State *L) {
    size_t len = 0;
    const char *payload = luaL_checklstring(L, 1, &len);

    ds_ctx c;
    if (!ds_ctx_acquire(&c)) {
        lua_pushboolean(L, 0);
        return 1;
    }

    int ok = 0;
    jmethodID mid = (ds_mid(&c, &s_mid_pushSnapshotFromNative, "pushSnapshotFromNative", "(Ljava/lang/String;)V"));
    if (mid == NULL) {
        (*c.env)->ExceptionClear(c.env);
        LOGW("dsbridge: pushSnapshotFromNative not found");
    } else {
        jstring js = (*c.env)->NewStringUTF(c.env, payload);
        if (js != NULL) {
            (*c.env)->CallStaticVoidMethod(c.env, c.clazz, mid, js);
            (*c.env)->DeleteLocalRef(c.env, js);
            ok = 1;
        }
    }

    ds_ctx_release(&c);
    lua_pushboolean(L, ok);
    return 1;
}

/*
 * dsbridge.poll() -> string | nil
 *
 * Drains one semantic event from the Java-side queue. Lua calls this in a loop
 * from a wrapped love.update until it returns nil.
 *
 * Deliberately NOT injecting synthetic SDL input events: those would be
 * delivered against display 0's window, so a tap at (x,y) on screen 2 would act
 * on whatever is at (x,y) on screen 1. See the build plan's rejected
 * approaches.
 */
static int l_poll(lua_State *L) {
    ds_ctx c;
    if (!ds_ctx_acquire(&c)) {
        lua_pushnil(L);
        return 1;
    }

    int pushed = 0;
    jmethodID mid = (ds_mid(&c, &s_mid_pollEventFromNative, "pollEventFromNative", "()Ljava/lang/String;"));
    if (mid == NULL) {
        (*c.env)->ExceptionClear(c.env);
        LOGW("dsbridge: pollEventFromNative not found");
    } else {
        jstring js = (jstring) (*c.env)->CallStaticObjectMethod(c.env, c.clazz, mid);
        if (js != NULL) {
            const char *s = (*c.env)->GetStringUTFChars(c.env, js, NULL);
            if (s != NULL) {
                lua_pushstring(L, s);
                (*c.env)->ReleaseStringUTFChars(c.env, js, s);
                pushed = 1;
            }
            (*c.env)->DeleteLocalRef(c.env, js);
        }
    }

    ds_ctx_release(&c);
    if (!pushed) {
        lua_pushnil(L);
    }
    return 1;
}

/*
 * dsbridge.available() -> boolean
 *
 * True when the JNI path resolves and the Java side exposes what we expect.
 * This is what DS.active is derived from: a device with no companion, or a
 * build where the Java half is missing, reports false and the overlay stays on
 * its single-screen path.
 */
static int l_available(lua_State *L) {
    ds_ctx c;
    if (!ds_ctx_acquire(&c)) {
        lua_pushboolean(L, 0);
        return 1;
    }

    jmethodID mid = (ds_mid(&c, &s_mid_isCompanionShowingFromNative, "isCompanionShowingFromNative", "()Z"));
    int showing = 0;
    if (mid == NULL) {
        (*c.env)->ExceptionClear(c.env);
    } else {
        showing = (*c.env)->CallStaticBooleanMethod(c.env, c.clazz, mid) ? 1 : 0;
    }

    ds_ctx_release(&c);
    lua_pushboolean(L, showing);
    return 1;
}

/*
 * dsbridge.push_pixels(bytes, w, h) -> boolean
 *
 * Ships a raw RGBA8 frame to Java as a byte[].
 *
 * Deliberately NOT reusing push()'s jstring path: NewStringUTF would treat the
 * pixel data as modified-UTF8, mangling every byte >= 0x80 and inflating the
 * payload. Binary goes as a byte array or not at all.
 *
 * A full 1240x1080 frame is 5.4 MB, so this is the expensive call in the
 * system and the one Task 5.0 exists to measure.
 */
static int l_push_pixels(lua_State *L) {
    size_t len = 0;
    const char *px = luaL_checklstring(L, 1, &len);
    int w = (int) luaL_checkinteger(L, 2);
    int h = (int) luaL_checkinteger(L, 3);

    ds_ctx c;
    if (!ds_ctx_acquire(&c)) {
        lua_pushboolean(L, 0);
        return 1;
    }

    int ok = 0;
    jmethodID mid = (ds_mid(&c, &s_mid_pushFrameFromNative, "pushFrameFromNative", "([BII)V"));
    if (mid == NULL) {
        (*c.env)->ExceptionClear(c.env);
        LOGW("dsbridge: pushFrameFromNative not found");
    } else {
        jbyteArray arr = (*c.env)->NewByteArray(c.env, (jsize) len);
        if (arr != NULL) {
            (*c.env)->SetByteArrayRegion(c.env, arr, 0, (jsize) len,
                                         (const jbyte *) px);
            (*c.env)->CallStaticVoidMethod(c.env, c.clazz, mid, arr, w, h);
            (*c.env)->DeleteLocalRef(c.env, arr);
            ok = 1;
        } else {
            (*c.env)->ExceptionClear(c.env);
            LOGW("dsbridge: could not allocate %zu byte frame", len);
        }
    }

    ds_ctx_release(&c);
    lua_pushboolean(L, ok);
    return 1;
}

/*
 * dsbridge.push_pixels2(ptr, size, w, h) -> boolean
 *
 * Task 9.0, the zero-copy frame path. `ptr` is Data:getPointer() on the
 * LOVE-side ImageData -- the pixels where the readback left them. They are
 * memcpy'd once, directly into a persistent Java direct ByteBuffer, and the
 * UI thread is told the frame is ready.
 *
 * Replaces, per push: a 5.2 MB Lua string (ImageData:getString), a 5.2 MB
 * Java byte[] (NewByteArray), and one of the Java-side copies. The buffer
 * OBJECT doubles as the lock: MonitorEnter here pairs with synchronized(buf)
 * around the Bitmap copy in CompanionProbeView, so the UI thread can never
 * observe a half-written frame.
 *
 * All calls arrive on the single LOVE thread, so the cached globals need no
 * locking of their own.
 */
static jobject g_frame_buf = NULL;   /* GlobalRef to the direct ByteBuffer */
static void   *g_frame_addr = NULL;
static jlong   g_frame_cap = 0;
static int     g_frame_w = 0, g_frame_h = 0;

static int push_pixels_common(lua_State *L, const void *px);

static int l_push_pixels2(lua_State *L) {
    luaL_checktype(L, 1, LUA_TLIGHTUSERDATA);
    return push_pixels_common(L, lua_touserdata(L, 1));
}

/*
 * dsbridge.push_pixels_addr(address, size, w, h) -> boolean
 *
 * Same as push_pixels2, but the pixels' address comes as a NUMBER: it is a
 * mapped GL pixel-pack buffer obtained through LuaJIT's FFI (asyncread.lua),
 * which hands out cdata pointers, not light userdata. User-space addresses on
 * arm64 Android fit in 48 bits, well inside a double's exact integer range.
 */
static int l_push_pixels_addr(lua_State *L) {
    lua_Number a = luaL_checknumber(L, 1);
    return push_pixels_common(L, (const void *) (uintptr_t) a);
}

/* (Re)acquire the shared Java buffer when the panel size changes. LOVE thread
 * only. Returns 1 when g_frame_buf / g_frame_addr are usable for w x h. */
static int ensure_shared_buffer(ds_ctx *cp, int w, int h) {
    ds_ctx c = *cp;
    if (g_frame_buf != NULL && g_frame_w == w && g_frame_h == h) {
        return 1;
    }
    jmethodID acq = (ds_mid(&c, &s_mid_acquireFrameBufferFromNative, "acquireFrameBufferFromNative", "(II)Ljava/nio/ByteBuffer;"));
    if (acq == NULL) {
        (*c.env)->ExceptionClear(c.env);
        LOGW("dsbridge: acquireFrameBufferFromNative not found");
        return 0;
    }
    jobject buf = (*c.env)->CallStaticObjectMethod(c.env, c.clazz, acq, w, h);
    if (buf == NULL) {
        (*c.env)->ExceptionClear(c.env);
        return 0;
    }
    if (g_frame_buf != NULL) {
        (*c.env)->DeleteGlobalRef(c.env, g_frame_buf);
    }
    g_frame_buf = (*c.env)->NewGlobalRef(c.env, buf);
    (*c.env)->DeleteLocalRef(c.env, buf);
    g_frame_addr = (*c.env)->GetDirectBufferAddress(c.env, g_frame_buf);
    g_frame_cap = (*c.env)->GetDirectBufferCapacity(c.env, g_frame_buf);
    g_frame_w = w;
    g_frame_h = h;
    if (g_frame_addr == NULL || g_frame_cap <= 0) {
        LOGW("dsbridge: shared buffer has no direct address");
        (*c.env)->DeleteGlobalRef(c.env, g_frame_buf);
        g_frame_buf = NULL;
        return 0;
    }
    return 1;
}

static int push_pixels_common(lua_State *L, const void *px) {
    lua_Integer size = luaL_checkinteger(L, 2);
    int w = (int) luaL_checkinteger(L, 3);
    int h = (int) luaL_checkinteger(L, 4);

    if (px == NULL || size <= 0 || w <= 0 || h <= 0) {
        lua_pushboolean(L, 0);
        return 1;
    }

    ds_ctx c;
    if (!ds_ctx_acquire(&c)) {
        lua_pushboolean(L, 0);
        return 1;
    }

    int ok = 0;

    if (!ensure_shared_buffer(&c, w, h)) {
        ds_ctx_release(&c);
        lua_pushboolean(L, 0);
        return 1;
    }

    {
        size_t n = (size_t) size;
        if ((jlong) n > g_frame_cap) n = (size_t) g_frame_cap;

        if ((*c.env)->MonitorEnter(c.env, g_frame_buf) == 0) {
            memcpy(g_frame_addr, px, n);
            (*c.env)->MonitorExit(c.env, g_frame_buf);

            jmethodID ready = (ds_mid(&c, &s_mid_frameReadyFromNative, "frameReadyFromNative", "(II)V"));
            if (ready != NULL) {
                (*c.env)->CallStaticVoidMethod(c.env, c.clazz, ready, w, h);
                ok = 1;
            } else {
                (*c.env)->ExceptionClear(c.env);
            }
        }
    }

    ds_ctx_release(&c);
    lua_pushboolean(L, ok);
    return 1;
}


/*
 * ASYNC COPY WORKER.
 *
 * The device counter showed the lower-screen copy -- reading the mapped GL
 * pixel-pack buffer into the shared Java buffer, ~2.7 MB at 75% -- costing
 * ~4.5 ms on every push frame, on the LOVE thread. None of it needs that
 * thread: the source is a mapped buffer that stays valid until Lua unmaps it,
 * and the destination is guarded by the Java buffer's monitor. So one worker
 * thread, attached to the JVM once, does the memcpy + frameReady while LOVE
 * carries on; Lua (asyncread.lua) keeps the PBO mapped until copy_done().
 *
 * One job at a time: a push offered while the worker is busy is refused, and
 * Lua keeps that frame for the next poll instead of blocking.
 */
static pthread_mutex_t g_wk_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t  g_wk_cv = PTHREAD_COND_INITIALIZER;
static pthread_cond_t  g_wk_done_cv = PTHREAD_COND_INITIALIZER;
static int        g_wk_started = 0;
static int        g_wk_busy = 0;      /* job accepted, not finished */
static int        g_wk_pending = 0;   /* job waiting to be picked up */
static const void *g_wk_src = NULL;
static size_t     g_wk_n = 0;
static int        g_wk_w = 0, g_wk_h = 0;
static JavaVM    *g_vm = NULL;
static jclass     g_wk_clazz = NULL;  /* GlobalRef: the activity class */

static void *copy_worker(void *arg) {
    (void) arg;
    JNIEnv *env = NULL;
    if (g_vm == NULL || (*g_vm)->AttachCurrentThread(g_vm, (void *) &env, NULL) != 0 || env == NULL) {
        LOGW("dsbridge: copy worker could not attach to the JVM");
        pthread_mutex_lock(&g_wk_mu);
        g_wk_started = -1;
        g_wk_busy = 0;
        pthread_cond_broadcast(&g_wk_done_cv);
        pthread_mutex_unlock(&g_wk_mu);
        return NULL;
    }
    for (;;) {
        pthread_mutex_lock(&g_wk_mu);
        while (!g_wk_pending) {
            pthread_cond_wait(&g_wk_cv, &g_wk_mu);
        }
        const void *src = g_wk_src;
        size_t n = g_wk_n;
        int w = g_wk_w, h = g_wk_h;
        jobject buf = g_frame_buf;      /* GlobalRef; replaced only while idle */
        void *dst = g_frame_addr;
        g_wk_pending = 0;
        pthread_mutex_unlock(&g_wk_mu);

        if (buf != NULL && dst != NULL && src != NULL
                && (*env)->MonitorEnter(env, buf) == 0) {
            memcpy(dst, src, n);
            (*env)->MonitorExit(env, buf);
            if (g_wk_clazz != NULL && s_mid_frameReadyFromNative != NULL) {
                (*env)->CallStaticVoidMethod(env, g_wk_clazz, s_mid_frameReadyFromNative, w, h);
            }
            if ((*env)->ExceptionCheck(env)) {
                (*env)->ExceptionClear(env);
            }
        }

        pthread_mutex_lock(&g_wk_mu);
        g_wk_busy = 0;
        pthread_cond_broadcast(&g_wk_done_cv);
        pthread_mutex_unlock(&g_wk_mu);
    }
    return NULL;
}

/*
 * dsbridge.push_pixels_addr_async(address, size, w, h) -> boolean
 *
 * Hand the copy to the worker. True = accepted: the memory at `address` must
 * stay valid until copy_done() returns true. False = worker busy or
 * unavailable; nothing was taken.
 */
static int l_push_pixels_addr_async(lua_State *L) {
    lua_Number a = luaL_checknumber(L, 1);
    lua_Integer size = luaL_checkinteger(L, 2);
    int w = (int) luaL_checkinteger(L, 3);
    int h = (int) luaL_checkinteger(L, 4);
    const void *px = (const void *) (uintptr_t) a;
    if (px == NULL || size <= 0 || w <= 0 || h <= 0 || g_wk_started < 0) {
        lua_pushboolean(L, 0);
        return 1;
    }

    pthread_mutex_lock(&g_wk_mu);
    int busy = g_wk_busy;
    pthread_mutex_unlock(&g_wk_mu);
    if (busy) {
        lua_pushboolean(L, 0);
        return 1;
    }

    ds_ctx c;
    if (!ds_ctx_acquire(&c)) {
        lua_pushboolean(L, 0);
        return 1;
    }
    /* Worker idle, so swapping the shared buffer here is safe. */
    if (!ensure_shared_buffer(&c, w, h)
            || ds_mid(&c, &s_mid_frameReadyFromNative, "frameReadyFromNative", "(II)V") == NULL) {
        ds_ctx_release(&c);
        lua_pushboolean(L, 0);
        return 1;
    }
    if (!g_wk_started) {
        if (g_vm == NULL) {
            (*c.env)->GetJavaVM(c.env, &g_vm);
        }
        if (g_wk_clazz == NULL) {
            g_wk_clazz = g_ds_clazz;   /* already a GlobalRef */
        }
        pthread_t t;
        if (g_vm == NULL || g_wk_clazz == NULL
                || pthread_create(&t, NULL, copy_worker, NULL) != 0) {
            g_wk_started = -1;
            ds_ctx_release(&c);
            lua_pushboolean(L, 0);
            return 1;
        }
        pthread_detach(t);
        g_wk_started = 1;
        LOGI("dsbridge: async copy worker started");
    }
    ds_ctx_release(&c);

    size_t n = (size_t) size;
    if ((jlong) n > g_frame_cap) n = (size_t) g_frame_cap;

    pthread_mutex_lock(&g_wk_mu);
    g_wk_src = px;
    g_wk_n = n;
    g_wk_w = w;
    g_wk_h = h;
    g_wk_busy = 1;
    g_wk_pending = 1;
    pthread_cond_signal(&g_wk_cv);
    pthread_mutex_unlock(&g_wk_mu);

    lua_pushboolean(L, 1);
    return 1;
}

/* dsbridge.copy_done() -> boolean: the last accepted async copy finished. */
static int l_copy_done(lua_State *L) {
    pthread_mutex_lock(&g_wk_mu);
    int busy = g_wk_busy;
    pthread_mutex_unlock(&g_wk_mu);
    lua_pushboolean(L, !busy);
    return 1;
}

/* dsbridge.copy_wait(): block until the worker is idle (shutdown/fallback). */
static int l_copy_wait(lua_State *L) {
    (void) L;
    pthread_mutex_lock(&g_wk_mu);
    while (g_wk_busy) {
        pthread_cond_wait(&g_wk_done_cv, &g_wk_mu);
    }
    pthread_mutex_unlock(&g_wk_mu);
    return 0;
}

/* dsbridge.panel_size() -> "WxH" | nil */
static int l_panel_size(lua_State *L) {
    ds_ctx c;
    if (!ds_ctx_acquire(&c)) {
        lua_pushnil(L);
        return 1;
    }
    int pushed = 0;
    jmethodID mid = (ds_mid(&c, &s_mid_getCompanionSizeFromNative, "getCompanionSizeFromNative", "()Ljava/lang/String;"));
    if (mid == NULL) {
        (*c.env)->ExceptionClear(c.env);
    } else {
        jstring js = (jstring) (*c.env)->CallStaticObjectMethod(c.env, c.clazz, mid);
        if (js != NULL) {
            const char *s = (*c.env)->GetStringUTFChars(c.env, js, NULL);
            if (s != NULL) {
                lua_pushstring(L, s);
                (*c.env)->ReleaseStringUTFChars(c.env, js, s);
                pushed = 1;
            }
            (*c.env)->DeleteLocalRef(c.env, js);
        }
    }
    ds_ctx_release(&c);
    if (!pushed) lua_pushnil(L);
    return 1;
}

/*
 * dsbridge.set_leds(r, g, b) -> boolean
 *
 * Forwards a joystick LED colour to Java. Fire-and-forget; on hardware
 * without the vendor LED service the Java side is a silent no-op.
 */
static int l_set_leds(lua_State *L) {
    int r = (int) luaL_checkinteger(L, 1);
    int g = (int) luaL_checkinteger(L, 2);
    int b = (int) luaL_checkinteger(L, 3);

    ds_ctx c;
    if (!ds_ctx_acquire(&c)) {
        lua_pushboolean(L, 0);
        return 1;
    }

    int ok = 0;
    jmethodID mid = (ds_mid(&c, &s_mid_setLedsFromNative, "setLedsFromNative", "(III)V"));
    if (mid == NULL) {
        (*c.env)->ExceptionClear(c.env);
        LOGW("dsbridge: setLedsFromNative not found");
    } else {
        (*c.env)->CallStaticVoidMethod(c.env, c.clazz, mid, r, g, b);
        ok = 1;
    }
    ds_ctx_release(&c);
    lua_pushboolean(L, ok);
    return 1;
}

/*
 * dsbridge.leds_available() -> boolean
 *
 * Whether the vendor LED service exists on this device. Lua asks once and
 * skips its frame sampler entirely when the answer is no.
 */
static jmethodID s_mid_ledsAvailableFromNative = NULL;

static int l_leds_available(lua_State *L) {
    ds_ctx c;
    if (!ds_ctx_acquire(&c)) {
        lua_pushboolean(L, 0);
        return 1;
    }
    int yes = 0;
    jmethodID mid = ds_mid(&c, &s_mid_ledsAvailableFromNative,
                           "ledsAvailableFromNative", "()Z");
    if (mid != NULL) {
        yes = (*c.env)->CallStaticBooleanMethod(c.env, c.clazz, mid) ? 1 : 0;
    }
    ds_ctx_release(&c);
    lua_pushboolean(L, yes);
    return 1;
}

/*
 * dsbridge.pad_state() -> integer
 *
 * Gamepad buttons read by Android keycode (BalatroActivity.handlePadKey):
 * bit 1 up, 2 down, 4 left, 8 right, 16 select, 32 L2, 64 R2 -- held now, or
 * pressed since the previous call. Polling it also tells the Java side Lua is
 * alive, which is what lets it take those keys away from SDL.
 */
static jmethodID s_mid_padStateFromNative = NULL;
static int l_pad_state(lua_State *L) {
    ds_ctx c;
    if (!ds_ctx_acquire(&c)) {
        lua_pushinteger(L, 0);
        return 1;
    }
    jint v = 0;
    jmethodID mid = ds_mid(&c, &s_mid_padStateFromNative, "padStateFromNative", "()I");
    if (mid != NULL) {
        v = (*c.env)->CallStaticIntMethod(c.env, c.clazz, mid);
    }
    ds_ctx_release(&c);
    lua_pushinteger(L, (lua_Integer) v);
    return 1;
}

/*
 * dsbridge.panel_stats() -> string? "shownFps,blitMs"
 *
 * For the in-game FPS counter: how many frames per second the companion view
 * actually drew, and what each blit cost on the UI thread.
 */
static jmethodID s_mid_getCompanionStatsFromNative = NULL;

static int l_panel_stats(lua_State *L) {
    ds_ctx c;
    if (!ds_ctx_acquire(&c)) {
        lua_pushnil(L);
        return 1;
    }
    int pushed = 0;
    jmethodID mid = ds_mid(&c, &s_mid_getCompanionStatsFromNative,
                           "getCompanionStatsFromNative", "()Ljava/lang/String;");
    if (mid != NULL) {
        jstring js = (jstring) (*c.env)->CallStaticObjectMethod(c.env, c.clazz, mid);
        if (js != NULL) {
            const char *str = (*c.env)->GetStringUTFChars(c.env, js, NULL);
            if (str != NULL) {
                lua_pushstring(L, str);
                (*c.env)->ReleaseStringUTFChars(c.env, js, str);
                pushed = 1;
            }
            (*c.env)->DeleteLocalRef(c.env, js);
        }
    }
    ds_ctx_release(&c);
    if (!pushed) lua_pushnil(L);
    return 1;
}

/*
 * dsbridge.perf_hint(actual_ns, target_ns) -> boolean
 *
 * Report one frame's CPU work to Android's PerformanceHintManager (API 31+).
 * True while a hint session is live.
 */
static jmethodID s_mid_perfHintFromNative = NULL;

static int l_perf_hint(lua_State *L) {
    jlong actual = (jlong) luaL_checknumber(L, 1);
    jlong target = (jlong) luaL_checknumber(L, 2);
    ds_ctx c;
    if (!ds_ctx_acquire(&c)) {
        lua_pushboolean(L, 0);
        return 1;
    }
    int ok = 0;
    jmethodID mid = ds_mid(&c, &s_mid_perfHintFromNative,
                           "perfHintFromNative", "(JJ)Z");
    if (mid != NULL) {
        ok = (*c.env)->CallStaticBooleanMethod(c.env, c.clazz, mid, actual, target) ? 1 : 0;
    }
    ds_ctx_release(&c);
    lua_pushboolean(L, ok);
    return 1;
}

static const luaL_Reg dsbridge_lib[] = {
    { "push_pixels_addr", l_push_pixels_addr },
    { "push_pixels_addr_async", l_push_pixels_addr_async },
    { "copy_done", l_copy_done },
    { "copy_wait", l_copy_wait },
    { "perf_hint", l_perf_hint },
    { "panel_stats", l_panel_stats },
    { "leds_available", l_leds_available },
    { "pad_state", l_pad_state },
    { "panel_size", l_panel_size },
    { "push_pixels", l_push_pixels },
    { "push_pixels2", l_push_pixels2 },
    { "set_leds", l_set_leds },
    { "push",      l_push },
    { "poll",      l_poll },
    { "available", l_available },
    { NULL, NULL }
};

int luaopen_dsbridge(lua_State *L) {
    LOGI("dsbridge: native module loaded");
#if LUA_VERSION_NUM >= 502
    luaL_newlib(L, dsbridge_lib);
#else
    luaL_register(L, "dsbridge", dsbridge_lib);
#endif
    return 1;
}
