package dev.burin.host

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapShader
import android.graphics.Paint
import android.graphics.PixelFormat
import android.graphics.Rect
import android.graphics.Shader
import android.opengl.EGL14
import android.opengl.EGLConfig
import android.opengl.EGLContext
import android.opengl.EGLDisplay
import android.opengl.EGLSurface
import android.opengl.GLES30
import android.view.Surface
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import android.view.Choreographer
import android.view.MotionEvent
import android.view.ScaleGestureDetector
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.view.WindowInsets
import android.os.Build
import android.os.Bundle
import android.view.ViewGroup
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityManager
import android.view.accessibility.AccessibilityNodeInfo
import android.view.accessibility.AccessibilityNodeProvider
import android.view.inputmethod.BaseInputConnection
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputConnection

/**
 * Thin Kotlin/JNI Android host view binding `SurfaceView` + `Choreographer` frame ticks,
 * multi-touch `MotionEvent` pointers, `ScaleGestureDetector` pinch-zoom, pan gestures,
 * `WindowInsets` (display cutouts, gesture bars, and soft-keyboard IME insets),
 * `InputConnection` UTF-8 composition/commit/delete, and Activity/View lifecycle transitions
 * to per-view native sessions in `burin_android_jni.c` (`libburin.a`).
 */
class BurinHostView(context: Context) : SurfaceView(context),
    SurfaceHolder.Callback2,
    Choreographer.FrameCallback {

    private var nativeHandle: Long = 0L
    private var ownsNativeSession: Boolean = true
    private var lastFrameNs: Long = 0L
    private var running: Boolean = false
    private var lifecycleActive = true
    private var lifecycleTerminated = false
    private var surfaceExists = false
    private var surfaceAttached = false
    private var surfaceCpuOnly = false
    private var redrawPending = true
    private var cpuFallbackPending = false
    private var eglRetireStartedNs = 0L
    private var gpuWaitElapsedNs = 0L
    private var gpuWaitSampleNs = 0L
    private var lastGpuPresentCount = 0L
    // Presenter whose stall caused the current fault. Its retirement resumes presentation.
    private var stalledRenderer: BurinGpuPresenter? = null
    /**
     * Last terminal presentation failure. Creating a new surface, replacing the session, re-attaching a
     * session whose admission was rejected, or an explicit [requestRedraw] after repair permits a retry.
     * A watchdog fault caused by a stalled EGL worker clears itself once that worker unblocks: presentation
     * resumes on the same presenter if its blocked job succeeded, otherwise once that presenter retires.
     * Failure never finishes redraw waiters on an attached surface: only a post or swap that
     * includes them, surface loss, or session loss does.
     */
    var presentationError: String? = null
        private set
    /**
     * Last non-fatal legacy synchronous redraw unavailability reason. GPU-selected
     * `surfaceRedrawNeeded` on API 26+ records unavailability here and defers to async
     * presentation, and a direct API 26+ CPU `surfaceRedrawNeeded` diagnostic call
     * whose recoverable `lockCanvas() == null` outage outlasts its 2s deadline records
     * the timeout here while keeping normal frame callbacks alive without poisoning
     * [presentationError]. On API < 26 a recoverable null canvas is retried within an
     * absolute 3s UI safety budget; exhausting it is recorded here the same way, and
     * frame callbacks keep retrying until a post clears it.
     */
    var legacyRedrawError: String? = null
        private set

    private fun requiresSyncRedrawCpu(): Boolean {
        return Build.VERSION.SDK_INT < Build.VERSION_CODES.O
    }

    private fun isSurfaceCpuOnly(): Boolean {
        return surfaceCpuOnly || requiresSyncRedrawCpu()
    }

    private fun markRedrawPending() {
        redrawPending = true
    }

    private fun clearGpuWaitState() {
        gpuWaitElapsedNs = 0L
        gpuWaitSampleNs = 0L
        lastGpuPresentCount = gpuRenderer?.completedPresents ?: 0L
    }

    private fun pauseGpuWait() {
        if (gpuWaitSampleNs != 0L) {
            gpuWaitElapsedNs += (System.nanoTime() - gpuWaitSampleNs).coerceAtLeast(0L)
            gpuWaitSampleNs = 0L
        }
    }

    private fun clearRecoveryState() {
        cpuFallbackPending = false
        eglRetireStartedNs = 0L
        clearGpuWaitState()
        stalledRenderer = null
        presentationError = null
        legacyRedrawError = null
    }

    private fun trackGpuWaitExpired(): Boolean {
        val now = System.nanoTime()
        if (gpuWaitSampleNs == 0L) {
            gpuWaitSampleNs = now
        } else {
            gpuWaitElapsedNs += (now - gpuWaitSampleNs).coerceAtLeast(0L)
            gpuWaitSampleNs = now
        }
        return gpuWaitElapsedNs >= TimeUnit.SECONDS.toNanos(2)
    }

    /**
     * Re-present retained content on the next active tick (view thread).
     * When presentation previously stopped on a fatal error and the caller repaired
     * native state without resizing, an explicit call clears recovery state and
     * retries on the existing admitted surface. A session whose admission was
     * rejected retries it at the latest observed geometry. If a rejected resize
     * left the accepted viewport behind the surface, the latest observed geometry
     * must be accepted first; presentation never resumes at the smaller viewport.
     */
    fun requestRedraw() {
        markRedrawPending()
        if (presentationError == null) return
        val handle = nativeHandle
        if (!surfaceExists || lifecycleTerminated || holder.surface?.isValid != true) return
        if (!surfaceAttached) {
            // A view-owned session whose creation failed is created again. A
            // borrowed session not provided yet, or an explicitly removed one,
            // is never fabricated.
            if (handle != 0L || (ownsNativeSession && !sessionRemoved)) admitSurface()
            return
        }
        if (handle == 0L) return
        if (!resizeToObservedViewport(handle)) return
        if (isSurfaceCpuOnly() && nativeIsGpuMode(handle) == 1 &&
            (nativeSetGpuMode(handle, false) != 0 || nativeIsGpuMode(handle) == 1)
        ) return
        clearRecoveryState()
        if (lifecycleActive && !running) {
            running = true
            lastFrameNs = System.nanoTime()
            Choreographer.getInstance().postFrameCallback(this)
        }
    }

    // Resizes the attached session to the latest observed surface geometry if a
    // rejected resize left the accepted viewport behind it. Accepted geometry
    // changes only when native accepts.
    private fun resizeToObservedViewport(handle: Long): Boolean {
        if (observedPxWidth == surfacePxWidth && observedPxHeight == surfacePxHeight &&
            observedDpr == surfaceDpr) return true
        val logicalW = (observedPxWidth / observedDpr).toInt().coerceAtLeast(1)
        val logicalH = (observedPxHeight / observedDpr).toInt().coerceAtLeast(1)
        val orientation = if (observedPxWidth > observedPxHeight) 1 else 0
        if (nativeResize(handle, logicalW, logicalH, observedDpr, orientation) != 0) return false
        surfacePxWidth = observedPxWidth
        surfacePxHeight = observedPxHeight
        fbWidth = logicalW
        fbHeight = logicalH
        surfaceDpr = observedDpr
        return true
    }

    private val redrawCompletions = BurinRedrawCompletions()

    override fun surfaceRedrawNeededAsync(holder: SurfaceHolder, drawingFinished: Runnable) {
        if (!surfaceExists || !holder.surface.isValid || lifecycleTerminated ||
            (nativeHandle == 0L && sessionRemoved)) {
            drawingFinished.run() // No session can ever present to this surface.
            return
        }
        // Paused, faulted or not yet admitted surfaces still owe the framework a
        // frame. Only a presentation that includes these waiters, or surface or
        // session loss, completes them.
        redrawCompletions.request(drawingFinished)
        markRedrawPending()
    }

    // Callback2 acknowledges a synchronous redraw on return.
    // - Android API < 26 lacks surfaceRedrawNeededAsync, so those surfaces are
    //   admitted in CPU mode for their entire surface lifetime BEFORE EGL
    //   ownership (explicitly rejecting if CPU mode is unavailable) and never
    //   mix CPU and EGL producers on one Surface.
    // - On API < 26, returning from surfaceRedrawNeeded tells the framework a
    //   frame has been posted; there is no async completion Runnable or
    //   deferral contract. While the session and Surface remain valid and
    //   lockCanvas() transiently returns null, surfaceRedrawNeeded keeps
    //   retrying synchronously with capped backoff, so outages shorter than
    //   the budget below still post before returning. Terminal failures
    //   (native framebuffer copy failure, lock/post surface exceptions, native
    //   frame step failure, surface invalidation, or thread interruption)
    //   still abort immediately.
    // - UI safety budget of Callback2 (API < 26): Android invokes
    //   surfaceRedrawNeeded synchronously on the main/UI thread, where
    //   surfaceDestroyed, onLifecycle and Choreographer cannot run. Retrying
    //   is therefore bounded by an absolute 3s budget measured from entry.
    //   Exhausting it with a still-valid live session is not fatal: it records
    //   legacyRedrawError, keeps damage pending, leaves redraw waiters
    //   uncompleted (no frame was posted), and schedules one Choreographer
    //   retry as API 26+ does. doFrame keeps retrying the null canvas and only
    //   a successful post clears legacyRedrawError and completes waiters. The
    //   platform still treats the return as completion; that cannot be avoided
    //   on API < 26: Android 7.1.2 SurfaceView calls finishDrawing in a finally
    //   block right after the synchronous callback
    //   (https://github.com/aosp-mirror/platform_frameworks_base/blob/android-7.1.2_r39/core/java/android/view/SurfaceView.java#L592-L605),
    //   so during a permanent null canvas the bound avoids an indefinite UI
    //   wait and automatic frame retries continue instead.
    // - On API 26+, Android's normal path is surfaceRedrawNeededAsync. Direct
    //   diagnostic calls to surfaceRedrawNeeded on API 26+ preserve GPU mode
    //   (recording synchronous unavailability in legacyRedrawError without
    //   touching EGL or lockCanvas, and deferring to normal async presentation),
    //   while CPU-selected direct diagnostic calls bound recoverable null-canvas
    //   waiting at 2s, record legacyRedrawError, preserve pending damage and
    //   async completions, and resume normal Choreographer callbacks without
    //   poisoning presentationError.
    // - CPU-selected sessions may post synchronously only after any predecessor
    //   EGL owner has safely retired and CPU framebuffer admission is valid.
    // - Watchdogs bound view-side waiting and failure reporting, not native
    //   driver teardown: a genuinely stuck existing native swap can still
    //   require surfaceDestroyed/destroy lifecycle teardown to wait for EGL
    //   ownership before returning. No fault finishes redraw waiters on an
    //   attached surface. A fault caused by a stalled EGL owner clears itself
    //   once that owner retires; see presentationError.
    override fun surfaceRedrawNeeded(holder: SurfaceHolder) {
        markRedrawPending()
        val handle = nativeHandle
        val mustCompleteSync = requiresSyncRedrawCpu()
        val start = System.nanoTime()
        val deadline = start + TimeUnit.SECONDS.toNanos(2)
        val presentDeadline = if (mustCompleteSync) start + TimeUnit.SECONDS.toNanos(3) else deadline
        fun sessionLive() = running && lifecycleActive && surfaceExists && surfaceAttached &&
            presentationError == null && nativeHandle == handle && holder.surface.isValid
        fun liveWithinDeadline() = sessionLive() && !Thread.currentThread().isInterrupted && System.nanoTime() < deadline
        fun canContinuePresent() = sessionLive() && !Thread.currentThread().isInterrupted &&
            System.nanoTime() < presentDeadline
        fun abortFatal() {
            if (Thread.currentThread().isInterrupted) {
                failPresentation("Legacy redraw interrupted")
            } else if (nativeHandle == handle && surfaceExists && surfaceAttached &&
                running && lifecycleActive && presentationError == null && !holder.surface.isValid
            ) {
                failPresentation("Presentation surface became invalid")
            }
        }
        if (Thread.currentThread().isInterrupted) {
            failPresentation("Legacy redraw interrupted")
            return
        }
        if (handle == 0L || !sessionLive()) {
            if (handle != 0L) abortFatal()
            return
        }

        if (nativeStepFrame(handle, 0L) < 0) {
            failPresentation("Legacy frame preparation failed")
            return
        }
        if (cpuFallbackPending && nativeIsGpuMode(handle) == 1) {
            failPresentation("Application selected GPU again before CPU fallback was presented")
            return
        }
        redrawPending = nativeTakeDamage(handle, redrawPending)
        // on_frame can select either renderer. Decide after stepping rather than
        // from the mode before the callback.
        if (nativeIsGpuMode(handle) == 1) {
            if (!isSurfaceCpuOnly()) {
                legacyRedrawError = "Synchronous legacy redraw is unavailable in GPU mode; deferred to async presentation"
                markRedrawPending()
                return
            }
            if (!fallbackToCpu(handle, "Synchronous redraw on Android API < 26 requires CPU mode, which was rejected")) {
                return
            }
            if (nativeStepFrame(handle, 0L) < 0) {
                failPresentation("Legacy frame preparation failed")
                return
            }
            if (nativeIsGpuMode(handle) == 1) {
                failPresentation("Application selected GPU again before CPU fallback was presented")
                return
            }
            redrawPending = nativeTakeDamage(handle, redrawPending)
        }

        val predecessor = gpuRenderer
        if (predecessor != null) {
            var retired = predecessor.retireWithin(0)
            while (!retired && liveWithinDeadline()) {
                retired = predecessor.retireWithin(100)
            }
            if (!retired) {
                if (sessionLive() && !Thread.currentThread().isInterrupted && System.nanoTime() >= deadline) {
                    failPresentation("Legacy redraw watchdog expired")
                    stalledRenderer = predecessor
                } else {
                    abortFatal()
                }
                return
            }
            gpuRenderer = null
        }
        eglRetireStartedNs = 0L
        clearGpuWaitState()
        val completion = redrawCompletions.snapshot()
        var retryDelayMs = 1L
        while (canContinuePresent()) {
            when (presentCurrentFramebufferResult(handle)) {
                BurinCpuPresentResult.POSTED -> {
                    redrawPending = false
                    cpuFallbackPending = false
                    legacyRedrawError = null
                    redrawCompletions.presented(completion)
                    return
                }
                BurinCpuPresentResult.NATIVE_COPY_FAILED -> {
                    failPresentation("Native CPU framebuffer copy failed")
                    return
                }
                BurinCpuPresentResult.SURFACE_ERROR -> {
                    failPresentation(
                        if (!holder.surface.isValid) "Presentation surface became invalid"
                        else "Legacy CPU surface presentation failed"
                    )
                    return
                }
                BurinCpuPresentResult.CANVAS_UNAVAILABLE -> {
                    if (!canContinuePresent()) break
                    val remainingNs = presentDeadline - System.nanoTime()
                    if (remainingNs <= 0L) break
                    val remainingMs = (remainingNs + 999_999L) / 1_000_000L
                    try {
                        Thread.sleep(retryDelayMs.coerceAtMost(remainingMs))
                    } catch (_: InterruptedException) {
                        Thread.currentThread().interrupt()
                        break
                    }
                    retryDelayMs = (retryDelayMs * 2L).coerceAtMost(16L)
                }
            }
        }
        if (Thread.currentThread().isInterrupted || !sessionLive()) {
            abortFatal()
            return
        }
        // Nothing was posted, but the session and surface are still live: a null
        // canvas is recoverable. Keep the damage and the waiters for a real post
        // and let one frame callback keep retrying.
        legacyRedrawError = if (mustCompleteSync) {
            "Legacy CPU synchronous redraw exceeded its 3s UI safety budget; deferred to frame callbacks"
        } else {
            "Legacy CPU synchronous redraw timed out; deferred to frame callbacks"
        }
        markRedrawPending()
        Choreographer.getInstance().removeFrameCallback(this)
        Choreographer.getInstance().postFrameCallback(this)
    }

    private var cumulativePinchScale: Float = 1.0f

    private var fbWidth: Int = 1
    private var fbHeight: Int = 1

    private var hasCachedInsets: Boolean = false
    private var cachedSafeTop: Float = 0f
    private var cachedSafeRight: Float = 0f
    private var cachedSafeBottom: Float = 0f
    private var cachedSafeLeft: Float = 0f
    private var cachedImeBottom: Float = 0f
    private var cachedImeVisible: Int = 0

    private var presentPixels: IntArray = IntArray(0)
    private var presentBitmap: Bitmap? = null
    private val presentDims = IntArray(2)
    private val pixelPaint = Paint().apply { isFilterBitmap = false }

    /**
     * Opt-in flag requesting GLES3 GPU instanced mode when this view creates its own session
     * (CPU FB remains the default). It is read only at that creation: native may still select
     * CPU, and sessions supplied through [attachNativeSession] keep the mode native selected.
     */
    var preferGpuInstanced: Boolean = false

    private var gpuRenderer: BurinGpuPresenter? = null
    private var systemFontsLoaded: Boolean = false
    private var instanceBuffer: ByteBuffer = ByteBuffer.allocateDirect(4096 * INSTANCE_STRIDE_BYTES).order(ByteOrder.nativeOrder())
    private val atlasBuffer: ByteBuffer = ByteBuffer.allocateDirect(1024 * 1024).order(ByteOrder.nativeOrder())
    private val atlasMeta = IntArray(3)
    // Allocated on the first bound image atlas. Written only while the EGL worker is idle (READY)
    // and any predecessor presenter has released, so no queued upload can still read it.
    private var imageAtlasBuffer: ByteBuffer? = null
    private val imageAtlasMeta = IntArray(4)
    // Binding requested before the view created its own session; applied once on creation.
    private var pendingImageAtlas: Long = 0L
    // Non-zero atlas this view bound to the current session, with the native serial of that bind.
    // An embedder session outlives the view's use of it, and surface detach keeps its binding, so
    // it is unbound when relinquished, unless the embedder or another view has rebound it since.
    private var installedImageAtlas: Long = 0L
    private var installedImageBinding: Long = 0L
    private var surfacePxWidth: Int = 1
    private var surfacePxHeight: Int = 1
    private var surfaceDpr: Float = 1f
    // The embedder explicitly removed its session. Until another is attached,
    // the surface has no future presentation, unlike a borrowed session that
    // has not been provided yet.
    private var sessionRemoved = false
    // Latest valid geometry the OS delivered for the current surface, with the
    // density of that event, whether or not any session accepted it. A
    // rejection leaves it ahead of the accepted
    // surfacePxWidth/surfacePxHeight/surfaceDpr, which only matter while attached.
    private var observedPxWidth: Int = 1
    private var observedPxHeight: Int = 1
    private var observedDpr: Float = 1f
    private data class A11yVirtualBinding(val actionId: Long, val generation: Long)

    private var lastA11yGen: Long = 0L
    private var lastA11yContentHash: Long = 0L
    private var a11yBindingGen: Long = 0L
    private var nextA11yVirtualId: Int = 1
    private val a11yActionToVirtual = HashMap<Long, Int>()
    private val a11yVirtualToBinding = HashMap<Int, A11yVirtualBinding>()
    private var a11yFocusedVirtualId: Int = View.NO_ID
    private var hoveredVirtualId: Int = View.NO_ID
    private val a11yMeta = IntArray(8)
    private val screenLoc = IntArray(2)
    private var a11yProvider: AccessibilityNodeProvider? = null

    private val scaleDetector = ScaleGestureDetector(
        context,
        object : ScaleGestureDetector.SimpleOnScaleGestureListener() {
            override fun onScaleBegin(detector: ScaleGestureDetector): Boolean {
                val handle = nativeHandle
                if (handle == 0L) return false
                val dpr = resources.displayMetrics.density.coerceAtLeast(1.0f)
                cumulativePinchScale = 1.0f
                nativeOnPinch(handle, 0, detector.focusX / dpr, detector.focusY / dpr, cumulativePinchScale, 0f)
                return true
            }

            override fun onScale(detector: ScaleGestureDetector): Boolean {
                val handle = nativeHandle
                if (handle == 0L) return false
                val dpr = resources.displayMetrics.density.coerceAtLeast(1.0f)
                val step = detector.scaleFactor
                if (step.isFinite() && step > 0f) {
                    cumulativePinchScale *= step
                }
                nativeOnPinch(handle, 1, detector.focusX / dpr, detector.focusY / dpr, cumulativePinchScale, 0f)
                return true
            }

            override fun onScaleEnd(detector: ScaleGestureDetector) {
                val handle = nativeHandle
                if (handle == 0L) return
                val dpr = resources.displayMetrics.density.coerceAtLeast(1.0f)
                nativeOnPinch(handle, 2, detector.focusX / dpr, detector.focusY / dpr, cumulativePinchScale, 0f)
            }
        }
    )

    init {
        // Some surfaces default to RGB565, which quantizes the RGBA8 backing store.
        holder.setFormat(PixelFormat.RGBA_8888)
        holder.addCallback(this)
        isFocusable = true
        isFocusableInTouchMode = true
        setOnApplyWindowInsetsListener { _: View, insets: WindowInsets ->
            val dpr = resources.displayMetrics.density.coerceAtLeast(1.0f)
            val sys = insets.getInsets(WindowInsets.Type.systemBars() or WindowInsets.Type.displayCutout())
            val ime = insets.getInsets(WindowInsets.Type.ime())
            val imeVisible = if (insets.isVisible(WindowInsets.Type.ime())) 1 else 0

            cachedSafeTop = sys.top / dpr
            cachedSafeRight = sys.right / dpr
            cachedSafeBottom = sys.bottom / dpr
            cachedSafeLeft = sys.left / dpr
            cachedImeBottom = ime.bottom / dpr
            cachedImeVisible = imeVisible
            hasCachedInsets = true

            val handle = nativeHandle
            if (handle != 0L) {
                nativeSetWindowInsets(
                    handle,
                    cachedSafeTop,
                    cachedSafeRight,
                    cachedSafeBottom,
                    cachedSafeLeft,
                    cachedImeBottom,
                    cachedImeVisible
                )
            }
            insets
        }
    }

    /**
     * Attaches an embedder-created `BurinAndroidSession*` native handle (created via
     * `burin_android_session_create(&cfg, &cb)`) to this view before or during surface setup.
     * Attaching `0L` with a previous session is an explicit final removal. Re-attaching the
     * current handle is idempotent unless its admission to the live surface was rejected,
     * which it then retries. The session is presented in the mode native selected for it;
     * [preferGpuInstanced] does not apply, and only API < 26 surfaces force CPU.
     */
    fun attachNativeSession(sessionHandle: Long, takeOwnership: Boolean = false) {
        val prev = nativeHandle
        val liveSurface = surfaceExists && holder.surface?.isValid == true
        if (prev != sessionHandle) {
            clearRecoveryState()
            // The surface still exists. Its redraw waiters belong to the next
            // session frame, while an old in-flight swap must not finish them.
            if (sessionHandle != 0L && liveSurface && !lifecycleTerminated) redrawCompletions.invalidate()
            else redrawCompletions.cancel()
            if (prev != 0L) {
                if (ownsNativeSession) {
                    nativeDestroy(prev)
                } else {
                    if (installedImageAtlas != 0L) nativeReleaseImageAtlas(prev, installedImageAtlas, installedImageBinding)
                    if (surfaceAttached) nativeSurfaceDetach(prev)
                }
            }
            installedImageAtlas = 0L
            installedImageBinding = 0L
            surfaceAttached = false
            // Atlas generation numbers belong to one native session.
            gpuRenderer?.retire()
            systemFontsLoaded = false
            pendingImageAtlas = 0L
            resetA11yProjectionState(notify = prev != 0L || sessionHandle != 0L)
        }
        sessionRemoved = sessionHandle == 0L && (prev != 0L || sessionRemoved)
        nativeHandle = sessionHandle
        ownsNativeSession = takeOwnership
        markRedrawPending()
        if (sessionHandle == 0L || !liveSurface) {
            running = false
            Choreographer.getInstance().removeFrameCallback(this)
            return
        }
        // A new session has never seen this surface, and the same one retries
        // a rejected admission without waiting for another surface event.
        if (!surfaceAttached) admitSurface()
    }

    /**
     * Returns the current per-view `BurinAndroidSession*` native pointer (or `0L` if not yet created).
     */
    fun getNativeSessionHandle(): Long = nativeHandle

    private fun ensureNativeSession(logicalW: Int, logicalH: Int, dpr: Float): Long {
        if (nativeHandle == 0L) {
            nativeHandle = nativeCreateWithMode(logicalW, logicalH, dpr, preferGpuInstanced && !requiresSyncRedrawCpu())
            ownsNativeSession = true
            if (nativeHandle != 0L && pendingImageAtlas != 0L) {
                val binding = nativeBindImageAtlas(nativeHandle, pendingImageAtlas)
                if (binding > 0L) {
                    installedImageAtlas = pendingImageAtlas
                    installedImageBinding = binding
                }
                pendingImageAtlas = 0L
            }
        }
        return nativeHandle
    }

    // Records the latest valid geometry the OS delivered for the current
    // surface, with the density of that event, whether or not any session
    // accepts it.
    private fun observeSurface(pxWidth: Int, pxHeight: Int) {
        observedPxWidth = pxWidth.coerceAtLeast(1)
        observedPxHeight = pxHeight.coerceAtLeast(1)
        observedDpr = resources.displayMetrics.density.coerceAtLeast(1.0f)
    }

    // The only admission path: attaches the current session, creating a
    // view-owned one if needed, to the live surface at the latest observed
    // geometry. Accepted geometry changes only when native accepts, so a
    // rejection leaves nothing stale and a later surface event, replacement,
    // same-handle attach or requestRedraw retries it.
    private fun admitSurface() {
        val dpr = observedDpr
        val logicalW = (observedPxWidth / dpr).toInt().coerceAtLeast(1)
        val logicalH = (observedPxHeight / dpr).toInt().coerceAtLeast(1)
        val cpuOnly = isSurfaceCpuOnly()
        val handle = if (nativeHandle != 0L || !ownsNativeSession) nativeHandle
            else ensureNativeSession(logicalW, logicalH, dpr)
        if (handle == 0L) {
            // A borrowed session not provided yet is admitted when it is attached.
            if (ownsNativeSession) failPresentation("Native surface session creation failed")
            return
        }

        if (nativeSurfaceAttach(handle, logicalW, logicalH, dpr) < 0) {
            failPresentation("Native surface attachment was rejected")
            return
        }
        if (cpuOnly && nativeIsGpuMode(handle) == 1 &&
            (nativeSetGpuMode(handle, false) != 0 || nativeIsGpuMode(handle) == 1)
        ) {
            nativeSurfaceDetach(handle)
            failPresentation("Synchronous redraw on Android API < 26 requires CPU mode, which was rejected")
            return
        }
        clearRecoveryState()
        // Frames in flight belong to another session or viewport.
        redrawCompletions.invalidate()
        surfaceAttached = true
        fbWidth = logicalW
        fbHeight = logicalH
        surfaceDpr = dpr
        surfacePxWidth = observedPxWidth
        surfacePxHeight = observedPxHeight

        if (ownsNativeSession && !systemFontsLoaded) {
            nativeLoadSystemFonts(handle)
            systemFontsLoaded = true
        }
        // Native owns the mode: preferGpuInstanced only requested it at view-owned creation,
        // and switching a CPU session here would release the framebuffer its first frame draws.
        val wantGpu = !cpuOnly && nativeIsGpuMode(handle) == 1
        // A retiring predecessor still owns EGL. doFrame creates the presenter once it retires.
        if (wantGpu && gpuRenderer == null) {
            if (!initGpuRenderer(handle, holder.surface)) {
                if (!fallbackToCpu(handle)) return
            }
        }

        if (hasCachedInsets) {
            nativeSetWindowInsets(
                handle,
                cachedSafeTop,
                cachedSafeRight,
                cachedSafeBottom,
                cachedSafeLeft,
                cachedImeBottom,
                cachedImeVisible
            )
        }
        markRedrawPending()
        if (lifecycleActive && !lifecycleTerminated && !running) {
            running = true
            lastFrameNs = System.nanoTime()
            Choreographer.getInstance().postFrameCallback(this)
        }
    }

    override fun surfaceCreated(holder: SurfaceHolder) {
        clearRecoveryState()
        surfaceExists = true
        surfaceAttached = false
        surfaceCpuOnly = requiresSyncRedrawCpu()
        // A presenter of an earlier Surface can never draw to this one.
        gpuRenderer?.release()
        gpuRenderer = null
        observeSurface(width, height)
        admitSurface()
    }

    override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {
        if (!surfaceExists || !holder.surface.isValid) return
        // Recorded even when no session accepts it, for the next one to attach at.
        observeSurface(width, height)
        if (!surfaceAttached) {
            admitSurface()
            return
        }
        val dpr = observedDpr
        val handle = nativeHandle
        if (handle == 0L) return
        val logicalW = (width / dpr).toInt().coerceAtLeast(1)
        val logicalH = (height / dpr).toInt().coerceAtLeast(1)
        val orientation = if (width > height) 1 else 0
        // Frames in flight show the accepted viewport. They cannot answer
        // redraws of a different one, even once native accepts it.
        if (observedPxWidth != surfacePxWidth || observedPxHeight != surfacePxHeight ||
            observedDpr != surfaceDpr) redrawCompletions.invalidate()
        if (nativeResize(handle, logicalW, logicalH, dpr, orientation) != 0) {
            // Frames already in flight show the old viewport and cannot answer
            // redraws of this one.
            redrawCompletions.invalidate()
            failPresentation("Native surface resize was rejected")
            return
        }
        if (isSurfaceCpuOnly() && nativeIsGpuMode(handle) == 1 &&
            (nativeSetGpuMode(handle, false) != 0 || nativeIsGpuMode(handle) == 1)
        ) {
            failPresentation("Synchronous redraw on Android API < 26 requires CPU mode, which was rejected")
            return
        }
        surfacePxWidth = width.coerceAtLeast(1)
        surfacePxHeight = height.coerceAtLeast(1)
        fbWidth = logicalW
        fbHeight = logicalH
        surfaceDpr = dpr
        val retry = presentationError != null
        if (retry) clearRecoveryState()
        else cpuFallbackPending = false
        markRedrawPending()
        if (retry && lifecycleActive && !lifecycleTerminated && surfaceAttached && !running) {
            running = true
            lastFrameNs = System.nanoTime()
            Choreographer.getInstance().postFrameCallback(this)
        }
    }

    override fun surfaceDestroyed(holder: SurfaceHolder) {
        val wasAttached = surfaceAttached
        surfaceExists = false
        surfaceAttached = false
        surfaceCpuOnly = false
        running = false
        eglRetireStartedNs = 0L
        clearGpuWaitState()
        // Surface loss releases every waiter. Late swap results no longer match.
        redrawCompletions.cancel()
        Choreographer.getInstance().removeFrameCallback(this)
        gpuRenderer?.release()
        gpuRenderer = null
        pixelPaint.shader = null
        presentBitmap?.recycle()
        presentBitmap = null
        val handle = nativeHandle
        // A session whose admission was rejected holds nothing to detach.
        if (handle != 0L && wasAttached) {
            nativeSurfaceDetach(handle)
        }
    }

    override fun onDetachedFromWindow() {
        destroy()
        super.onDetachedFromWindow()
    }

    fun destroy() {
        val wasAttached = surfaceAttached
        surfaceExists = false
        surfaceAttached = false
        surfaceCpuOnly = false
        running = false
        eglRetireStartedNs = 0L
        clearGpuWaitState()
        redrawCompletions.cancel()
        Choreographer.getInstance().removeFrameCallback(this)
        gpuRenderer?.release()
        gpuRenderer = null
        pixelPaint.shader = null
        presentBitmap?.recycle()
        presentBitmap = null
        systemFontsLoaded = false
        pendingImageAtlas = 0L
        resetA11yProjectionState(notify = false)
        val handle = nativeHandle
        if (handle != 0L) {
            nativeHandle = 0L
            if (ownsNativeSession) {
                nativeDestroy(handle)
            } else {
                if (installedImageAtlas != 0L) nativeReleaseImageAtlas(handle, installedImageAtlas, installedImageBinding)
                if (wasAttached) nativeSurfaceDetach(handle)
            }
        }
        installedImageAtlas = 0L
        installedImageBinding = 0L
    }

    fun onLifecycle(lifecycleState: Int) {
        if (lifecycleState == LIFECYCLE_TERMINATED) lifecycleTerminated = true
        else if (lifecycleState == LIFECYCLE_FOREGROUND) lifecycleTerminated = false
        if (lifecycleState == LIFECYCLE_BACKGROUND || lifecycleState == LIFECYCLE_TERMINATED) lifecycleActive = false
        else if (lifecycleState == LIFECYCLE_FOREGROUND) lifecycleActive = true
        if (lifecycleState == LIFECYCLE_FOREGROUND) markRedrawPending()
        val handle = nativeHandle
        if (handle != 0L) {
            nativeOnLifecycle(handle, lifecycleState)
        }
        if (lifecycleState == LIFECYCLE_BACKGROUND || lifecycleState == LIFECYCLE_TERMINATED) {
            eglRetireStartedNs = 0L
            if (lifecycleState == LIFECYCLE_BACKGROUND) pauseGpuWait()
            else clearGpuWaitState()
            running = false
            if (lifecycleState == LIFECYCLE_TERMINATED) redrawCompletions.cancel()
            Choreographer.getInstance().removeFrameCallback(this)
        } else if (handle != 0L && surfaceExists && surfaceAttached && presentationError == null &&
            isSurfaceCpuOnly() && nativeIsGpuMode(handle) == 1 &&
            (nativeSetGpuMode(handle, false) != 0 || nativeIsGpuMode(handle) == 1)
        ) {
            failPresentation("Synchronous redraw on Android API < 26 requires CPU mode, which was rejected")
        } else if (lifecycleState == LIFECYCLE_FOREGROUND && !running && surfaceExists && surfaceAttached &&
            presentationError == null && holder.surface?.isValid == true && handle != 0L) {
            running = true
            lastFrameNs = System.nanoTime()
            Choreographer.getInstance().postFrameCallback(this)
        }
    }

    fun onPan(
        phase: Int,
        fingerCount: Int,
        translationX: Float,
        translationY: Float,
        velocityX: Float,
        velocityY: Float
    ): Int {
        val handle = nativeHandle
        if (handle == 0L) return -1
        return nativeOnPan(handle, phase, fingerCount, translationX, translationY, velocityX, velocityY)
    }

    override fun doFrame(frameTimeNanos: Long) {
        val handle = nativeHandle
        if (!running || !lifecycleActive || !surfaceExists || !surfaceAttached ||
            presentationError != null || handle == 0L) return
        val dtNs = (frameTimeNanos - lastFrameNs).coerceIn(0L, 100_000_000L)
        lastFrameNs = frameTimeNanos
        // Keep polling live embedders, springs and accessibility. Only output
        // work is conditional, including the tick on which a spring settles.
        if (!holder.surface.isValid) {
            failPresentation("Presentation surface became invalid")
            return
        }
        val stepped = nativeStepFrame(handle, dtNs)
        if (stepped < 0) {
            failPresentation("Native frame preparation failed")
            return
        }
        if (cpuFallbackPending && nativeIsGpuMode(handle) == 1) {
            failPresentation("Application selected GPU again before CPU fallback was presented")
            return
        }
        redrawPending = nativeTakeDamage(handle, redrawPending)
        val a11yGen = nativeA11yGetGeneration(handle)
        val a11yHash = nativeA11yGetContentHash(handle)
        if (a11yGen != lastA11yGen || a11yHash != lastA11yContentHash) {
            if (a11yGen != a11yBindingGen) {
                retireA11yVirtualBindings(a11yGen)
            }
            lastA11yGen = a11yGen
            lastA11yContentHash = a11yHash
            sendAccessibilityEvent(AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED)
        }
        val surface = holder.surface
        if (surface != null && surface.isValid) {
            val nativeGpu = nativeIsGpuMode(handle) == 1
            if (nativeGpu && isSurfaceCpuOnly()) {
                clearGpuWaitState()
                if (!fallbackToCpu(handle, "Synchronous redraw on Android API < 26 requires CPU mode, which was rejected")) {
                    return
                }
            } else if (nativeGpu && gpuRenderer?.retiring != true) {
                eglRetireStartedNs = 0L
                if (gpuRenderer == null && !initGpuRenderer(handle, surface)) {
                    clearGpuWaitState()
                    if (!fallbackToCpu(handle)) return
                }
                val renderer = gpuRenderer
                if (renderer != null && nativeIsGpuMode(handle) == 1) {
                    val presents = renderer.completedPresents
                    if (presents != lastGpuPresentCount) {
                        lastGpuPresentCount = presents
                        gpuWaitElapsedNs = 0L
                        gpuWaitSampleNs = 0L
                    }
                    val waitingBefore = renderer.state != BurinGles3Renderer.Admission.FAILED &&
                        (redrawPending || renderer.needsAttention ||
                            renderer.state == BurinGles3Renderer.Admission.BUSY ||
                            redrawCompletions.hasPending())
                    var expired = waitingBefore && trackGpuWaitExpired()
                    // Admission snapshot for the expiry decision, read before the count: the
                    // worker counts a swap before publishing its end, so a settled admission is
                    // never paired with a stale count. Only this thread starts jobs, so a
                    // settled snapshot stays current; a BUSY one is resolved by onUnstalled.
                    var admission = BurinGles3Renderer.Admission.BUSY
                    if (expired) {
                        admission = renderer.state
                        // The worker may have completed a swap since the sample above:
                        // that is progress under a fresh budget, not a stall.
                        val latest = renderer.completedPresents
                        if (latest != lastGpuPresentCount) {
                            lastGpuPresentCount = latest
                            gpuWaitElapsedNs = 0L
                            gpuWaitSampleNs = 0L
                            expired = false
                        }
                    }
                    if (expired && redrawPending && !renderer.needsAttention &&
                        admission == BurinGles3Renderer.Admission.READY) {
                        // Admission just turned READY without a fence retry: submit
                        // now under a fresh budget instead of retiring a healthy presenter.
                        clearGpuWaitState()
                    } else if (expired) {
                        // Report the fault now, keeping every waiter. A presenter
                        // blocked in init or swap keeps its EGL context: once that
                        // job succeeds, presentation resumes on it, so a driver that
                        // compiles pipelines on first use (software GLES takes many
                        // seconds) is not sent back to a cold start. A failed job
                        // retires it first. One idle without progress is an
                        // outage that needs a new surface, session or requestRedraw.
                        val stalled = admission == BurinGles3Renderer.Admission.BUSY
                        if (!stalled && renderer.retire()) gpuRenderer = null
                        clearGpuWaitState()
                        failPresentation("GPU presentation watchdog expired")
                        if (stalled) {
                            stalledRenderer = renderer
                            renderer.onUnstalled { post { rendererUnstalled(renderer) } }
                        }
                        return
                    }
                    if (redrawPending || renderer.needsAttention) {
                        if (!presentGpuInstanced(handle, renderer)) {
                            redrawPending = true
                            clearGpuWaitState()
                            if (!fallbackToCpu(handle)) return
                        }
                    }
                    if (gpuRenderer === renderer && !renderer.retiring && nativeIsGpuMode(handle) == 1) {
                        val waitingAfter = renderer.state != BurinGles3Renderer.Admission.FAILED &&
                            (redrawPending || renderer.needsAttention ||
                                renderer.state == BurinGles3Renderer.Admission.BUSY ||
                                redrawCompletions.hasPending())
                        if (waitingAfter) {
                            if (gpuWaitSampleNs == 0L) gpuWaitSampleNs = System.nanoTime()
                        } else {
                            gpuWaitElapsedNs = 0L
                            gpuWaitSampleNs = 0L
                        }
                    }
                }
            } else if (gpuRenderer?.retire() != false) {
                // Never lock the CPU canvas while EGL still owns this surface.
                gpuRenderer = null
                eglRetireStartedNs = 0L
                clearGpuWaitState()
                if (!nativeGpu && redrawPending) {
                    // Retain damage and completion tickets across valid CPU-post outages.
                    val completion = redrawCompletions.snapshot()
                    when (presentCurrentFramebufferResult(handle)) {
                        BurinCpuPresentResult.POSTED -> {
                            redrawPending = false
                            cpuFallbackPending = false
                            legacyRedrawError = null
                            redrawCompletions.presented(completion)
                        }
                        // A null canvas is a recoverable outage: retry on the next tick.
                        BurinCpuPresentResult.CANVAS_UNAVAILABLE -> Unit
                        // Explicit faults stop retrying. Damage and waiters stay
                        // pending for requestRedraw, a new surface or session loss.
                        BurinCpuPresentResult.NATIVE_COPY_FAILED -> {
                            failPresentation("Native CPU framebuffer copy failed")
                            return
                        }
                        BurinCpuPresentResult.SURFACE_ERROR -> {
                            failPresentation(
                                if (!surface.isValid) "Presentation surface became invalid"
                                else "CPU surface presentation failed"
                            )
                            return
                        }
                    }
                }
            } else {
                clearGpuWaitState()
                if (eglRetireStartedNs == 0L) eglRetireStartedNs = System.nanoTime()
                if (System.nanoTime() - eglRetireStartedNs >= TimeUnit.SECONDS.toNanos(2)) {
                    failPresentation("EGL retirement watchdog expired")
                    stalledRenderer = gpuRenderer
                    return
                }
            }
        }
        if (running) Choreographer.getInstance().postFrameCallback(this)
    }

    fun replayCommandLog(wireBytes: ByteArray, outSummary: LongArray? = null): Int {
        val handle = nativeHandle
        if (handle == 0L) return -1
        return nativeReplayCommandLog(handle, wireBytes, outSummary)
    }

    fun loadTtf(weight: Int, ttfBytes: ByteArray): Int {
        val handle = nativeHandle
        if (handle == 0L || ttfBytes.isEmpty()) return -1
        return nativeLoadTtf(handle, weight, ttfBytes)
    }

    /**
     * Binds a caller-owned `BurinImageAtlasHandle*` (`0L` unbinds) to the current native session,
     * which borrows it and never destroys it. Mutate it only on this view's thread; any bind,
     * unbind or generation change repaints on the next frame. GPU frames upload a copied snapshot,
     * so the caller may destroy the atlas only once every session that borrows it has stopped:
     * each was unbound, destroyed or relinquished. A new session starts unbound. Surface detach
     * keeps the binding. [destroy] or [attachNativeSession] releases only the original binding
     * this view installed, so an embedder session this view relinquishes, even one already
     * detached, has that binding unbound first. Any later bind, by the embedder or another view
     * sharing the session, even of the same handle, is left in place and keeps the atlas borrowed,
     * as are bindings this view did not install.
     * Before this view creates its own session the binding is held and applied to that session
     * once; attaching an embedder session drops it.
     * Returns 0, or -1 when no session exists or will be created by this view.
     */
    fun setImageAtlas(imageAtlasHandle: Long): Int {
        val handle = nativeHandle
        if (handle == 0L) {
            if (!ownsNativeSession) return -1
            pendingImageAtlas = imageAtlasHandle
            return 0
        }
        pendingImageAtlas = 0L
        val binding = nativeBindImageAtlas(handle, imageAtlasHandle)
        if (binding < 0L) return -1
        installedImageAtlas = imageAtlasHandle
        installedImageBinding = if (imageAtlasHandle == 0L) 0L else binding
        markRedrawPending()
        return 0
    }

    private fun fallbackToCpu(
        handle: Long,
        reason: String = "GPU presentation failed and CPU fallback was rejected"
    ): Boolean {
        gpuRenderer?.retire()
        if (nativeSetGpuMode(handle, false) == 0 && nativeIsGpuMode(handle) == 0) {
            cpuFallbackPending = true
            redrawPending = true
            return true
        }
        // A GPU-sized viewport may exceed the CPU allocation budget. Stop
        // recreating EGL every tick. Redraw waiters stay pending.
        failPresentation(reason)
        return false
    }

    // Reports a fault and stops presenting. Redraw waiters stay pending: only a
    // presentation that includes them, surface loss or session loss ends them.
    private fun failPresentation(message: String) {
        presentationError = message
        stalledRenderer = null
        running = false
        Choreographer.getInstance().removeFrameCallback(this)
        android.util.Log.e("Burin", message)
    }

    // Posted once a presenter's worker has released EGL, behind any success
    // of its last swap. If its stall caused the current fault, presentation
    // resumes without requestRedraw.
    private fun rendererRetired(renderer: BurinGpuPresenter) {
        if (stalledRenderer !== renderer) return
        stalledRenderer = null
        if (gpuRenderer === renderer) gpuRenderer = null
        resumeAfterStall()
    }

    // Posted once the job a stalled presenter was blocked in has ended. If that
    // stall caused the current fault and the job succeeded, presentation resumes
    // on the same presenter without requestRedraw. A failed job retires it, and
    // its retirement resumes on a fresh presenter.
    private fun rendererUnstalled(renderer: BurinGpuPresenter) {
        if (stalledRenderer !== renderer || gpuRenderer !== renderer || renderer.retiring) return
        if (renderer.state != BurinGles3Renderer.Admission.READY || renderer.needsAttention) {
            if (renderer.retire()) rendererRetired(renderer)
            return
        }
        stalledRenderer = null
        resumeAfterStall()
    }

    private fun resumeAfterStall() {
        if (nativeHandle == 0L || !surfaceExists || !surfaceAttached || lifecycleTerminated ||
            holder.surface?.isValid != true) return
        clearRecoveryState()
        markRedrawPending()
        if (lifecycleActive && !running) {
            running = true
            lastFrameNs = System.nanoTime()
            Choreographer.getInstance().postFrameCallback(this)
        }
    }

    // Presents a session native already put in GPU mode. Never selects GPU itself.
    private fun initGpuRenderer(handle: Long, surface: Surface): Boolean {
        if (nativeIsGpuMode(handle) != 1) return false
        val vsSrc = nativeGetGles3VertexShader()
        val fsSrc = nativeGetGles3FragmentShader()
        if (vsSrc.isNullOrEmpty() || fsSrc.isNullOrEmpty()) return false
        val presenter = BurinGpuPresenter(surface, vsSrc, fsSrc)
        presenter.retired = { post { rendererRetired(presenter) } }
        gpuRenderer = presenter
        lastGpuPresentCount = 0L
        return true
    }

    private fun presentGpuInstanced(handle: Long, renderer: BurinGpuPresenter): Boolean {
        // A busy worker owns both direct buffers. Skip the snapshot, not input
        // or accessibility. The next available tick copies current state.
        when (renderer.state) {
            BurinGles3Renderer.Admission.BUSY -> return true
            BurinGles3Renderer.Admission.FAILED -> return false
            BurinGles3Renderer.Admission.READY -> Unit
        }
        val atlasChanged = nativeCopyAtlasR8IfChanged(handle, renderer.uploadedAtlasGen, atlasBuffer, atlasMeta)

        if (atlasChanged < 0) return false
        // A bound atlas that cannot be copied never degrades to the empty texture: no frame is
        // submitted, the upload key stays, and the CPU fallback rasterizes the real image.
        val imageChanged = copyImageAtlasIfChanged(handle, renderer)
        if (imageChanged < 0) return false
        val image = if (imageChanged == 0) null else BurinImageAtlasUpdate(
            if (imageAtlasMeta[0] == 0) null else imageAtlasBuffer,
            imageAtlasMeta[0],
            imageAtlasMeta[1],
            imageAtlasMeta[2],
            imageAtlasMeta[3]
        )
        var instCount = nativeCopyInstancesBytes(handle, instanceBuffer)
        if (instCount < -1) {
            val neededBytes = -instCount
            if (neededBytes <= MAX_INSTANCE_BUFFER_BYTES) {
                instanceBuffer = ByteBuffer.allocateDirect(neededBytes).order(ByteOrder.nativeOrder())
                instCount = nativeCopyInstancesBytes(handle, instanceBuffer)
            } else {
                return false
            }
        }
        if (instCount < 0) return false
        val drawCount = instCount
        instanceBuffer.position(0)
        instanceBuffer.limit(drawCount * INSTANCE_STRIDE_BYTES)
        val completion = redrawCompletions.snapshot()
        val onPresented: (() -> Unit)? = if (completion == null) null else {
            {
                // EGL success is posted only for an outstanding framework redraw.
                post { redrawCompletions.presented(completion) }
                Unit
            }
        }
        renderer.submit(
            surfacePxWidth,
            surfacePxHeight,
            fbWidth.toFloat(),
            fbHeight.toFloat(),
            instanceBuffer,
            drawCount,
            if (atlasChanged == 1) atlasBuffer else null,
            atlasMeta,
            image,
            presented = onPresented
        )
        redrawPending = false
        return true
    }

    // Returns 1 with imageAtlasMeta = {width, height, generation, binding} (width 0 = unbound),
    // 0 when the presenter already holds this (binding, generation), or -1 on failure. Unchanged
    // frames copy and allocate nothing; a fresh presenter starts at (0, 0) and re-uploads.
    private fun copyImageAtlasIfChanged(handle: Long, renderer: BurinGpuPresenter): Int {
        val binding = renderer.uploadedImageBinding
        val gen = renderer.uploadedImageGen
        var rc = nativeCopyImageAtlasIfChanged(handle, binding, gen, imageAtlasBuffer, imageAtlasMeta)
        if (rc == -IMAGE_ATLAS_BYTES && imageAtlasBuffer == null) {
            imageAtlasBuffer = try {
                ByteBuffer.allocateDirect(IMAGE_ATLAS_BYTES).order(ByteOrder.nativeOrder())
            } catch (_: OutOfMemoryError) {
                return -1
            }
            rc = nativeCopyImageAtlasIfChanged(handle, binding, gen, imageAtlasBuffer, imageAtlasMeta)
        }
        if (rc != 1) return if (rc == 0) 0 else -1
        val w = imageAtlasMeta[0]
        val h = imageAtlasMeta[1]
        if (w == 0) return 1
        val pixels = imageAtlasBuffer ?: return -1
        return if (w > 0 && h > 0 && w.toLong() * h * 4 <= pixels.capacity()) 1 else -1
    }

    private fun presentCurrentFramebufferResult(handle: Long): BurinCpuPresentResult {
        // Query the actual backing size on growth, including density-only changes.
        // Native validates its 64 MiB budget before reporting these dimensions.
        var copied = nativeCopyFramebufferArgb(handle, presentPixels, presentDims)
        if (copied == -2) {
            val neededW = presentDims[0]
            val neededH = presentDims[1]
            if (neededW <= 0 || neededH <= 0) return BurinCpuPresentResult.NATIVE_COPY_FAILED
            val neededPixels = neededW.toLong() * neededH.toLong()
            if (neededPixels <= 0L || neededPixels > Int.MAX_VALUE) {
                return BurinCpuPresentResult.NATIVE_COPY_FAILED
            }
            presentPixels = IntArray(neededPixels.toInt())
            copied = nativeCopyFramebufferArgb(handle, presentPixels, presentDims)
        }
        if (copied <= 0) return BurinCpuPresentResult.NATIVE_COPY_FAILED
        val fw = presentDims[0]
        val fh = presentDims[1]
        if (fw <= 0 || fh <= 0) return BurinCpuPresentResult.NATIVE_COPY_FAILED

        var bmp = presentBitmap
        if (bmp == null || bmp.width != fw || bmp.height != fh) {
            bmp?.recycle()
            bmp = Bitmap.createBitmap(fw, fh, Bitmap.Config.ARGB_8888)
            presentBitmap = bmp
            pixelPaint.shader = BitmapShader(bmp, Shader.TileMode.CLAMP, Shader.TileMode.CLAMP)
        }
        bmp.setPixels(presentPixels, 0, fw, 0, 0, fw, fh)
        val canvas = try {
            holder.lockCanvas()
        } catch (_: IllegalArgumentException) {
            return BurinCpuPresentResult.SURFACE_ERROR
        } catch (_: IllegalStateException) {
            return BurinCpuPresentResult.SURFACE_ERROR
        } ?: return BurinCpuPresentResult.CANVAS_UNAVAILABLE
        var result = BurinCpuPresentResult.SURFACE_ERROR
        try {
            // The logical viewport is integer dp. At fractional density the
            // surface can have an extra edge pixel. Extend the last texel
            // instead of resampling every interior pixel to span that edge.
            if (burinClampFrame(fw, fh, canvas.width, canvas.height,
                    surfacePxWidth, surfacePxHeight, fbWidth, fbHeight, surfaceDpr)) {
                canvas.drawPaint(pixelPaint)
            } else {
                // A replay can resize the framebuffer independently of the surface.
                canvas.drawBitmap(bmp, null, Rect(0, 0, canvas.width, canvas.height), null)
            }
            result = BurinCpuPresentResult.POSTED
        } finally {
            try {
                holder.unlockCanvasAndPost(canvas)
            } catch (_: IllegalArgumentException) {
                result = BurinCpuPresentResult.SURFACE_ERROR
            } catch (_: IllegalStateException) {
                result = BurinCpuPresentResult.SURFACE_ERROR
            }
        }
        return result
    }

    private fun presentCurrentFramebuffer(handle: Long): Boolean {
        return presentCurrentFramebufferResult(handle) == BurinCpuPresentResult.POSTED
    }

    override fun onTouchEvent(event: MotionEvent): Boolean {
        val handle = nativeHandle
        if (handle == 0L) return false
        scaleDetector.onTouchEvent(event)
        val dpr = resources.displayMetrics.density.coerceAtLeast(1.0f)
        val action = event.actionMasked
        val actionIndex = event.actionIndex

        for (i in 0 until event.pointerCount) {
            val id = event.getPointerId(i)
            val phase = when (action) {
                MotionEvent.ACTION_DOWN,
                MotionEvent.ACTION_POINTER_DOWN -> if (i == actionIndex) 0 else 1
                MotionEvent.ACTION_MOVE -> 1
                MotionEvent.ACTION_UP,
                MotionEvent.ACTION_POINTER_UP -> if (i == actionIndex) 2 else 1
                MotionEvent.ACTION_CANCEL -> 3
                else -> 1
            }
            nativeOnTouch(
                handle,
                id,
                phase,
                if (i == 0) 1 else 0,
                event.getX(i) / dpr,
                event.getY(i) / dpr,
                event.getPressure(i).coerceIn(0f, 1f),
                (event.getSize(i) * 24f) / dpr
            )
        }
        return true
    }

    private fun composingCursorByteOffset(text: String, newCursorPosition: Int): Int {
        if (text.isEmpty() || newCursorPosition <= 0) return 0
        // Android InputConnection.setComposingText: newCursorPosition > 0 is relative to text end (1 = end).
        var utf16Index = text.length
        if (utf16Index > 0 && utf16Index < text.length && Character.isLowSurrogate(text[utf16Index])) {
            utf16Index -= 1
        }
        return text.substring(0, utf16Index).toByteArray(Charsets.UTF_8).size
    }

    override fun onCreateInputConnection(outAttrs: EditorInfo): InputConnection {
        outAttrs.inputType = EditorInfo.TYPE_CLASS_TEXT
        outAttrs.imeOptions = EditorInfo.IME_FLAG_NO_EXTRACT_UI
        return object : BaseInputConnection(this, true) {
            private var activeComposingText: String = ""

            override fun setComposingText(text: CharSequence, newCursorPosition: Int): Boolean {
                val handle = nativeHandle
                val str = text.toString()
                if (handle != 0L) {
                    val utf8 = str.toByteArray(Charsets.UTF_8)
                    val cursorByteOffset = composingCursorByteOffset(str, newCursorPosition)
                    if (nativeOnImePreedit(handle, utf8, cursorByteOffset) < 0) {
                        return false
                    }
                }
                activeComposingText = str
                return super.setComposingText(text, newCursorPosition)
            }

            override fun finishComposingText(): Boolean {
                val handle = nativeHandle
                val pending = activeComposingText
                activeComposingText = ""
                if (handle != 0L && pending.isNotEmpty()) {
                    val utf8 = pending.toByteArray(Charsets.UTF_8)
                    if (nativeOnImeCommit(handle, utf8) < 0) {
                        return false
                    }
                }
                return super.finishComposingText()
            }

            override fun commitText(text: CharSequence, newCursorPosition: Int): Boolean {
                val handle = nativeHandle
                val utf8 = text.toString().toByteArray(Charsets.UTF_8)
                if (handle != 0L) {
                    if (utf8.isNotEmpty()) {
                        if (nativeOnImeCommit(handle, utf8) < 0) {
                            return false
                        }
                    } else if (activeComposingText.isNotEmpty()) {
                        nativeOnImePreedit(handle, ByteArray(0), 0)
                    }
                }
                activeComposingText = ""
                return super.commitText(text, newCursorPosition)
            }

            override fun deleteSurroundingText(beforeLength: Int, afterLength: Int): Boolean {
                val handle = nativeHandle
                if (handle != 0L) {
                    nativeOnImeDelete(handle, beforeLength, afterLength, 0)
                }
                return super.deleteSurroundingText(beforeLength, afterLength)
            }

            override fun deleteSurroundingTextInCodePoints(beforeLength: Int, afterLength: Int): Boolean {
                val handle = nativeHandle
                if (handle != 0L) {
                    nativeOnImeDelete(handle, beforeLength, afterLength, 1)
                }
                return super.deleteSurroundingTextInCodePoints(beforeLength, afterLength)
            }
        }
    }

    private fun resetA11yProjectionState(notify: Boolean) {
        a11yActionToVirtual.clear()
        a11yVirtualToBinding.clear()
        lastA11yGen = 0L
        lastA11yContentHash = 0L
        a11yBindingGen = 0L
        a11yFocusedVirtualId = View.NO_ID
        hoveredVirtualId = View.NO_ID
        if (notify) {
            sendAccessibilityEvent(AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED)
        }
    }

    private fun retireA11yVirtualBindings(newGen: Long) {
        a11yActionToVirtual.clear()
        a11yVirtualToBinding.clear()
        a11yBindingGen = newGen
        a11yFocusedVirtualId = View.NO_ID
        hoveredVirtualId = View.NO_ID
    }

    private fun syncA11yVirtualBindings(handle: Long): Long {
        val gen = nativeA11yGetGeneration(handle)
        if (gen != a11yBindingGen) {
            retireA11yVirtualBindings(gen)
        }
        return gen
    }

    private fun getOrAssignVirtualId(actionId: Long, generation: Long): Int {
        val existing = a11yActionToVirtual[actionId]
        if (existing != null) return existing
        var candidate = nextA11yVirtualId
        while (candidate == View.NO_ID || a11yVirtualToBinding.containsKey(candidate)) {
            candidate = if (candidate == Int.MAX_VALUE) 1 else candidate + 1
        }
        nextA11yVirtualId = if (candidate == Int.MAX_VALUE) 1 else candidate + 1
        a11yActionToVirtual[actionId] = candidate
        a11yVirtualToBinding[candidate] = A11yVirtualBinding(actionId, generation)
        return candidate
    }

    private fun sendVirtualAccessibilityEvent(virtualViewId: Int, eventType: Int) {
        if (virtualViewId == View.NO_ID || eventType == 0) return
        @Suppress("DEPRECATION")
        val ev = AccessibilityEvent.obtain(eventType)
        ev.packageName = context.packageName
        ev.className = "android.widget.Button"
        ev.setSource(this@BurinHostView, virtualViewId)
        parent?.requestSendAccessibilityEvent(this@BurinHostView, ev)
    }

    private fun hitTestVirtualView(xPx: Int, yPx: Int): Int {
        val handle = nativeHandle
        if (handle == 0L) return View.NO_ID
        val viewW = width.coerceAtLeast(1)
        val viewH = height.coerceAtLeast(1)
        val gen = syncA11yVirtualBindings(handle)
        val count = nativeA11yGetCount(handle)
        for (i in 0 until count) {
            if (nativeA11yGetItemMeta(handle, i, viewW, viewH, a11yMeta) != 1) continue
            val l = a11yMeta[4]
            val t = a11yMeta[5]
            val r = a11yMeta[6]
            val b = a11yMeta[7]
            if (xPx in l until r && yPx in t until b) {
                val actionId = a11yMeta[0].toLong() and 0xFFFF_FFFFL
                return getOrAssignVirtualId(actionId, gen)
            }
        }
        return View.NO_ID
    }

    override fun dispatchHoverEvent(event: MotionEvent): Boolean {
        val am = context.getSystemService(Context.ACCESSIBILITY_SERVICE) as? AccessibilityManager
        if (am == null || !am.isEnabled || !am.isTouchExplorationEnabled) {
            return super.dispatchHoverEvent(event)
        }
        return when (event.action) {
            MotionEvent.ACTION_HOVER_ENTER,
            MotionEvent.ACTION_HOVER_MOVE -> {
                val hitId = hitTestVirtualView(event.x.toInt(), event.y.toInt())
                if (hitId != hoveredVirtualId) {
                    val prevId = hoveredVirtualId
                    hoveredVirtualId = hitId
                    if (prevId != View.NO_ID) {
                        sendVirtualAccessibilityEvent(prevId, AccessibilityEvent.TYPE_VIEW_HOVER_EXIT)
                    }
                    if (hitId != View.NO_ID) {
                        sendVirtualAccessibilityEvent(hitId, AccessibilityEvent.TYPE_VIEW_HOVER_ENTER)
                    }
                }
                hitId != View.NO_ID || super.dispatchHoverEvent(event)
            }
            MotionEvent.ACTION_HOVER_EXIT -> {
                val prevId = hoveredVirtualId
                if (prevId != View.NO_ID) {
                    hoveredVirtualId = View.NO_ID
                    sendVirtualAccessibilityEvent(prevId, AccessibilityEvent.TYPE_VIEW_HOVER_EXIT)
                    true
                } else {
                    super.dispatchHoverEvent(event)
                }
            }
            else -> super.dispatchHoverEvent(event)
        }
    }

    override fun getAccessibilityNodeProvider(): AccessibilityNodeProvider {
        val existing = a11yProvider
        if (existing != null) return existing
        val provider = object : AccessibilityNodeProvider() {
            override fun createAccessibilityNodeInfo(virtualViewId: Int): AccessibilityNodeInfo? {
                val handle = nativeHandle
                val viewW = width.coerceAtLeast(1)
                val viewH = height.coerceAtLeast(1)
                if (virtualViewId == View.NO_ID) {
                    @Suppress("DEPRECATION")
                    val hostInfo = AccessibilityNodeInfo.obtain(this@BurinHostView)
                    onInitializeAccessibilityNodeInfo(hostInfo)
                    if (handle != 0L) {
                        val gen = syncA11yVirtualBindings(handle)
                        val count = nativeA11yGetCount(handle)
                        for (i in 0 until count) {
                            if (nativeA11yGetItemMeta(handle, i, viewW, viewH, a11yMeta) == 1) {
                                val actionId = a11yMeta[0].toLong() and 0xFFFF_FFFFL
                                val childVid = getOrAssignVirtualId(actionId, gen)
                                hostInfo.addChild(this@BurinHostView, childVid)
                            }
                        }
                    }
                    return hostInfo
                }
                if (handle == 0L) return null
                syncA11yVirtualBindings(handle)
                val binding = a11yVirtualToBinding[virtualViewId] ?: return null
                val count = nativeA11yGetCount(handle)
                for (i in 0 until count) {
                    if (nativeA11yGetItemMeta(handle, i, viewW, viewH, a11yMeta) != 1) continue
                    val actionId = a11yMeta[0].toLong() and 0xFFFF_FFFFL
                    if (actionId != binding.actionId) continue
                    @Suppress("DEPRECATION")
                    val info = AccessibilityNodeInfo.obtain(this@BurinHostView, virtualViewId)
                    info.packageName = context.packageName
                    info.className = "android.widget.Button"
                    info.setParent(this@BurinHostView)
                    info.setSource(this@BurinHostView, virtualViewId)

                    val labelBytes = nativeA11yGetItemLabelUtf8(handle, i)
                    val label = if (labelBytes != null) String(labelBytes, Charsets.UTF_8) else ""
                    info.text = label
                    info.contentDescription = label
                    val idStr = nativeA11yGetItemIdString(handle, i)
                    if (!idStr.isNullOrEmpty()) {
                        info.viewIdResourceName = idStr
                    }

                    val enabled = a11yMeta[1] != 0
                    val focused = a11yMeta[2] != 0
                    val checked = a11yMeta[3] != 0
                    val isA11yFocused = (a11yFocusedVirtualId == virtualViewId)
                    info.isEnabled = enabled
                    info.isClickable = enabled
                    info.isFocusable = enabled
                    info.isFocused = focused
                    info.isAccessibilityFocused = isA11yFocused
                    info.isCheckable = checked
                    info.isChecked = checked
                    info.isVisibleToUser = true

                    val l = a11yMeta[4]
                    val t = a11yMeta[5]
                    val r = a11yMeta[6]
                    val b = a11yMeta[7]
                    @Suppress("DEPRECATION")
                    info.setBoundsInParent(Rect(l, t, r, b))
                    getLocationOnScreen(screenLoc)
                    info.setBoundsInScreen(Rect(screenLoc[0] + l, screenLoc[1] + t, screenLoc[0] + r, screenLoc[1] + b))

                    if (enabled) {
                        info.addAction(AccessibilityNodeInfo.AccessibilityAction.ACTION_CLICK)
                        info.addAction(AccessibilityNodeInfo.AccessibilityAction.ACTION_FOCUS)
                        info.addAction(AccessibilityNodeInfo.AccessibilityAction.ACTION_CLEAR_FOCUS)
                    }
                    if (isA11yFocused) {
                        info.addAction(AccessibilityNodeInfo.AccessibilityAction.ACTION_CLEAR_ACCESSIBILITY_FOCUS)
                    } else {
                        info.addAction(AccessibilityNodeInfo.AccessibilityAction.ACTION_ACCESSIBILITY_FOCUS)
                    }
                    return info
                }
                return null
            }

            override fun findFocus(focus: Int): AccessibilityNodeInfo? {
                val handle = nativeHandle
                if (handle == 0L) return null
                val gen = syncA11yVirtualBindings(handle)
                return when (focus) {
                    AccessibilityNodeInfo.FOCUS_ACCESSIBILITY -> {
                        if (a11yFocusedVirtualId == View.NO_ID) null
                        else createAccessibilityNodeInfo(a11yFocusedVirtualId)
                    }
                    AccessibilityNodeInfo.FOCUS_INPUT -> {
                        val viewW = width.coerceAtLeast(1)
                        val viewH = height.coerceAtLeast(1)
                        val count = nativeA11yGetCount(handle)
                        for (i in 0 until count) {
                            if (nativeA11yGetItemMeta(handle, i, viewW, viewH, a11yMeta) != 1) continue
                            if (a11yMeta[2] != 0) {
                                val actionId = a11yMeta[0].toLong() and 0xFFFF_FFFFL
                                val vid = getOrAssignVirtualId(actionId, gen)
                                return createAccessibilityNodeInfo(vid)
                            }
                        }
                        null
                    }
                    else -> null
                }
            }

            override fun performAction(virtualViewId: Int, action: Int, arguments: Bundle?): Boolean {
                if (virtualViewId == View.NO_ID) {
                    return this@BurinHostView.performAccessibilityAction(action, arguments)
                }
                val handle = nativeHandle
                if (handle == 0L) return false
                val binding = a11yVirtualToBinding[virtualViewId] ?: return false
                val textBytes: ByteArray? = if (action == AccessibilityNodeInfo.ACTION_SET_TEXT) {
                    arguments?.getCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE)
                        ?.toString()
                        ?.toByteArray(Charsets.UTF_8)
                } else {
                    null
                }
                val handled = nativeA11yPerformAction(
                    handle,
                    binding.actionId,
                    action,
                    binding.generation,
                    textBytes
                ) == 1
                if (handled) {
                    when (action) {
                        AccessibilityNodeInfo.ACTION_ACCESSIBILITY_FOCUS -> {
                            a11yFocusedVirtualId = virtualViewId
                            sendVirtualAccessibilityEvent(
                                virtualViewId,
                                AccessibilityEvent.TYPE_VIEW_ACCESSIBILITY_FOCUSED
                            )
                        }
                        AccessibilityNodeInfo.ACTION_CLEAR_ACCESSIBILITY_FOCUS -> {
                            if (a11yFocusedVirtualId == virtualViewId) {
                                a11yFocusedVirtualId = View.NO_ID
                            }
                            sendVirtualAccessibilityEvent(
                                virtualViewId,
                                AccessibilityEvent.TYPE_VIEW_ACCESSIBILITY_FOCUS_CLEARED
                            )
                        }
                        AccessibilityNodeInfo.ACTION_CLICK -> {
                            sendVirtualAccessibilityEvent(
                                virtualViewId,
                                AccessibilityEvent.TYPE_VIEW_CLICKED
                            )
                        }
                        AccessibilityNodeInfo.ACTION_FOCUS -> {
                            sendVirtualAccessibilityEvent(
                                virtualViewId,
                                AccessibilityEvent.TYPE_VIEW_FOCUSED
                            )
                        }
                    }
                }
                return handled
            }
        }
        a11yProvider = provider
        return provider
    }

    external fun nativeCreateWithMode(width: Int, height: Int, scaleFactor: Float, gpuInstanced: Boolean): Long
    external fun nativeCreate(width: Int, height: Int, scaleFactor: Float): Long
    external fun nativeDestroy(handle: Long)
    external fun nativeSurfaceAttach(handle: Long, width: Int, height: Int, scaleFactor: Float): Int
    external fun nativeSurfaceDetach(handle: Long)
    external fun nativeResize(handle: Long, width: Int, height: Int, scaleFactor: Float, orientation: Int): Int
    private external fun nativeTakeDamage(handle: Long, requested: Boolean): Boolean
    external fun nativeStepFrame(handle: Long, dtNs: Long): Int
    external fun nativeCopyFramebufferArgb(handle: Long, outPixels: IntArray, outDims: IntArray): Int
    external fun nativeOnTouch(
        handle: Long,
        touchId: Int,
        phase: Int,
        isPrimary: Int,
        logicalX: Float,
        logicalY: Float,
        pressure: Float,
        radiusPx: Float
    ): Int
    external fun nativeOnPinch(
        handle: Long,
        phase: Int,
        focalX: Float,
        focalY: Float,
        scale: Float,
        velocity: Float
    ): Int
    external fun nativeOnPan(
        handle: Long,
        phase: Int,
        fingerCount: Int,
        translationX: Float,
        translationY: Float,
        velocityX: Float,
        velocityY: Float
    ): Int
    external fun nativeSetWindowInsets(
        handle: Long,
        safeTop: Float,
        safeRight: Float,
        safeBottom: Float,
        safeLeft: Float,
        imeBottom: Float,
        imeVisible: Int
    )
    external fun nativeOnImePreedit(handle: Long, utf8: ByteArray, cursorByteOffset: Int): Int
    external fun nativeOnImeCommit(handle: Long, utf8: ByteArray): Int
    external fun nativeOnImeDelete(handle: Long, beforeCount: Int, afterCount: Int, isCodePoints: Int)
    external fun nativeOnLifecycle(handle: Long, lifecycleState: Int)
    external fun nativeSetGpuMode(handle: Long, enabled: Boolean): Int
    external fun nativeIsGpuMode(handle: Long): Int
    external fun nativeGetGles3VertexShader(): String?
    external fun nativeGetGles3FragmentShader(): String?
    external fun nativeCopyInstancesBytes(handle: Long, outDirectBuf: ByteBuffer): Int
    external fun nativeCopyAtlasR8IfChanged(
        handle: Long,
        lastGen: Int,
        outDirectBuf: ByteBuffer,
        outMeta: IntArray
    ): Int
    external fun nativeSetImageAtlas(handle: Long, imageAtlas: Long): Int
    // Binds like nativeSetImageAtlas, returning the serial of this bind (> 0) or -1.
    private external fun nativeBindImageAtlas(handle: Long, imageAtlas: Long): Long
    private external fun nativeReleaseImageAtlas(handle: Long, expected: Long, binding: Long)
    external fun nativeCopyImageAtlasIfChanged(
        handle: Long,
        lastBinding: Int,
        lastGen: Int,
        outDirectBuf: ByteBuffer?,
        outMeta: IntArray
    ): Int
    external fun nativeLoadSystemFonts(handle: Long): Int
    external fun nativeLoadTtf(handle: Long, weight: Int, ttfBytes: ByteArray): Int
    external fun nativeReplayCommandLog(handle: Long, wireBytes: ByteArray, outSummary: LongArray?): Int
    external fun nativeA11yGetGeneration(handle: Long): Long
    external fun nativeA11yGetContentHash(handle: Long): Long
    external fun nativeA11yGetCount(handle: Long): Int
    external fun nativeA11yGetItemMeta(
        handle: Long,
        index: Int,
        viewPxW: Int,
        viewPxH: Int,
        outMeta: IntArray
    ): Int
    external fun nativeA11yGetItemLabelUtf8(handle: Long, index: Int): ByteArray?
    external fun nativeA11yGetItemIdString(handle: Long, index: Int): String?
    external fun nativeA11yPerformAction(
        handle: Long,
        actionId: Long,
        androidAction: Int,
        expectedGeneration: Long,
        textUtf8: ByteArray?
    ): Int

    companion object {
        const val LIFECYCLE_FOREGROUND = 0
        const val LIFECYCLE_BACKGROUND = 1
        const val LIFECYCLE_LOW_MEMORY = 2
        const val LIFECYCLE_TERMINATED = 3
        private const val INSTANCE_STRIDE_BYTES = 128
        private const val MAX_INSTANCE_BUFFER_BYTES = 16384 * INSTANCE_STRIDE_BYTES
        private const val IMAGE_ATLAS_BYTES = 512 * 512 * 4

        /**
         * Binds a Tier 1 native Android View to Burin's stable `burin.node.<actionId>`
         * accessibility identifier for TalkBack and UIAutomator parity while chaining to
         * any existing `View.AccessibilityDelegate` instead of overwriting it.
         */
        fun bindTier1ViewNodeId(
            view: View,
            actionId: Long,
            existingDelegate: View.AccessibilityDelegate? = null
        ) {
            if (actionId <= 0L || actionId > 0xFFFF_FFFFL) return
            val nodeId = "burin.node.$actionId"
            val priorDelegate = existingDelegate
                ?: if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) view.accessibilityDelegate else null
            view.accessibilityDelegate = object : View.AccessibilityDelegate() {
                override fun sendAccessibilityEvent(host: View, eventType: Int) {
                    if (priorDelegate != null) priorDelegate.sendAccessibilityEvent(host, eventType)
                    else super.sendAccessibilityEvent(host, eventType)
                }

                override fun sendAccessibilityEventUnchecked(host: View, event: AccessibilityEvent) {
                    if (priorDelegate != null) priorDelegate.sendAccessibilityEventUnchecked(host, event)
                    else super.sendAccessibilityEventUnchecked(host, event)
                }

                override fun dispatchPopulateAccessibilityEvent(host: View, event: AccessibilityEvent): Boolean {
                    return if (priorDelegate != null) priorDelegate.dispatchPopulateAccessibilityEvent(host, event)
                    else super.dispatchPopulateAccessibilityEvent(host, event)
                }

                override fun onPopulateAccessibilityEvent(host: View, event: AccessibilityEvent) {
                    if (priorDelegate != null) priorDelegate.onPopulateAccessibilityEvent(host, event)
                    else super.onPopulateAccessibilityEvent(host, event)
                }

                override fun onInitializeAccessibilityEvent(host: View, event: AccessibilityEvent) {
                    if (priorDelegate != null) priorDelegate.onInitializeAccessibilityEvent(host, event)
                    else super.onInitializeAccessibilityEvent(host, event)
                }

                override fun onInitializeAccessibilityNodeInfo(host: View, info: AccessibilityNodeInfo) {
                    if (priorDelegate != null) priorDelegate.onInitializeAccessibilityNodeInfo(host, info)
                    else super.onInitializeAccessibilityNodeInfo(host, info)
                    info.viewIdResourceName = nodeId
                }

                override fun onRequestSendAccessibilityEvent(
                    host: ViewGroup,
                    child: View,
                    event: AccessibilityEvent
                ): Boolean {
                    return if (priorDelegate != null) priorDelegate.onRequestSendAccessibilityEvent(host, child, event)
                    else super.onRequestSendAccessibilityEvent(host, child, event)
                }

                override fun performAccessibilityAction(host: View, action: Int, args: Bundle?): Boolean {
                    return if (priorDelegate != null) priorDelegate.performAccessibilityAction(host, action, args)
                    else super.performAccessibilityAction(host, action, args)
                }

                override fun getAccessibilityNodeProvider(host: View): AccessibilityNodeProvider? {
                    return if (priorDelegate != null) priorDelegate.getAccessibilityNodeProvider(host)
                    else super.getAccessibilityNodeProvider(host)
                }
            }
        }

        fun bindTier1ViewNodeId(
            view: View,
            actionId: Int,
            existingDelegate: View.AccessibilityDelegate? = null
        ) {
            if (actionId == 0) return
            bindTier1ViewNodeId(view, actionId.toLong() and 0xFFFF_FFFFL, existingDelegate)
        }
    }
}

/** Image atlas snapshot for the EGL worker. `pixels == null` selects the empty texture. */
private class BurinImageAtlasUpdate(
    val pixels: ByteBuffer?,
    val width: Int,
    val height: Int,
    val generation: Int,
    val binding: Int
)

/**
 * One surface, one EGL owner. Even a signaled GL fence cannot guarantee that
 * Android's compositor has returned a buffer, so swap never runs on the UI
 * thread. Executor submission publishes a snapshot to the worker. Its volatile
 * state returns the buffer lease to the next frame without any UI callbacks.
 */
private class BurinGpuPresenter(surface: Surface, vs: String, fs: String) {
    private val worker = Executors.newSingleThreadExecutor { Thread(it, "Burin EGL") }
    private val renderer = BurinGles3Renderer()
    @Volatile var state = BurinGles3Renderer.Admission.BUSY
        private set
    @Volatile var completedPresents = 0L
        private set
    // Published by the volatile READY transition. A fence timeout returns
    // the buffer lease without delivering the submitted snapshot.
    private var retry = false
    val needsAttention: Boolean
        get() = when (state) {
            BurinGles3Renderer.Admission.READY -> retry
            BurinGles3Renderer.Admission.FAILED -> true
            BurinGles3Renderer.Admission.BUSY -> false
        }
    var uploadedAtlasGen = 0
        private set
    // Image atlas key of the texture this worker last uploaded successfully. A new presenter
    // (session replacement, CPU fallback or EGL loss) starts at (0, 0) and therefore re-uploads.
    var uploadedImageBinding = 0
        private set
    var uploadedImageGen = 0
        private set
    val retiring: Boolean get() = worker.isShutdown
    // Runs on the worker once EGL is released, after any swap in flight.
    var retired: (() -> Unit)? = null
    @Volatile private var released = false
    // Taken exactly once: by the worker when the job in flight ends, or by [onUnstalled].
    private val unstalled = java.util.concurrent.atomic.AtomicReference<(() -> Unit)?>(null)

    init {
        enqueue { renderer.init(surface, vs, fs) }
    }

    private fun enqueue(completion: java.util.concurrent.ArrayBlockingQueue<Boolean>? = null,
                        work: () -> Boolean) {
        state = BurinGles3Renderer.Admission.BUSY
        worker.execute {
            val ok = try {
                work()
            } catch (e: RuntimeException) {
                // Window surfaces can be invalidated during asynchronous setup.
                android.util.Log.w("Burin", "EGL presentation failed", e)
                false
            }
            state = if (ok) BurinGles3Renderer.Admission.READY else BurinGles3Renderer.Admission.FAILED
            completion?.offer(ok && !retry)
            unstalled.getAndSet(null)?.invoke()
        }
    }

    // Runs [callback] once the job in flight has ended: on the worker, or right here when it
    // already has. Only the view's stall watchdog asks, so frames post no UI callbacks.
    fun onUnstalled(callback: () -> Unit) {
        unstalled.set(callback)
        if (state != BurinGles3Renderer.Admission.BUSY && unstalled.compareAndSet(callback, null)) callback()
    }

    // Single producer on the view thread, exactly one snapshot outstanding.
    // `presented` runs only after a successful swap, even when retirement was
    // requested meanwhile.
    fun submit(pxW: Int, pxH: Int, logicalW: Float, logicalH: Float,
               instances: ByteBuffer, count: Int, atlas: ByteBuffer?, meta: IntArray,
               image: BurinImageAtlasUpdate? = null,
               completion: java.util.concurrent.ArrayBlockingQueue<Boolean>? = null,
               fenceTimeoutNs: Long = 0L, presented: (() -> Unit)? = null) {
        check(!retiring && state == BurinGles3Renderer.Admission.READY)
        enqueue(completion) {
            when (renderer.beginFrame(fenceTimeoutNs)) {
                BurinGles3Renderer.Admission.BUSY -> {
                    retry = true
                    true
                }
                BurinGles3Renderer.Admission.FAILED -> false
                BurinGles3Renderer.Admission.READY -> {
                    if (atlas != null) {
                        atlas.position(0)
                        atlas.limit(meta[0] * meta[1])
                        if (!renderer.uploadGlyphAtlasR8(meta[0], meta[1], atlas)) return@enqueue false
                        uploadedAtlasGen = meta[2]
                    }
                    if (image != null) {
                        // A failed upload keeps the old key, fails this frame and never presents.
                        if (!renderer.uploadImageAtlasRgba(image.width, image.height, image.pixels)) return@enqueue false
                        uploadedImageBinding = image.binding
                        uploadedImageGen = image.generation
                    }
                    retry = false
                    val ok = renderer.drawFrame(pxW, pxH, logicalW, logicalH, instances, count)
                    if (ok) {
                        completedPresents++
                        presented?.invoke()
                    }
                    ok
                }
            }
        }
    }

    fun awaitIdle(timeoutMs: Long) = awaitAdmission(timeoutMs) == BurinGles3Renderer.Admission.READY

    fun awaitAdmission(timeoutMs: Long): BurinGles3Renderer.Admission {
        if (retiring) return BurinGles3Renderer.Admission.FAILED
        return try {
            worker.submit {}.get(timeoutMs, TimeUnit.MILLISECONDS)
            state
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
            BurinGles3Renderer.Admission.BUSY
        } catch (_: java.util.concurrent.TimeoutException) {
            BurinGles3Renderer.Admission.BUSY
        } catch (_: java.util.concurrent.ExecutionException) {
            BurinGles3Renderer.Admission.FAILED
        } catch (_: java.util.concurrent.RejectedExecutionException) {
            BurinGles3Renderer.Admission.FAILED
        }
    }

    fun submitAndWait(pxW: Int, pxH: Int, logicalW: Float, logicalH: Float,
                      instances: ByteBuffer, count: Int, atlas: ByteBuffer?, meta: IntArray,
                      timeoutMs: Long, image: BurinImageAtlasUpdate? = null,
                      keepWaiting: () -> Boolean = { false }): Boolean {
        try {
            do {
                if (retiring || state != BurinGles3Renderer.Admission.READY) return false
                val result = java.util.concurrent.ArrayBlockingQueue<Boolean>(1)
                submit(pxW, pxH, logicalW, logicalH, instances, count, atlas, meta, image,
                    completion = result, fenceTimeoutNs = TimeUnit.MILLISECONDS.toNanos(timeoutMs))
                var posted: Boolean?
                do {
                    // Keep this exact submission and its result across wait
                    // slices. A timed-out poll is not a failed swap.
                    posted = result.poll(timeoutMs, TimeUnit.MILLISECONDS)
                } while (posted == null && keepWaiting())
                if (posted == true) return true
                if (posted == null || state != BurinGles3Renderer.Admission.READY || !retry) return false
                // BUSY fence admission completed without submitting any swap.
            } while (keepWaiting())
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
        }
        return false
    }

    fun retireWithin(timeoutMs: Long): Boolean {
        retire()
        return try {
            worker.awaitTermination(timeoutMs, TimeUnit.MILLISECONDS)
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
            false
        }
    }

    // Mode switches poll retirement from doFrame, even when swap is blocked.
    // False means [retired] has not been invoked yet.
    fun retire(): Boolean {
        if (!retiring) {
            worker.execute {
                try {
                    renderer.release()
                } finally {
                    released = true
                    retired?.invoke()
                }
            }
            worker.shutdown()
        }
        return released
    }

    // SurfaceHolder requires all drawing to end before surfaceDestroyed returns.
    // Only the lifecycle barrier waits. The worker never waits for the UI.
    // Redraw and retirement watchdogs do not bound native driver teardown: if an
    // existing eglSwapBuffers is genuinely wedged, release() must still wait for
    // EGL thread ownership to finish before surfaceDestroyed returns.
    fun release() {
        retire()
        var interrupted = false
        while (!worker.isTerminated) {
            try {
                worker.awaitTermination(Long.MAX_VALUE, TimeUnit.NANOSECONDS)
            } catch (_: InterruptedException) {
                interrupted = true
            }
        }
        if (interrupted) Thread.currentThread().interrupt()
    }
}

/**
 * Self-contained EGL14 + OpenGL ES 3.0 instanced uber-quad renderer consuming Burin's
 * 128-byte `BurinInstance[]` stream and R8 `GlyphAtlas` texture directly on the GPU.
 */
private class BurinGles3Renderer {
    enum class Admission { READY, BUSY, FAILED }

    // The next slot is either unused or the oldest outstanding submission.
    private val fences = LongArray(2)
    private var nextSlot = 0

    fun beginFrame(timeoutNs: Long = 0L): Admission {
        if (display == EGL14.EGL_NO_DISPLAY || surface == EGL14.EGL_NO_SURFACE ||
            context == EGL14.EGL_NO_CONTEXT || !EGL14.eglMakeCurrent(display, surface, surface, context)
        ) return Admission.FAILED
        val fence = fences[nextSlot]
        if (fence != 0L) {
            when (GLES30.glClientWaitSync(fence, 0, timeoutNs)) {
                GLES30.GL_TIMEOUT_EXPIRED -> return Admission.BUSY
                GLES30.GL_ALREADY_SIGNALED, GLES30.GL_CONDITION_SATISFIED -> {
                    GLES30.glDeleteSync(fence)
                    fences[nextSlot] = 0L
                }
                else -> return Admission.FAILED
            }
        }
        return Admission.READY
    }

    private var display: EGLDisplay = EGL14.EGL_NO_DISPLAY
    private var context: EGLContext = EGL14.EGL_NO_CONTEXT
    private var surface: EGLSurface = EGL14.EGL_NO_SURFACE
    private var program: Int = 0
    private var vao: Int = 0
    private var instanceVbo: Int = 0
    private var glyphAtlasTex: Int = 0
    private var imageAtlasTex: Int = 0
    private var imageAtlasWidth: Int = 1
    private var imageAtlasHeight: Int = 1
    private val emptyImagePixel: ByteBuffer = ByteBuffer.allocateDirect(4).order(ByteOrder.nativeOrder())
    private var atlasWidth: Int = 1024
    private var atlasHeight: Int = 1024
    // Size checks belong to the EGL surface: release() resets them, so a new surface re-checks.
    private val bufferCycle = BurinBufferCycle()
    // Created once; reads the current display and surface on each call.
    private val querySurfaceSize = BurinBufferCycle.SizeQuery { out ->
        EGL14.eglQuerySurface(display, surface, EGL14.EGL_WIDTH, out, 0) &&
            EGL14.eglQuerySurface(display, surface, EGL14.EGL_HEIGHT, out, 1)
    }

    private var uViewport: Int = -1
    private var uGlyphAtlas: Int = -1
    private var uImageAtlas: Int = -1
    private var uGlyphAtlasSize: Int = -1
    private var uImageAtlasSize: Int = -1

    fun init(nativeSurface: Surface, vsSrc: String, fsSrc: String): Boolean {
        display = acquireDefaultDisplay()
        if (display == EGL14.EGL_NO_DISPLAY) return false

        val configAttribs = intArrayOf(
            EGL14.EGL_RENDERABLE_TYPE, 0x0040, // EGL_OPENGL_ES3_BIT_KHR
            EGL14.EGL_SURFACE_TYPE, EGL14.EGL_WINDOW_BIT,
            EGL14.EGL_RED_SIZE, 8,
            EGL14.EGL_GREEN_SIZE, 8,
            EGL14.EGL_BLUE_SIZE, 8,
            EGL14.EGL_ALPHA_SIZE, 8,
            EGL14.EGL_NONE
        )
        val configs = arrayOfNulls<EGLConfig>(1)
        val numConfigs = IntArray(1)
        if (!EGL14.eglChooseConfig(display, configAttribs, 0, configs, 0, 1, numConfigs, 0) || numConfigs[0] <= 0) {
            return false
        }
        val config = configs[0] ?: return false

        val ctxAttribs = intArrayOf(EGL14.EGL_CONTEXT_CLIENT_VERSION, 3, EGL14.EGL_NONE)
        context = EGL14.eglCreateContext(display, config, EGL14.EGL_NO_CONTEXT, ctxAttribs, 0)
        if (context == EGL14.EGL_NO_CONTEXT) return false

        val surfAttribs = intArrayOf(EGL14.EGL_NONE)
        surface = EGL14.eglCreateWindowSurface(display, config, nativeSurface, surfAttribs, 0)
        if (surface == EGL14.EGL_NO_SURFACE) return false
        if (!EGL14.eglMakeCurrent(display, surface, surface, context)) return false

        val vs = compileShader(GLES30.GL_VERTEX_SHADER, vsSrc)
        val fs = compileShader(GLES30.GL_FRAGMENT_SHADER, fsSrc)
        if (vs == 0 || fs == 0) {
            if (vs != 0) GLES30.glDeleteShader(vs)
            if (fs != 0) GLES30.glDeleteShader(fs)
            return false
        }
        program = GLES30.glCreateProgram()
        GLES30.glAttachShader(program, vs)
        GLES30.glAttachShader(program, fs)
        GLES30.glLinkProgram(program)
        GLES30.glDeleteShader(vs)
        GLES30.glDeleteShader(fs)
        val linkStatus = IntArray(1)
        GLES30.glGetProgramiv(program, GLES30.GL_LINK_STATUS, linkStatus, 0)
        if (linkStatus[0] == 0) {
            GLES30.glDeleteProgram(program)
            program = 0
            return false
        }

        uViewport = GLES30.glGetUniformLocation(program, "u_viewport")
        uGlyphAtlas = GLES30.glGetUniformLocation(program, "u_glyph_atlas")
        uImageAtlas = GLES30.glGetUniformLocation(program, "u_image_atlas")
        uGlyphAtlasSize = GLES30.glGetUniformLocation(program, "u_glyph_atlas_size")
        uImageAtlasSize = GLES30.glGetUniformLocation(program, "u_image_atlas_size")

        val vaos = IntArray(1)
        val vbos = IntArray(1)
        GLES30.glGenVertexArrays(1, vaos, 0)
        GLES30.glGenBuffers(1, vbos, 0)
        vao = vaos[0]
        instanceVbo = vbos[0]

        GLES30.glBindVertexArray(vao)
        GLES30.glBindBuffer(GLES30.GL_ARRAY_BUFFER, instanceVbo)
        val stride = 128
        for (loc in 0..6) {
            GLES30.glEnableVertexAttribArray(loc)
            GLES30.glVertexAttribPointer(loc, 4, GLES30.GL_FLOAT, false, stride, loc * 16)
            GLES30.glVertexAttribDivisor(loc, 1)
        }
        GLES30.glEnableVertexAttribArray(7)
        GLES30.glVertexAttribIPointer(7, 4, GLES30.GL_UNSIGNED_INT, stride, 112)
        GLES30.glVertexAttribDivisor(7, 1)
        GLES30.glBindVertexArray(0)

        val texs = IntArray(2)
        GLES30.glGenTextures(2, texs, 0)
        glyphAtlasTex = texs[0]
        imageAtlasTex = texs[1]

        GLES30.glBindTexture(GLES30.GL_TEXTURE_2D, glyphAtlasTex)
        GLES30.glTexParameteri(GLES30.GL_TEXTURE_2D, GLES30.GL_TEXTURE_MIN_FILTER, GLES30.GL_LINEAR)
        GLES30.glTexParameteri(GLES30.GL_TEXTURE_2D, GLES30.GL_TEXTURE_MAG_FILTER, GLES30.GL_LINEAR)
        GLES30.glTexParameteri(GLES30.GL_TEXTURE_2D, GLES30.GL_TEXTURE_WRAP_S, GLES30.GL_CLAMP_TO_EDGE)
        GLES30.glTexParameteri(GLES30.GL_TEXTURE_2D, GLES30.GL_TEXTURE_WRAP_T, GLES30.GL_CLAMP_TO_EDGE)

        GLES30.glBindTexture(GLES30.GL_TEXTURE_2D, imageAtlasTex)
        GLES30.glTexParameteri(GLES30.GL_TEXTURE_2D, GLES30.GL_TEXTURE_MIN_FILTER, GLES30.GL_LINEAR)
        GLES30.glTexParameteri(GLES30.GL_TEXTURE_2D, GLES30.GL_TEXTURE_MAG_FILTER, GLES30.GL_LINEAR)
        GLES30.glTexParameteri(GLES30.GL_TEXTURE_2D, GLES30.GL_TEXTURE_WRAP_S, GLES30.GL_CLAMP_TO_EDGE)
        GLES30.glTexParameteri(GLES30.GL_TEXTURE_2D, GLES30.GL_TEXTURE_WRAP_T, GLES30.GL_CLAMP_TO_EDGE)
        GLES30.glTexImage2D(GLES30.GL_TEXTURE_2D, 0, GLES30.GL_RGBA8, 1, 1, 0, GLES30.GL_RGBA, GLES30.GL_UNSIGNED_BYTE, emptyImagePixel)
        GLES30.glBindTexture(GLES30.GL_TEXTURE_2D, 0)
        imageAtlasWidth = 1
        imageAtlasHeight = 1

        return true
    }

    // Straight RGBA8 texels, or null to restore the transparent 1x1 texture after unbind.
    // GL reports allocation failure only through glGetError, so a stale flag is drained first.
    fun uploadImageAtlasRgba(width: Int, height: Int, pixelsRgba: ByteBuffer?): Boolean {
        if (display == EGL14.EGL_NO_DISPLAY || context == EGL14.EGL_NO_CONTEXT || imageAtlasTex == 0) return false
        if (!EGL14.eglMakeCurrent(display, surface, surface, context)) return false
        var drained = 0
        while (drained < 8 && GLES30.glGetError() != GLES30.GL_NO_ERROR) drained++
        GLES30.glPixelStorei(GLES30.GL_UNPACK_ALIGNMENT, 1)
        GLES30.glBindTexture(GLES30.GL_TEXTURE_2D, imageAtlasTex)
        val w: Int
        val h: Int
        if (pixelsRgba == null || width <= 0 || height <= 0) {
            w = 1
            h = 1
            emptyImagePixel.position(0)
            GLES30.glTexImage2D(GLES30.GL_TEXTURE_2D, 0, GLES30.GL_RGBA8, 1, 1, 0, GLES30.GL_RGBA, GLES30.GL_UNSIGNED_BYTE, emptyImagePixel)
        } else {
            w = width
            h = height
            pixelsRgba.position(0)
            pixelsRgba.limit(width * height * 4)
            if (width == imageAtlasWidth && height == imageAtlasHeight) {
                GLES30.glTexSubImage2D(GLES30.GL_TEXTURE_2D, 0, 0, 0, width, height, GLES30.GL_RGBA, GLES30.GL_UNSIGNED_BYTE, pixelsRgba)
            } else {
                GLES30.glTexImage2D(GLES30.GL_TEXTURE_2D, 0, GLES30.GL_RGBA8, width, height, 0, GLES30.GL_RGBA, GLES30.GL_UNSIGNED_BYTE, pixelsRgba)
            }
        }
        GLES30.glBindTexture(GLES30.GL_TEXTURE_2D, 0)
        if (GLES30.glGetError() != GLES30.GL_NO_ERROR) return false
        imageAtlasWidth = w
        imageAtlasHeight = h
        return true
    }

    fun uploadGlyphAtlasR8(width: Int, height: Int, pixelsR8: ByteBuffer): Boolean {
        if (display == EGL14.EGL_NO_DISPLAY || context == EGL14.EGL_NO_CONTEXT) return false
        if (!EGL14.eglMakeCurrent(display, surface, surface, context)) return false
        atlasWidth = width
        atlasHeight = height
        GLES30.glPixelStorei(GLES30.GL_UNPACK_ALIGNMENT, 1)
        GLES30.glBindTexture(GLES30.GL_TEXTURE_2D, glyphAtlasTex)
        GLES30.glTexImage2D(
            GLES30.GL_TEXTURE_2D,
            0,
            GLES30.GL_R8,
            width,
            height,
            0,
            GLES30.GL_RED,
            GLES30.GL_UNSIGNED_BYTE,
            pixelsR8
        )
        GLES30.glBindTexture(GLES30.GL_TEXTURE_2D, 0)
        return true
    }

    fun drawFrame(
        pxW: Int,
        pxH: Int,
        logicalW: Float,
        logicalH: Float,
        instances: ByteBuffer,
        instanceCount: Int
    ): Boolean {
        if (!EGL14.eglMakeCurrent(display, surface, surface, context)) return false
        // An EGL that dequeues the next buffer inside swap (the Android emulator's) hands the
        // first frame after a resize a buffer of the old size, which the compositor crops.
        // Present the frame top-aligned in it once per target change, then draw a fresh buffer.
        if (bufferCycle.stale(pxW, pxH, querySurfaceSize)) {
            encodeFrame(bufferCycle.bufferHeight - pxH, pxW, pxH, logicalW, logicalH, instances, instanceCount)
            if (!EGL14.eglSwapBuffers(display, surface)) return false
        }
        encodeFrame(0, pxW, pxH, logicalW, logicalH, instances, instanceCount)
        val fence = GLES30.glFenceSync(GLES30.GL_SYNC_GPU_COMMANDS_COMPLETE, 0)
        if (fence == 0L) return false
        fences[nextSlot] = fence
        nextSlot = (nextSlot + 1) % fences.size
        // Buffer swap implicitly flushes the frame and its completion fence.
        return EGL14.eglSwapBuffers(display, surface)
    }

    private fun encodeFrame(
        viewportY: Int,
        pxW: Int,
        pxH: Int,
        logicalW: Float,
        logicalH: Float,
        instances: ByteBuffer,
        instanceCount: Int
    ) {
        GLES30.glViewport(0, viewportY, pxW.coerceAtLeast(1), pxH.coerceAtLeast(1))
        GLES30.glClearColor(0.067f, 0.075f, 0.090f, 1.0f)
        GLES30.glClear(GLES30.GL_COLOR_BUFFER_BIT)

        if (instanceCount > 0 && program != 0) {
            GLES30.glEnable(GLES30.GL_BLEND)
            GLES30.glBlendFuncSeparate(
                GLES30.GL_SRC_ALPHA,
                GLES30.GL_ONE_MINUS_SRC_ALPHA,
                GLES30.GL_ONE,
                GLES30.GL_ONE_MINUS_SRC_ALPHA
            )
            GLES30.glUseProgram(program)
            GLES30.glUniform2f(uViewport, logicalW.coerceAtLeast(1f), logicalH.coerceAtLeast(1f))
            GLES30.glUniform2f(uGlyphAtlasSize, atlasWidth.toFloat(), atlasHeight.toFloat())
            GLES30.glUniform2f(uImageAtlasSize, imageAtlasWidth.toFloat(), imageAtlasHeight.toFloat())

            GLES30.glActiveTexture(GLES30.GL_TEXTURE0)
            GLES30.glBindTexture(GLES30.GL_TEXTURE_2D, glyphAtlasTex)
            GLES30.glUniform1i(uGlyphAtlas, 0)

            GLES30.glActiveTexture(GLES30.GL_TEXTURE1)
            GLES30.glBindTexture(GLES30.GL_TEXTURE_2D, imageAtlasTex)
            GLES30.glUniform1i(uImageAtlas, 1)

            GLES30.glBindVertexArray(vao)
            GLES30.glBindBuffer(GLES30.GL_ARRAY_BUFFER, instanceVbo)
            GLES30.glBufferData(
                GLES30.GL_ARRAY_BUFFER,
                instanceCount * 128,
                instances,
                GLES30.GL_STREAM_DRAW
            )
            val basePos = instances.position()
            var hasMultiply = false
            for (i in 0 until instanceCount) {
                if (isMultiplyImage(instances, basePos, i)) {
                    hasMultiply = true
                    break
                }
            }
            if (!hasMultiply) {
                GLES30.glDrawArraysInstanced(GLES30.GL_TRIANGLES, 0, 6, instanceCount)
            } else {
                var runStart = 0
                while (runStart < instanceCount) {
                    if (isMultiplyImage(instances, basePos, runStart)) {
                        bindInstanceAttribOffset(runStart)
                        // Pass 1: RGB = Cs*as * (Cb*ab) + (Cb*ab)*(1-as), A = ab.
                        GLES30.glBlendFuncSeparate(
                            GLES30.GL_DST_COLOR,
                            GLES30.GL_ONE_MINUS_SRC_ALPHA,
                            GLES30.GL_ZERO,
                            GLES30.GL_ONE
                        )
                        GLES30.glDrawArraysInstanced(GLES30.GL_TRIANGLES, 0, 6, 1)
                        // Pass 2: RGB = Cs*as*(1-ab) + RGB1, A = as + ab*(1-as).
                        GLES30.glBlendFuncSeparate(
                            GLES30.GL_ONE_MINUS_DST_ALPHA,
                            GLES30.GL_ONE,
                            GLES30.GL_ONE,
                            GLES30.GL_ONE_MINUS_SRC_ALPHA
                        )
                        GLES30.glDrawArraysInstanced(GLES30.GL_TRIANGLES, 0, 6, 1)
                        GLES30.glBlendFuncSeparate(
                            GLES30.GL_SRC_ALPHA,
                            GLES30.GL_ONE_MINUS_SRC_ALPHA,
                            GLES30.GL_ONE,
                            GLES30.GL_ONE_MINUS_SRC_ALPHA
                        )
                        runStart += 1
                    } else {
                        var runEnd = runStart + 1
                        while (runEnd < instanceCount && !isMultiplyImage(instances, basePos, runEnd)) {
                            runEnd += 1
                        }
                        bindInstanceAttribOffset(runStart)
                        GLES30.glDrawArraysInstanced(GLES30.GL_TRIANGLES, 0, 6, runEnd - runStart)
                        runStart = runEnd
                    }
                }
                bindInstanceAttribOffset(0)
            }
            GLES30.glBindVertexArray(0)
        }
    }

    private fun isMultiplyImage(instances: ByteBuffer, basePos: Int, idx: Int): Boolean {
        val off = basePos + idx * 128
        return instances.get(off + 112).toInt() == 6 &&
            instances.get(off + 113).toInt() == 0 &&
            instances.get(off + 114).toInt() == 0 &&
            instances.get(off + 115).toInt() == 0 &&
            (instances.get(off + 116).toInt() and 32) != 0
    }

    private fun bindInstanceAttribOffset(baseInstance: Int) {
        val baseByte = baseInstance * 128
        for (loc in 0..6) {
            GLES30.glVertexAttribPointer(loc, 4, GLES30.GL_FLOAT, false, 128, baseByte + loc * 16)
        }
        GLES30.glVertexAttribIPointer(7, 4, GLES30.GL_UNSIGNED_INT, 128, baseByte + 112)
    }

    fun release() {
        if (display != EGL14.EGL_NO_DISPLAY && context != EGL14.EGL_NO_CONTEXT && surface != EGL14.EGL_NO_SURFACE) {
            if (EGL14.eglMakeCurrent(display, surface, surface, context)) {
                for (fence in fences) if (fence != 0L) GLES30.glDeleteSync(fence)
                if (program != 0) GLES30.glDeleteProgram(program)
                if (vao != 0) GLES30.glDeleteVertexArrays(1, intArrayOf(vao), 0)
                if (instanceVbo != 0) GLES30.glDeleteBuffers(1, intArrayOf(instanceVbo), 0)
                if (glyphAtlasTex != 0 || imageAtlasTex != 0) {
                    GLES30.glDeleteTextures(2, intArrayOf(glyphAtlasTex, imageAtlasTex), 0)
                }
            }
        }
        fences.fill(0L)
        nextSlot = 0
        bufferCycle.reset()
        program = 0
        vao = 0
        instanceVbo = 0
        glyphAtlasTex = 0
        imageAtlasTex = 0
        imageAtlasWidth = 1
        imageAtlasHeight = 1
        if (display != EGL14.EGL_NO_DISPLAY) {
            EGL14.eglMakeCurrent(display, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_CONTEXT)
            if (surface != EGL14.EGL_NO_SURFACE) EGL14.eglDestroySurface(display, surface)
            if (context != EGL14.EGL_NO_CONTEXT) EGL14.eglDestroyContext(display, context)
            releaseDefaultDisplay(display)
        }
        surface = EGL14.EGL_NO_SURFACE
        context = EGL14.EGL_NO_CONTEXT
        display = EGL14.EGL_NO_DISPLAY
    }

    private fun compileShader(type: Int, src: String): Int {
        val shader = GLES30.glCreateShader(type)
        if (shader == 0) return 0
        GLES30.glShaderSource(shader, src)
        GLES30.glCompileShader(shader)
        val status = IntArray(1)
        GLES30.glGetShaderiv(shader, GLES30.GL_COMPILE_STATUS, status, 0)
        if (status[0] == 0) {
            GLES30.glDeleteShader(shader)
            return 0
        }
        return shader
    }

    companion object {
        private var eglDisplayRefCount: Int = 0

        @Synchronized
        private fun acquireDefaultDisplay(): EGLDisplay {
            val dpy = EGL14.eglGetDisplay(EGL14.EGL_DEFAULT_DISPLAY)
            if (dpy == EGL14.EGL_NO_DISPLAY) return EGL14.EGL_NO_DISPLAY
            if (eglDisplayRefCount == 0) {
                val version = IntArray(2)
                if (!EGL14.eglInitialize(dpy, version, 0, version, 1)) {
                    return EGL14.EGL_NO_DISPLAY
                }
            }
            eglDisplayRefCount += 1
            return dpy
        }

        @Synchronized
        private fun releaseDefaultDisplay(dpy: EGLDisplay) {
            if (eglDisplayRefCount > 0) {
                eglDisplayRefCount -= 1
                if (eglDisplayRefCount == 0 && dpy != EGL14.EGL_NO_DISPLAY) {
                    EGL14.eglTerminate(dpy)
                }
            }
        }
    }
}

/**
 * Decides, per EGL surface, when drawFrame must present one extra frame into a back buffer of
 * the previous size. Each target size is queried once after it becomes the target, whether its
 * buffer turned out stale or not, so returning to an earlier stale size is checked again. A
 * failed query decides nothing and is retried on the next frame. Allocates nothing per frame.
 */
internal class BurinBufferCycle {
    fun interface SizeQuery { fun query(out: IntArray): Boolean }

    private val size = IntArray(2)
    private var checkedWidth = 0
    private var checkedHeight = 0

    /** Height of the stale buffer, valid after [stale] returned true. */
    val bufferHeight: Int get() = size[1]

    fun stale(pxW: Int, pxH: Int, query: SizeQuery): Boolean {
        if (checkedWidth == pxW && checkedHeight == pxH) return false
        if (!query.query(size)) {
            // An intervening target may have received a new buffer despite the failed query.
            reset()
            return false
        }
        checkedWidth = pxW
        checkedHeight = pxH
        return size[0] != pxW || size[1] != pxH
    }

    fun reset() {
        checkedWidth = 0
        checkedHeight = 0
    }
}

internal enum class BurinCpuPresentResult {
    POSTED,
    CANVAS_UNAVAILABLE,
    NATIVE_COPY_FAILED,
    SURFACE_ERROR
}

/** View-thread completion tickets. Surface cancellation invalidates in-flight swaps. */
internal class BurinRedrawCompletions {
    data class Ticket(val surface: Long, val request: Long)
    private var surface = 0L
    private var request = 0L
    private val pending = ArrayList<Pair<Long, Runnable>>()

    fun request(callback: Runnable) {
        pending.add(++request to callback)
    }

    fun hasPending(): Boolean = pending.isNotEmpty()

    fun snapshot(): Ticket? = if (pending.isEmpty()) null else Ticket(surface, request)

    fun presented(ticket: Ticket?) {
        if (ticket == null || ticket.surface != surface) return
        val completed = pending.takeWhile { it.first <= ticket.request }
        pending.subList(0, completed.size).clear()
        // Remove before invoking callbacks so reentrant requests survive.
        for ((_, callback) in completed) callback.run()
    }

    fun invalidate() {
        surface++
    }

    /** Releases every waiter. Only surface or session loss may do this. */
    fun cancel() {
        invalidate()
        val canceled = pending.toList()
        pending.clear()
        for ((_, callback) in canceled) callback.run()
    }
}


// Density rounding can leave edge pixels between the admitted surface and the
// framebuffer native derived from the admitted viewport. Clamp only that exact
// pairing, rounded as burin_android_framebuffer_size does. Any other bitmap,
// such as an independent replay resize, is a distinct viewport and is fitted.
internal fun burinClampFrame(
    w: Int, h: Int, canvasW: Int, canvasH: Int,
    surfacePxW: Int, surfacePxH: Int, logicalW: Int, logicalH: Int, dpr: Float
): Boolean {
    if (canvasW != surfacePxW || canvasH != surfacePxH) return false
    val expectedW = (logicalW.toDouble() * dpr + 0.5).toInt()
    val expectedH = (logicalH.toDouble() * dpr + 0.5).toInt()
    return w == expectedW && h == expectedH
}
