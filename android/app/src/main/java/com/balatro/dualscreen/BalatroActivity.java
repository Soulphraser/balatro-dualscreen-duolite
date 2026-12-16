/*
 * balatro-dualscreen-thor
 * Copyright (C) 2026  balatro-dualscreen-thor contributors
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

package com.balatro.dualscreen;

import android.content.pm.ActivityInfo;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.Process;
import android.util.Log;
import android.view.InputDevice;
import android.view.KeyEvent;
import java.util.concurrent.atomic.AtomicInteger;
import androidx.annotation.Keep;
import com.balatro.dualscreen.companion.CompanionDisplayManager;
import com.balatro.dualscreen.companion.CompanionEventQueue;
import com.balatro.dualscreen.companion.CompanionSnapshot;
import java.io.File;
import java.nio.ByteBuffer;
import org.love2d.android.GameActivity;
/**
 * The game activity, subclassed so this project has somewhere to own the
 * secondary display without editing love-android's own GameActivity.
 *
 * Everything about running the game - native library loading, the embedded
 * game.love, SDL's lifecycle - is inherited untouched. This class adds only
 * the dual-screen companion and the lifecycle signals it needs.
 *
 * The foreground rule is `activityResumed && windowFocused`, not resume alone.
 * That is lifted from BanjoRecomp (BanjoSDLActivity.java:312) and it is not a
 * refinement - the gap is observable on this device:
 *
 *     FOREGROUND resumed=true focused=false  ->  dismissed
 *     FOREGROUND resumed=true focused=true   ->  shown on displayId=4
 *
 * An activity resumes before it gains focus. Gating on onResume alone shows
 * the Presentation during that window and never corrects it, which on task
 * switch leaves it stranded over the launcher.
 */
public class BalatroActivity extends GameActivity {
    private static final String TAG = "BalatroDS";

    private boolean activityResumed;
    private boolean windowFocused;

    private CompanionDisplayManager companion;

    /**
     * Static, because JNI resolves these against the activity's class via
     * SDL_AndroidGetActivity() -> GetObjectClass() -> GetStaticMethodID().
     * That is the pattern from BanjoRecomp recomp_api.cpp:256; see
     * love/src/jni/lua-modules/dsbridge/dsbridge.c.
     *
     * @Keep matters: love-android's release build sets minifyEnabled true, and
     * R8 cannot see a call site for a method only ever reached from native
     * code. Without it these are stripped and the bridge silently dies in
     * release but works in debug.
     */
    private static volatile BalatroActivity instance;
    private static final CompanionEventQueue EVENTS = new CompanionEventQueue();
    private static final Handler UI = new Handler(Looper.getMainLooper());

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        Log.i(TAG, "onCreate");
        super.onCreate(savedInstanceState);

        instance = this;
        ensureExternalSaveDir();
        companion = new CompanionDisplayManager(this);
        // Debug: exercise the single-screen null path on a device whose second
        // panel cannot be detached. See CompanionDisplayManager.
        if (getIntent() != null
                && getIntent().getBooleanExtra("ds_force_no_secondary", false)) {
            Log.i(TAG, "ds_force_no_secondary set - pretending there is one screen");
            companion.setForceNoSecondaryDisplay(true);
        }
        companion.start();
    }

    /**
     * Create the external save directory before the engine starts.
     *
     * Balatro's conf sets externalstorage = true, so LOVE saves to
     * getExternalFilesDir()/save/<identity>. It creates that with a plain
     * non-recursive ::mkdir (love/src/common/android.cpp), and nothing ever
     * creates the "save" parent: createStorageDirectories() only makes the
     * INTERNAL one. On a fresh install the parent is therefore missing, the
     * mkdir fails with ENOENT, and the game runs but cannot save:
     *
     *   Error: Could not create save directory
     *   /storage/emulated/0/Android/data/<pkg>/files/save/balatro-game!
     *
     * Existing installs hid this because the directory survived from an
     * earlier build; only a clean install exposes it. Creating it here, as
     * the app rather than as root or shell, also gets the ownership right.
     */
    private void ensureExternalSaveDir() {
        try {
            java.io.File ext = getExternalFilesDir(null);
            if (ext == null) {
                Log.w(TAG, "no external files dir; saves may not persist");
                return;
            }
            File save = new File(ext, "save");
            if (!save.isDirectory() && !save.mkdirs()) {
                Log.w(TAG, "could not create save dir " + save);
            }
        } catch (Exception e) {
            Log.w(TAG, "save dir setup failed", e);
        }
    }

    @Override
    public void onResume() {
        super.onResume();
        activityResumed = true;
        Log.i(TAG, "onResume");
        updateForeground();
    }

    @Override
    protected void onPause() {
        activityResumed = false;
        Log.i(TAG, "onPause");
        updateForeground();
        super.onPause();
    }

    @Override
    public void onWindowFocusChanged(boolean hasFocus) {
        windowFocused = hasFocus;
        Log.i(TAG, "onWindowFocusChanged hasFocus=" + hasFocus);
        updateForeground();
        super.onWindowFocusChanged(hasFocus);
    }

    @Override
    protected void onDestroy() {
        Log.i(TAG, "onDestroy");
        if (instance == this) {
            instance = null;
        }
        EVENTS.clear();
        if (companion != null) {
            companion.stop();
            companion = null;
        }
        super.onDestroy();

        // Die with the activity, so the next launch starts a fresh process.
        //
        // On the in-game Quit button, SDL ends the native thread and finishes
        // the activity, but Android keeps the empty process cached -- and
        // neither LOVE nor SDL can survive a second run in it. Observed
        // directly: relaunching into the cached process fails with
        //   [love "boot.lua"]:48: Failed to initialize filesystem: already
        //   initialized
        // and the app hangs until the user force-stops it. This is vanilla
        // behaviour too; killing the process
        // once the activity is torn down is the standard SDL-app fix, and by
        // this point everything -- companion display included -- is already
        // shut down.
        Process.killProcess(Process.myPid());
    }

    /** Single place that decides whether the companion display should be up. */
    private void updateForeground() {
        boolean foreground = activityResumed && windowFocused;
        Log.i(TAG, "foreground=" + foreground
                + " (resumed=" + activityResumed + " focused=" + windowFocused + ")");
        if (companion != null) {
            companion.setAppForeground(foreground);
        }
    }

    /**
     * Boot from the ON-DEVICE ASSEMBLED game when one exists.
     *
     * getGamePath() -- called lazily from the SDL thread -- routes through
     * this method in the embed flavour. Preference order:
     *
     *   1. the embedded assets/game.love (developer builds, freshest);
     *   2. getFilesDir()/balatro-game.love, assembled by SetupActivity from
     *      the user's own Balatro copy (release builds ship no game at all).
     *
     * Embedded-first matters when a dev APK is installed over a release
     * install: the assembled game survives in files/, and preferring it
     * would silently shadow the build under test.
     */
    @Override
    protected void copyGameInsideArchive() {
        super.copyGameInsideArchive();
        if (gamePath == null || gamePath.length() == 0) {
            File assembled = GameAssembler.assembled(this);
            if (assembled != null) {
                gamePath = assembled.getAbsolutePath();
                storagePermissionUnnecessary = true;
                Log.i(TAG, "booting assembled game: " + gamePath);
            }
        }
    }

    // --- native bridge (called from the LOVE/SDL thread, not the UI thread) ---

    /**
     * Lua -> Java. Receives a serialised snapshot and routes it to the
     * companion display.
     *
     * Marshals to the UI thread because it touches a View. Returns immediately
     * so the game thread never blocks on the second screen; a slow or absent
     * companion must not cost frames on screen 1.
     */
    /**
     * THE ROTATION FIX. SDL re-requests the screen orientation AT RUNTIME from
     * its orientation hint -- SDLActivity.setOrientationBis picks
     * SCREEN_ORIENTATION_SENSOR_LANDSCAPE or FULL_SENSOR (SDLActivity.java:
     * 994-1030) -- and the SENSOR_* orientations BYPASS the user's rotation
     * lock. That is why the top screen rotated on physical rotation despite
     * the manifest's android:screenOrientation="landscape", despite
     * auto-rotate being off, and why driving `settings put system
     * user_rotation` over adb never reproduced it: sensor orientations ignore
     * that setting entirely.
     *
     * This game is landscape, on this device, always. Whatever SDL asks for,
     * request plain locked LANDSCAPE.
     */
    @Override
    public void setOrientationBis(int w, int h, boolean resizable, String hint) {
        Log.i(TAG, "orientation: SDL asked (hint=" + hint + "); forcing locked landscape");
        setRequestedOrientation(ActivityInfo.SCREEN_ORIENTATION_LANDSCAPE);
    }

    // ------------------------------------------------------------------
    // Joystick LED bridge. Constructed once; every call is a no-op on
    // hardware without the vendor service.
    // ------------------------------------------------------------------

    private static ThorLeds leds;

    private static ThorLeds leds() {
        ThorLeds l = leds;
        if (l == null) {
            synchronized (BalatroActivity.class) {
                if (leds == null) leds = new ThorLeds();
                l = leds;
            }
        }
        return l;
    }

    /**
     * LOVE thread. Is the vendor LED service present? Lua asks once and, on
     * any device without it, never runs its frame sampler -- which costs a
     * synchronous GPU readback ten times a second for no output.
     */
    @Keep
    public static boolean ledsAvailableFromNative() {
        return leds().isAvailable();
    }


    @Keep
    public static void setLedsFromNative(final int r, final int g, final int b) {
        leds().setColor(r, g, b);
    }

    @Keep
    public static void pushSnapshotFromNative(String wire) {
        final BalatroActivity self = instance;
        if (self == null) {
            return;
        }
        UI.post(new Runnable() {
            @Override public void run() {
                if (self.companion != null) {
                    self.companion.updateSnapshot(CompanionSnapshot.parse(wire));
                }
            }
        });
    }

    /** Java -> Lua. Drains one semantic event, or null when the queue is empty. */
    @Keep
    public static String pollEventFromNative() {
        return EVENTS.poll();
    }

    /**
     * Whether a companion Presentation is currently up. This is what Lua's
     * DS.active derives from, so a device with one screen reports false and the
     * overlay keeps to its single-screen path.
     */
    @Keep
    public static boolean isCompanionShowingFromNative() {
        final BalatroActivity self = instance;
        return self != null && self.companion != null && self.companion.isShowing();
    }

    // ------------------------------------------------------------------
    // The zero-copy frame path.
    //
    // The byte[] route below cost, per push: a 5.2 MB Java allocation
    // (NewByteArray), a JNI copy into it, a copy into the direct buffer, and
    // a copy into the Bitmap -- at ~50 pushes/s, hundreds of MB/s of copies
    // and enough garbage to keep two collectors busy (the Lua side made a
    // 5.2 MB string per push as well).
    //
    // Now there is ONE persistent direct ByteBuffer. The LOVE thread memcpys
    // straight from LOVE's ImageData into it (dsbridge holds the address),
    // and the UI thread copies it into the Bitmap. Two copies total, no
    // steady-state allocation. The buffer OBJECT is the monitor both sides
    // take -- dsbridge via JNI MonitorEnter, the view via synchronized -- so
    // a blit can never read a half-written frame.
    // ------------------------------------------------------------------

    private static ByteBuffer sharedFrame;

    /** LOVE thread. (Re)allocate the shared buffer; dsbridge caches it. */
    @Keep
    public static ByteBuffer acquireFrameBufferFromNative(int w, int h) {
        ByteBuffer buf = ByteBuffer.allocateDirect(w * h * 4);
        sharedFrame = buf;
        Log.i(TAG, "shared frame buffer " + w + "x" + h
                + " (" + (w * h * 4 / 1024) + " KiB, direct)");
        return buf;
    }

    /** LOVE thread, after it filled the shared buffer. */
    @Keep
    public static void frameReadyFromNative(final int w, final int h) {
        final BalatroActivity self = instance;
        final ByteBuffer buf = sharedFrame;
        if (self == null || buf == null || w <= 0 || h <= 0) {
            return;
        }
        // Coalesce. The LOVE thread produces a frame every 16.6 ms; if the UI
        // thread falls behind (GC, a slow blit on a small CPU), the old code
        // queued one Runnable per frame and then blitted each of them -- the
        // same shared buffer, several times over, each a multi-MB copy plus a
        // texture re-upload, exactly when the UI thread had no time to spare.
        // One pending blit is all that is ever useful: it always copies the
        // newest frame. The Runnable is reused, so this allocates nothing.
        frameWH = ((long) w << 32) | (h & 0xffffffffL);
        if (FRAME_PENDING.compareAndSet(false, true)) {
            UI.post(BLIT);
        }
    }

    // Width and height packed in one volatile so the UI thread can never see
    // a new width paired with an old height across a panel resize.
    private static volatile long frameWH;
    private static final java.util.concurrent.atomic.AtomicBoolean FRAME_PENDING =
            new java.util.concurrent.atomic.AtomicBoolean(false);
    private static final Runnable BLIT = new Runnable() {
        @Override public void run() {
            FRAME_PENDING.set(false);
            final BalatroActivity self = instance;
            final ByteBuffer buf = sharedFrame;
            if (self != null && buf != null && self.companion != null) {
                long wh = frameWH;
                self.companion.updateFrame(buf, (int) (wh >>> 32), (int) wh);
            }
        }
    };

    /**
     * Lua -> Java, raw RGBA8 frame -- the byte[] FALLBACK path, kept for a
     * build whose native module predates the shared buffer. Costs three more
     * copies and 5.2 MB of garbage per push than the path above.
     */
    @Keep
    public static void pushFrameFromNative(final byte[] pixels, final int w, final int h) {
        final BalatroActivity self = instance;
        if (self == null || pixels == null || w <= 0 || h <= 0) {
            return;
        }
        UI.post(new Runnable() {
            @Override public void run() {
                if (self.companion != null) {
                    self.companion.updateFrame(pixels, w, h);
                }
            }
        });
    }

    /**
     * The companion content view's size, as "WxH", or null if none is up.
     *
     * Lua must size its canvas from this and never from Display.getMode(),
     * which reports the native PORTRAIT panel. Note this is the
     * view size (1240x1025 on the Thor), not the display size (1240x1080) --
     * the system bar takes the difference.
     */
    // ------------------------------------------------------------------
    // CPU performance hints (Android 12+).
    //
    // A steady 60 fps on a mid-range SoC is mostly a frequency problem: the
    // governor sees a thread that is idle between frames, clocks the cores
    // down, and the next busy frame then runs slow and misses its vblank --
    // the irregular stutter of a game that "averages" 60. PerformanceHint is
    // the platform's answer: the game thread says how long each frame's work
    // took against its target, and the scheduler sizes CPU frequency (and
    // core placement) to make the target. Called once per frame from the
    // LOVE thread, so myTid() below IS the game thread.
    // ------------------------------------------------------------------

    private static android.os.PerformanceHintManager.Session hintSession;
    private static boolean hintTried;
    private static long hintTarget;

    /** LOVE thread, once per frame. Returns true while a hint session is live. */
    @Keep
    public static boolean perfHintFromNative(long actualNs, long targetNs) {
        if (android.os.Build.VERSION.SDK_INT < 31) return false;
        try {
            if (!hintTried) {
                final BalatroActivity self = instance;
                if (self == null) return false;
                hintTried = true;
                try {
                    // The game thread does the rendering: give it display
                    // priority, as the platform does for its own UI threads.
                    android.os.Process.setThreadPriority(
                            android.os.Process.THREAD_PRIORITY_DISPLAY);
                } catch (Exception e) {
                    Log.w(TAG, "game thread priority not raised", e);
                }
                android.os.PerformanceHintManager m =
                        self.getSystemService(android.os.PerformanceHintManager.class);
                if (m != null && targetNs > 0) {
                    hintSession = m.createHintSession(
                            new int[] { android.os.Process.myTid() }, targetNs);
                    hintTarget = targetNs;
                }
                Log.i(TAG, "performance hint session: "
                        + (hintSession != null ? "on" : "unavailable"));
            }
            android.os.PerformanceHintManager.Session sess = hintSession;
            if (sess == null) return false;
            if (targetNs > 0 && targetNs != hintTarget) {
                sess.updateTargetWorkDuration(targetNs);
                hintTarget = targetNs;
            }
            if (actualNs > 0) sess.reportActualWorkDuration(actualNs);
            return true;
        } catch (Throwable t) {
            Log.w(TAG, "performance hint failed; disabling", t);
            hintSession = null;
            return false;
        }
    }

    /** LOVE thread. "shownFps,blitMs" for the in-game FPS counter. */
    @Keep
    public static String getCompanionStatsFromNative() {
        return com.balatro.dualscreen.companion.CompanionProbeView.statShownFps + ","
                + String.format(java.util.Locale.US, "%.2f",
                        com.balatro.dualscreen.companion.CompanionProbeView.statBlitMs);
    }

    @Keep
    public static String getCompanionSizeFromNative() {
        final BalatroActivity self = instance;
        if (self == null || self.companion == null) {
            return null;
        }
        return self.companion.contentSize();
    }

    /** Double-tap on screen 2 hides/restores it. UI thread. */
    public static void toggleCompanionHidden() {
        final BalatroActivity self = instance;
        if (self != null && self.companion != null) {
            self.companion.toggleUserHidden();
        }
    }

    /** Called from the UI thread when screen 2 is touched. */
    public static void postEvent(String event) {
        EVENTS.offer(event);
    }

    // ------------------------------------------------------------------
    // Gamepad buttons read by Android KEYCODE, not by SDL's mapping.
    //
    // SDL builds an Android controller's mapping from the buttons the
    // device DECLARES (InputDevice.hasKeys) and packs the indices; if a
    // handheld under-declares, every button after the gap shifts. On the
    // Retroid Pocket Duo Lite that is exactly the symptom: L2 opened Run
    // Info (SELECT's job) and the d-pad never reached the game's menus.
    // KEYCODEs are unambiguous, so for these seven buttons the game reads
    // the state from here (dualscreen/gamepad.lua) and SDL never sees them.
    //
    // Only while Lua is actually polling: a build without the Lua side, or a
    // Lua side that stopped, gets the keys through SDL as before.
    // ------------------------------------------------------------------

    private static final int PAD_UP = 1, PAD_DOWN = 2, PAD_LEFT = 4, PAD_RIGHT = 8,
            PAD_SELECT = 16, PAD_L2 = 32, PAD_R2 = 64;
    private static volatile int padHeld = 0;
    private static final AtomicInteger padTapped = new AtomicInteger();
    private static volatile long padPolledAtMs = 0;

    private static int padBit(int keyCode) {
        switch (keyCode) {
            case KeyEvent.KEYCODE_DPAD_UP: return PAD_UP;
            case KeyEvent.KEYCODE_DPAD_DOWN: return PAD_DOWN;
            case KeyEvent.KEYCODE_DPAD_LEFT: return PAD_LEFT;
            case KeyEvent.KEYCODE_DPAD_RIGHT: return PAD_RIGHT;
            case KeyEvent.KEYCODE_BUTTON_SELECT: return PAD_SELECT;
            case KeyEvent.KEYCODE_BUTTON_L2: return PAD_L2;
            case KeyEvent.KEYCODE_BUTTON_R2: return PAD_R2;
            default: return 0;
        }
    }

    private static boolean fromPad(KeyEvent e) {
        int src = e.getSource();
        return (src & InputDevice.SOURCE_GAMEPAD) == InputDevice.SOURCE_GAMEPAD
            || (src & InputDevice.SOURCE_JOYSTICK) == InputDevice.SOURCE_JOYSTICK
            || (src & InputDevice.SOURCE_DPAD) == InputDevice.SOURCE_DPAD;
    }

    /** UI thread. Returns true if the event was taken. */
    public static boolean handlePadKey(KeyEvent e) {
        if (System.currentTimeMillis() - padPolledAtMs > 1000) {
            return false;
        }
        int bit = padBit(e.getKeyCode());
        if (bit == 0 && e.getKeyCode() == KeyEvent.KEYCODE_BACK && fromPad(e)) {
            bit = PAD_SELECT;   // some handhelds send BACK for Select
        }
        if (bit == 0 || !fromPad(e)) {
            return false;
        }
        int a = e.getAction();
        synchronized (padTapped) {
            if (a == KeyEvent.ACTION_DOWN) {
                padHeld |= bit;
                if (e.getRepeatCount() == 0) {
                    padTapped.set(padTapped.get() | bit);
                }
            } else if (a == KeyEvent.ACTION_UP) {
                padHeld &= ~bit;
            }
        }
        return true;
    }

    @Override
    public boolean dispatchKeyEvent(KeyEvent event) {
        if (handlePadKey(event)) {
            return true;
        }
        return super.dispatchKeyEvent(event);
    }

    /**
     * LOVE thread, once per frame. Bits held now, OR'd with bits pressed
     * since the last call (so a tap shorter than a frame is not lost).
     */
    @Keep
    public static int padStateFromNative() {
        padPolledAtMs = System.currentTimeMillis();
        synchronized (padTapped) {
            return padHeld | padTapped.getAndSet(0);
        }
    }
}
