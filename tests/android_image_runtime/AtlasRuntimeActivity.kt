package dev.burin.imageatlasruntime

import android.app.Activity
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.opengl.EGL14
import android.opengl.GLES20
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.Process
import android.os.SystemClock
import android.util.Log
import android.view.Gravity
import android.view.SurfaceHolder
import android.view.View
import android.view.WindowManager
import android.widget.FrameLayout
import dev.burin.host.BurinHostView
import org.json.JSONArray
import org.json.JSONObject

internal object AtlasNative {
    external fun create(gpu: Boolean, widthDp: Int, heightDp: Int, density: Float): Long
    external fun session(fixture: Long): Long
    external fun initialAtlas(fixture: Long): Long
    external fun regenerate(fixture: Long, atlas: Long): Int
    external fun replacementAtlas(fixture: Long, palette: Int): Long
    external fun retire(fixture: Long, atlas: Long): Int
    external fun info(fixture: Long): String
    external fun cleanup(fixture: Long): String
}

/**
 * Runtime fixture for one renderer. Each mode runs in a fresh process and Surface because a
 * Surface that has had a Canvas producer cannot be handed to EGL. Every stage runs on the UI
 * thread and is acknowledged on logcat tag [TAG]; pixels are judged by the host-side driver.
 */
class AtlasRuntimeActivity : Activity() {
    private class Pending(val stage: String, val seq: Int, val ready: () -> Boolean)

    private val main = Handler(Looper.getMainLooper())
    private lateinit var root: FrameLayout
    private lateinit var view: BurinHostView
    private var fixture = 0L
    private var bound = 0L
    private var nonce = ""
    private var mode = ""
    private var control = false
    private var lastSeq = 0
    private var foreground = false
    private var finished = false
    private var surfaceCreates = 0
    private var surfaceDestroys = 0
    private var surfaceWidth = 0
    private var surfaceHeight = 0
    private var restoreAfter = -1
    private var pending: Pending? = null
    private var probing = false

    private val settleTimeout = Runnable {
        val p = pending ?: return@Runnable
        pending = null
        restoreAfter = -1
        view.visibility = View.VISIBLE
        ack(p.stage, p.seq, "surface did not settle within $SETTLE_MS ms")
    }

    // Registered after BurinHostView's own callback, so the view has admitted each event first.
    private val observer = object : SurfaceHolder.Callback {
        override fun surfaceCreated(holder: SurfaceHolder) {
            surfaceCreates++
        }

        override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {
            surfaceWidth = width
            surfaceHeight = height
            surfaceEvent()
        }

        override fun surfaceDestroyed(holder: SurfaceHolder) {
            surfaceDestroys++
            surfaceWidth = 0
            surfaceHeight = 0
            surfaceEvent()
        }
    }

    private val receiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            if (finished || intent.getStringExtra("nonce") != nonce) return
            val stage = intent.getStringExtra("stage") ?: return
            val seq = intent.getIntExtra("seq", -1)
            if (seq <= lastSeq) {
                Log.w(TAG, "ignored $stage with stale sequence $seq")
                return
            }
            lastSeq = seq
            if (pending != null && stage != "finish") {
                ack(stage, seq, "previous stage ${pending?.stage} is still settling")
                return
            }
            try {
                runStage(stage, seq)
            } catch (e: RuntimeException) {
                ack(stage, seq, e.toString())
            }
        }
    }

    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        System.loadLibrary("burinatlastest")
        nonce = intent.getStringExtra("nonce") ?: ""
        mode = intent.getStringExtra("mode") ?: ""
        control = intent.getBooleanExtra("noAtlasControl", false)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        setShowWhenLocked(true)
        setTurnScreenOn(true)
        root = FrameLayout(this)
        view = BurinHostView(this)
        if (nonce.isEmpty() || (mode != "cpu" && mode != "gpu")) {
            failStart("expected --es mode cpu|gpu and --es nonce")
            return
        }
        val metrics = resources.displayMetrics
        val density = metrics.density
        fixture = AtlasNative.create(mode == "gpu", (metrics.widthPixels / density).toInt(),
            (metrics.heightPixels / density).toInt(), density)
        if (fixture == 0L) {
            failStart("native session creation failed")
            return
        }
        view.preferGpuInstanced = mode == "gpu"
        // The embedder keeps ownership; the view only detaches the session on destroy.
        view.attachNativeSession(AtlasNative.session(fixture), takeOwnership = false)
        // The no-atlas control creates, binds and draws no image at all: only the stock rectangles.
        val bindError = if (control) null else {
            bound = AtlasNative.initialAtlas(fixture)
            if (bound == 0L) "initial atlas creation failed" else {
                val rc = view.setImageAtlas(bound)
                if (rc == 0) null else "setImageAtlas returned $rc"
            }
        }
        view.holder.addCallback(observer)
        root.addView(view, FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT,
            FrameLayout.LayoutParams.MATCH_PARENT))
        setContentView(root)
        val filter = IntentFilter(ACTION)
        if (Build.VERSION.SDK_INT >= 33) registerReceiver(receiver, filter, Context.RECEIVER_EXPORTED)
        else registerReceiver(receiver, filter)
        if (bindError != null) main.post { ack("initial", 0, bindError) }
        else await("initial", 0) { surfaceWidth > 0 && view.width > 0 }
    }

    override fun onResume() {
        super.onResume()
        foreground = true
        if (!finished && fixture != 0L) view.onLifecycle(BurinHostView.LIFECYCLE_FOREGROUND)
    }

    override fun onPause() {
        foreground = false
        if (!finished && fixture != 0L) view.onLifecycle(BurinHostView.LIFECYCLE_BACKGROUND)
        super.onPause()
    }

    override fun onDestroy() {
        if (!finished && ::view.isInitialized) Log.i(TAG, "TEARDOWN ${teardown()}")
        super.onDestroy()
    }

    private fun failStart(message: String) {
        setContentView(root)
        ack("initial", 0, message)
        finished = true
        finish()
    }

    private fun runStage(stage: String, seq: Int) {
        if (control && stage != "finish") {
            ack(stage, seq, "$stage is not part of the no-atlas control")
            return
        }
        when (stage) {
            "regen" -> {
                val rc = AtlasNative.regenerate(fixture, bound)
                ack(stage, seq, if (rc == 0) null else "regenerate returned $rc")
            }
            "rebind" -> swap(stage, seq, AtlasNative.replacementAtlas(fixture, PALETTE_REBIND))
            "unbind" -> swap(stage, seq, 0L)
            "recover" -> swap(stage, seq, AtlasNative.replacementAtlas(fixture, PALETTE_RECOVER))
            "hide_show" -> {
                val destroys = surfaceDestroys
                val creates = surfaceCreates
                restoreAfter = destroys
                await(stage, seq) {
                    surfaceDestroys > destroys && surfaceCreates > creates && surfaceWidth > 0 &&
                        view.visibility == View.VISIBLE
                }
                view.visibility = View.GONE
            }
            "resize", "resize_again" -> resize(stage, seq, root.height * 7 / 10)
            "restore_size" -> resize(stage, seq, root.height, FrameLayout.LayoutParams.MATCH_PARENT)
            "finish" -> {
                val before = gpuDiagnostic(stage)
                val result = teardown()
                val error = when {
                    !result.optBoolean("viewReleasedSession") -> "view still holds the session after destroy"
                    !result.optBoolean("atlasReleased") -> "borrowed session retained atlas after view destruction"
                    result.has("error") -> result.getString("error")
                    result.optInt("leaked", -1) != 0 -> "image atlases leaked"
                    else -> null
                }
                val diagnostic = JSONObject().put("beforeTeardown", before)
                    .put("afterTeardown", gpuDiagnostic(stage))
                ack(stage, seq, error, result, diagnostic)
                finish()
            }
            else -> ack(stage, seq, "unknown stage")
        }
    }

    // Binds next (0 unbinds) and only then poisons and frees the previous atlas, which the view
    // must no longer reference once setImageAtlas has returned.
    private fun swap(stage: String, seq: Int, next: Long) {
        if (stage != "unbind" && next == 0L) {
            ack(stage, seq, "replacement atlas creation failed")
            return
        }
        val rc = view.setImageAtlas(next)
        if (rc != 0) {
            if (next != 0L) AtlasNative.retire(fixture, next)
            ack(stage, seq, "setImageAtlas returned $rc")
            return
        }
        val previous = bound
        bound = next
        val retired = if (previous == 0L) 0 else AtlasNative.retire(fixture, previous)
        ack(stage, seq, if (retired == 0) null else "retire returned $retired")
    }

    // Requests layout height (pixels or MATCH_PARENT) and settles only once both the view and its
    // Surface report exactly target pixels.
    private fun resize(stage: String, seq: Int, target: Int, height: Int = target) {
        if (target <= 0 || target == view.height) {
            ack(stage, seq, "cannot resize from ${view.height} to $target")
            return
        }
        await(stage, seq) { surfaceHeight == target && view.height == target }
        view.layoutParams = FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT, height,
            Gravity.CENTER)
    }

    private fun await(stage: String, seq: Int, ready: () -> Boolean) {
        pending = Pending(stage, seq, ready)
        main.postDelayed(settleTimeout, SETTLE_MS)
        surfaceEvent()
    }

    private fun surfaceEvent() {
        if (restoreAfter >= 0 && surfaceDestroys > restoreAfter) {
            restoreAfter = -1
            main.post { view.visibility = View.VISIBLE }
        }
        val p = pending ?: return
        if (!p.ready()) return
        if (p.stage == "initial" && mode == "gpu") {
            if (!probing) main.post { identifyDriver(p) }
            probing = true
            return
        }
        pending = null
        main.removeCallbacks(settleTimeout)
        // Acknowledge after this traversal so the reported bounds are the laid-out ones.
        main.post { ack(p.stage, p.seq, null) }
    }

    // View destruction retires the EGL presenter and drops the borrowed session before the
    // fixture frees the session and every atlas it still owns.
    private fun teardown(): JSONObject {
        finished = true
        pending = null
        main.removeCallbacksAndMessages(null)
        try {
            unregisterReceiver(receiver)
        } catch (_: IllegalArgumentException) {
        }
        view.onLifecycle(BurinHostView.LIFECYCLE_TERMINATED)
        view.destroy()
        val released = view.getNativeSessionHandle() == 0L
        // Inspect the borrowed session before fixture cleanup can unbind the atlas for us.
        val meta = IntArray(4)
        val unbound = fixture == 0L ||
            (view.nativeCopyImageAtlasIfChanged(AtlasNative.session(fixture), 0, -1, null, meta) == 1 &&
                meta[0] == 0 && meta[1] == 0)
        bound = 0L
        val result = if (fixture == 0L) JSONObject().put("leaked", 0) else JSONObject(AtlasNative.cleanup(fixture))
        fixture = 0L
        return result.put("viewReleasedSession", released).put("atlasReleased", unbound)
    }

    private fun ack(stage: String, seq: Int, error: String?, result: JSONObject? = null,
                    diagnostic: JSONObject? = null, gles: JSONObject? = null) {
        val location = IntArray(2)
        view.getLocationOnScreen(location)
        val json = JSONObject()
            .put("nonce", nonce)
            .put("mode", mode)
            .put("noAtlasControl", control)
            .put("stage", stage)
            .put("seq", seq)
            .put("ok", error == null)
            .put("error", error ?: JSONObject.NULL)
            .put("pid", Process.myPid())
            .put("foreground", foreground)
            .put("boundAtlas", bound != 0L)
            .put("presentationError", view.presentationError ?: JSONObject.NULL)
            .put("view", JSONObject().put("left", location[0]).put("top", location[1])
                .put("width", view.width).put("height", view.height))
            .put("surface", JSONObject().put("width", surfaceWidth).put("height", surfaceHeight)
                .put("creates", surfaceCreates).put("destroys", surfaceDestroys))
        if (fixture != 0L) json.put("native", JSONObject(AtlasNative.info(fixture)))
        if (result != null) json.put("result", result)
        if (stage == "initial") json.put("gles", gles ?: JSONObject.NULL)
        val gpu = diagnostic ?: if (stage == "initial") gpuDiagnostic(stage) else null
        if (gpu != null) {
            json.put("gpuDiagnostic", gpu)
            // logcat truncates long lines; an unparseable ACK would fail the real test.
            if (json.toString().length > ACK_LIMIT) {
                json.put("gpuDiagnostic", JSONObject().put("omitted", "ACK too long; see DIAG lines"))
            }
        }
        Log.i(TAG, "ACK $json")
    }

    // Queue behind the real presenter's initialization. Keep the existing settle deadline
    // active and ignore a late result after teardown, timeout or a change of presenter.
    private fun identifyDriver(p: Pending) {
        if (pending !== p) return
        try {
            val presenter = read(view, "gpuRenderer")
            if (presenter == null) {
                view.postOnAnimation { identifyDriver(p) }
                return
            }
            val worker = read(presenter, "worker") as java.util.concurrent.Executor
            worker.execute {
                val identity = try {
                    check(EGL14.eglGetCurrentContext() != EGL14.EGL_NO_CONTEXT)
                    JSONObject()
                        .put("vendor", GLES20.glGetString(GLES20.GL_VENDOR))
                        .put("renderer", GLES20.glGetString(GLES20.GL_RENDERER))
                        .put("version", GLES20.glGetString(GLES20.GL_VERSION))
                } catch (e: Exception) {
                    JSONObject().put("error", e.toString())
                }
                main.post {
                    if (pending === p) {
                        if (read(view, "gpuRenderer") !== presenter) identifyDriver(p)
                        else finishProbe(p, identity)
                    }
                }
            }
        } catch (e: Exception) {
            finishProbe(p, JSONObject().put("error", e.toString()))
        }
    }

    private fun finishProbe(p: Pending, identity: JSONObject) {
        pending = null
        main.removeCallbacks(settleTimeout)
        ack(p.stage, p.seq, null, gles = identity)
    }

    // Test-only observer of the host's private presenter, sampled only when initial and finish
    // are acknowledged. Each probe is isolated so a missing member records an error, not a failure.
    private fun gpuDiagnostic(stage: String): JSONObject {
        val json = JSONObject().put("elapsedRealtimeNanos", SystemClock.elapsedRealtimeNanos())
        try {
            val field = BurinHostView::class.java.getDeclaredField("gpuRenderer")
            field.isAccessible = true
            val presenter = field.get(view)
            json.put("presenter", if (presenter == null) JSONObject.NULL else describePresenter(presenter))
        } catch (e: Exception) {
            json.put("presenterError", e.toString())
        }
        json.put("eglThreads", eglThreads(stage))
        return json
    }

    private fun describePresenter(presenter: Any): JSONObject {
        val json = JSONObject().put("identity", System.identityHashCode(presenter))
        for (name in PRESENTER_MEMBERS) {
            try {
                json.put(name, when (val value = read(presenter, name)) {
                    null -> JSONObject.NULL
                    is Number, is Boolean -> value
                    else -> value.toString()
                })
            } catch (e: Exception) {
                json.put(name, "error: $e")
            }
        }
        return json
    }

    // Prefers the zero-arg Kotlin getter, then the backing field.
    private fun read(target: Any, name: String): Any? {
        val type = target.javaClass
        val getter = try {
            type.getDeclaredMethod("get" + name.replaceFirstChar { it.uppercaseChar() })
        } catch (_: NoSuchMethodException) {
            null
        }
        if (getter != null) {
            getter.isAccessible = true
            return getter.invoke(target)
        }
        val field = type.getDeclaredField(name)
        field.isAccessible = true
        return field.get(target)
    }

    // Only the host's EGL worker threads. Full stacks go to separate DIAG lines; the ACK keeps
    // the top frames so it stays within one logcat entry.
    private fun eglThreads(stage: String): JSONArray {
        val threads = JSONArray()
        try {
            for ((thread, frames) in Thread.getAllStackTraces()) {
                if (thread.name != EGL_THREAD) continue
                val stack = frames.map { it.toString() }
                @Suppress("DEPRECATION")
                val id = thread.id
                threads.put(JSONObject().put("id", id).put("state", thread.state.toString())
                    .put("alive", thread.isAlive).put("top", JSONArray(stack.take(ACK_FRAMES))))
                Log.i(TAG, "DIAG " + JSONObject().put("nonce", nonce).put("mode", mode).put("stage", stage)
                    .put("thread", id).put("state", thread.state.toString())
                    .put("stack", JSONArray(stack.take(DIAG_FRAMES).map { it.take(FRAME_CHARS) })))
            }
        } catch (e: Exception) {
            threads.put(JSONObject().put("error", e.toString()))
        }
        return threads
    }

    private companion object {
        const val TAG = "BurinAtlasRT"
        const val ACTION = "dev.burin.imageatlasruntime.STAGE"
        const val SETTLE_MS = 10_000L
        const val PALETTE_REBIND = 2
        const val PALETTE_RECOVER = 3
        const val EGL_THREAD = "Burin EGL"
        const val ACK_LIMIT = 3800
        const val ACK_FRAMES = 4
        const val DIAG_FRAMES = 24
        const val FRAME_CHARS = 120
        val PRESENTER_MEMBERS = listOf("state", "completedPresents", "uploadedImageBinding",
            "uploadedImageGen", "uploadedAtlasGen", "retiring")
    }
}
