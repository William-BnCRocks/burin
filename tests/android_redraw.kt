import java.nio.ByteBuffer
import java.util.concurrent.*
import java.util.concurrent.atomic.AtomicInteger

// The script inserts the production presenter and ticket queue above main.
private class Surface {
    val entered = CountDownLatch(1)
    val draws = AtomicInteger()
    val release = CountDownLatch(1)
    var skip = false
    var fail = false
    var imageFail = false
    val imageUploads = AtomicInteger()
    var delayMs = 0L
}
// Mirrors burin_android_session_set_image_atlas: every bind, unbind or reset advances a session's
// serial, wrapping past UINT32_MAX to 1, never 0.
private class ImageSessions {
    private val atlas = HashMap<Long, Long>()
    private val serial = HashMap<Long, Long>()
    fun bind(handle: Long, images: Long): Long {
        val next = (serial[handle] ?: 0L).let { if (it == 0xFFFF_FFFFL) 1L else it + 1L }
        atlas[handle] = images
        serial[handle] = next
        return next
    }
    fun bound(handle: Long): Pair<Long, Long> = (atlas[handle] ?: 0L) to (serial[handle] ?: 0L)
    fun seed(handle: Long, binding: Long) { serial[handle] = binding }
}

// Same shape as the production snapshot the view hands to the presenter.
private class BurinImageAtlasUpdate(
    val pixels: ByteBuffer?,
    val width: Int,
    val height: Int,
    val generation: Int,
    val binding: Int
)
private class BurinGles3Renderer {
    enum class Admission { READY, BUSY, FAILED }
    lateinit var surface: Surface
    fun init(s: Surface, vs: String, fs: String): Boolean { surface = s; return vs != "fail" }
    fun beginFrame(timeoutNs: Long = 0L) = if (surface.skip) Admission.BUSY else Admission.READY
    fun uploadGlyphAtlasR8(w: Int, h: Int, bytes: ByteBuffer) = true
    fun uploadImageAtlasRgba(w: Int, h: Int, bytes: ByteBuffer?): Boolean {
        surface.imageUploads.incrementAndGet()
        return !surface.imageFail
    }
    fun drawFrame(w: Int, h: Int, lw: Float, lh: Float, bytes: ByteBuffer, count: Int): Boolean {
        surface.draws.incrementAndGet()
        surface.entered.countDown()
        check(surface.release.await(5, TimeUnit.SECONDS))
        if (surface.delayMs > 0) Thread.sleep(surface.delayMs)
        return !surface.fail
    }
    fun release() {}
}
private fun ready(p: BurinGpuPresenter) {
    val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(3)
    while (p.state == BurinGles3Renderer.Admission.BUSY) {
        check(System.nanoTime() < deadline)
        Thread.sleep(1)
    }
}
private class LegacyHolder { val surface = LegacySurface() }
private class LegacySurface { @Volatile var isValid = true }
private class LegacyRenderer {
    var retired = true
    var retiring = false
    var idle = true
    var busy = false
    var retry = false
    // When the read count reaches advanceOnRead, a worker swap completes inside that read.
    var presentReads = 0
    var advanceOnRead = 0
    var onAdvance: (() -> Unit)? = null
    // Worker interleaving over every view read of state or completedPresents: before the read
    // numbered countOnAccess returns, the swap is counted and onCount runs; before the read
    // numbered readyOnAccess returns, the job publishes READY. Production orders count first.
    var accesses = 0
    var countOnAccess = 0
    var readyOnAccess = 0
    var onCount: (() -> Unit)? = null
    private fun access() {
        if (++accesses == countOnAccess) {
            presents++
            onCount?.invoke()
        }
        if (accesses == readyOnAccess) busy = false
    }
    private var presents = 0L
    var completedPresents: Long
        get() {
            access()
            if (++presentReads == advanceOnRead) {
                presents++
                onAdvance?.invoke()
            }
            return presents
        }
        set(value) { presents = value }
    var readyAt = 0L
    var releaseAt = 0L
    fun release() { retired = true }
    // Mirrors the production hand-off: the callback runs now if the job already ended.
    var unstalled: (() -> Unit)? = null
    fun onUnstalled(callback: () -> Unit) {
        if (busy) unstalled = callback else callback()
    }
    // The blocked job ends on the worker.
    fun unstall(ok: Boolean = true) {
        busy = false
        failed = !ok
        unstalled?.also { unstalled = null }?.invoke()
    }
    fun retire(): Boolean {
        retiring = true
        return retired
    }
    fun retireWithin(ms: Long): Boolean {
        retiring = true
        if (!retired) {
            Thread.sleep(ms)
            retired = System.nanoTime() >= releaseAt
        }
        return retired
    }
    var failed = false
    val state: BurinGles3Renderer.Admission
        get() {
            access()
            return when {
                failed -> BurinGles3Renderer.Admission.FAILED
                busy -> BurinGles3Renderer.Admission.BUSY
                else -> BurinGles3Renderer.Admission.READY
            }
        }
    val needsAttention get() = when (state) {
        BurinGles3Renderer.Admission.READY -> retry
        BurinGles3Renderer.Admission.FAILED -> true
        BurinGles3Renderer.Admission.BUSY -> false
    }
    fun awaitAdmission(ms: Long): BurinGles3Renderer.Admission {
        if (!idle) {
            Thread.sleep(ms)
            idle = System.nanoTime() >= readyAt
        }
        return if (failed) BurinGles3Renderer.Admission.FAILED else
            if (idle) BurinGles3Renderer.Admission.READY else BurinGles3Renderer.Admission.BUSY
    }
}
// Monotonic clock and sleeper of the extracted surfaceRedrawNeeded; the script substitutes it
// for System.nanoTime and Thread.sleep. Real time unless a test installs a ManualClock.
private open class LegacyClock {
    open fun nanoTime() = System.nanoTime()
    open fun sleep(ms: Long) = Thread.sleep(ms)
}
// Virtual time that only advances when slept on, so budgets run deterministically and instantly.
private class ManualClock : LegacyClock() {
    var now = TimeUnit.SECONDS.toNanos(1000)
    private var calls = 0
    // Hang safeguard: a retry loop that never reaches its deadline fails instead of spinning.
    private fun tick() = check(++calls < 1_000_000) { "Legacy redraw never reached its deadline" }
    override fun nanoTime(): Long { tick(); return now }
    override fun sleep(ms: Long) {
        tick()
        if (Thread.interrupted()) throw InterruptedException()
        now += TimeUnit.MILLISECONDS.toNanos(ms)
    }
}
private class Metrics { var density = 1f }
private class Resources { val displayMetrics = Metrics() }
private object Choreographer {
    var callbacks = 0
    fun getInstance() = this
    fun postFrameCallback(callback: Any) { callbacks++ }
    fun removeFrameCallback(callback: Any) {}
}
private object Build {
    object VERSION { var SDK_INT = 26 }
    object VERSION_CODES { const val O = 26 }
}
private class Rect(val left: Int, val top: Int, val right: Int, val bottom: Int)
private object Shader { enum class TileMode { CLAMP } }
private class BitmapShader(b: Bitmap, x: Shader.TileMode, y: Shader.TileMode)
private class Paint { var shader: BitmapShader? = null }
private class Bitmap(val width: Int, val height: Int) {
    enum class Config { ARGB_8888 }
    fun recycle() {}
    fun setPixels(pixels: IntArray, offset: Int, stride: Int, x: Int, y: Int, w: Int, h: Int) {}
    companion object { fun createBitmap(w: Int, h: Int, config: Config) = Bitmap(w, h) }
}
private class Canvas(val width: Int = 96, val height: Int = 64) {
    var clamped = false
    var fitted = false
    fun drawPaint(paint: Paint) { clamped = true }
    fun drawBitmap(bitmap: Bitmap, src: Rect?, dst: Rect, paint: Paint?) { fitted = true }
}
private class PostHolder {
    var failLock = false
    var nullLock = false
    var failPost = false
    var lockCalls = 0
    var canvas = Canvas()
    fun lockCanvas(): Canvas? {
        lockCalls++
        if (failLock) throw IllegalArgumentException("lost")
        if (nullLock) return null
        return canvas
    }
    fun unlockCanvasAndPost(canvas: Canvas) { if (failPost) throw IllegalArgumentException("lost") }
}
private class PostProbe {
    val holder = PostHolder()
    val resources = Resources()
    var presentPixels = IntArray(0)
    val presentDims = IntArray(2)
    var presentBitmap: Bitmap? = null
    val pixelPaint = Paint()
    var w = 96
    var h = 64
    // Admitted surface and viewport, as admitSurface records them.
    var surfacePxWidth = 96
    var surfacePxHeight = 64
    var fbWidth = 96
    var fbHeight = 64
    var surfaceDpr = 1f
    var failCopy = false
    fun nativeCopyFramebufferArgb(handle: Long, pixels: IntArray, dims: IntArray): Int {
        if (failCopy) return -1
        dims[0] = w; dims[1] = h
        return if (pixels.size < w*h) -2 else w*h
    }
    // INSERT_POST
}
private class ResizeProbe {
    var cpuFallbackPending = false
    var eglRetireStartedNs = 0L
    var gpuWaitElapsedNs = 0L
    var gpuWaitSampleNs = 0L
    var lastGpuPresentCount = 0L
    var stalledRenderer: LegacyRenderer? = null
    var legacyRedrawError: String? = null
    val pixelPaint = Paint()
    var presentBitmap: Bitmap? = null
    var detached = 0
    var destroyed = 0
    val detachedHandles = ArrayList<Long>()
    val destroyedHandles = ArrayList<Long>()
    // Ordered image atlas binding, detach and destroy calls.
    val sessionCalls = ArrayList<String>()
    fun nativeSurfaceDetach(handle: Long) { detached++; detachedHandles.add(handle); sessionCalls.add("detach $handle") }
    fun nativeDestroy(handle: Long) { destroyed++; destroyedHandles.add(handle); sessionCalls.add("destroy $handle") }
    var lifecycleTerminated = false
    val holder = LegacyHolder()
    var lifecycleActive = true
    var surfaceExists = true
    var surfaceAttached = true
    var sessionRemoved = false
    var surfaceCpuOnly = false
    var ownsNativeSession = true
    var preferGpuInstanced = false
    var systemFontsLoaded = false
    var width = 96
    var height = 64
    var hasCachedInsets = false
    var cachedSafeTop = 0f
    var cachedSafeRight = 0f
    var cachedSafeBottom = 0f
    var cachedSafeLeft = 0f
    var cachedImeBottom = 0f
    var cachedImeVisible = 0
    val LIFECYCLE_BACKGROUND = 2
    val LIFECYCLE_TERMINATED = 3
    val LIFECYCLE_FOREGROUND = 1
    var lifecycleSelectsGpu = false
    fun nativeOnLifecycle(handle: Long, state: Int) {
        if (lifecycleSelectsGpu) gpu = true
    }
    val fontLoads = ArrayList<Long>()
    val insetHandles = ArrayList<Long>()
    fun nativeLoadSystemFonts(handle: Long): Int { fontLoads.add(handle); return 0 }
    fun nativeSetWindowInsets(h: Long, t: Float, r: Float, b: Float, l: Float, ib: Float, iv: Int) {
        insetHandles.add(h)
    }
    var a11yResets = 0
    fun resetA11yProjectionState(notify: Boolean) { a11yResets++ }
    var pendingImageAtlas = 0L
    var installedImageAtlas = 0L
    var installedImageBinding = 0L
    var imageAtlasAccepted = true
    val imageBindings = ArrayList<Pair<Long, Long>>()
    // Native image bindings per session handle. Views probing one shared session share one instance.
    var imageSessions = ImageSessions()
    fun nativeReleaseImageAtlas(handle: Long, expected: Long, binding: Long) {
        if (imageSessions.bound(handle) == (expected to binding)) nativeBindImageAtlas(handle, 0L)
    }
    fun nativeBindImageAtlas(handle: Long, images: Long): Long {
        imageBindings.add(handle to images)
        sessionCalls.add("image $handle $images")
        return if (imageAtlasAccepted) imageSessions.bind(handle, images) else -1L
    }

    var redrawPending = false
    var nativeHandle = 1L
    val resources = Resources()
    var surfacePxWidth = 96
    var surfacePxHeight = 64
    var surfaceDpr = 1f
    var fbWidth = 96
    var fbHeight = 64
    var observedPxWidth = 96
    var observedPxHeight = 64
    var observedDpr = 1f
    var presentationError: String? = null
    var running = true
    var lastFrameNs = 0L
    var accepted = true
    var cpuModeAccepted: Boolean? = null
    var attachAccepted = true
    var attachSelectsGpu = false
    var resizeSelectsGpu = false
    var createAccepted = true
    // Native may create a CPU session even when GPU mode was requested.
    var createFallsBackToCpu = false
    var lastCreatedGpuMode: Boolean? = null
    var nextCreatedHandle = 10L
    var attachCalls = 0
    var resizeCalls = 0
    var createdSessions = 0
    var initGpuCalls = 0
    var gpu = false
    var initGpuOk = true
    var gpuRenderer: LegacyRenderer? = null
    val redrawCompletions = BurinRedrawCompletions()
    fun nativeCreateWithMode(w: Int, h: Int, scale: Float, gpuMode: Boolean): Long {
        createdSessions++
        lastCreatedGpuMode = gpuMode
        if (createAccepted) gpu = gpuMode && !createFallsBackToCpu
        return if (createAccepted) nextCreatedHandle++ else 0L
    }
    val attaches = ArrayList<List<Number>>()
    fun nativeSurfaceAttach(handle: Long, w: Int, h: Int, scale: Float): Int {
        attachCalls++
        attaches.add(listOf(handle, w, h, scale))
        if (!attachAccepted) return -1
        if (attachSelectsGpu) gpu = true
        return 0
    }
    val resizes = ArrayList<List<Number>>()
    fun nativeResize(handle: Long, w: Int, h: Int, scale: Float, orientation: Int): Int {
        resizeCalls++
        resizes.add(listOf(handle, w, h, scale, orientation))
        if (!accepted) return -1
        if (resizeSelectsGpu) gpu = true
        return 0
    }
    fun nativeIsGpuMode(handle: Long) = if (gpu) 1 else 0
    // CPU sessions the host itself switched into GPU mode. Native then releases the framebuffer
    // a raw CPU callback draws into.
    var cpuFramebufferReleases = 0
    fun nativeSetGpuMode(handle: Long, enabled: Boolean): Int {
        val allow = if (!enabled) (cpuModeAccepted ?: accepted) else accepted
        if (!allow) return -1
        if (enabled && !gpu) cpuFramebufferReleases++
        gpu = enabled
        return 0
    }
    // The script inserts the production initGpuRenderer as productionInitGpuRenderer, so the
    // mode it leaves behind is the production one. Failed EGL setup surfaces as missing shaders.
    fun initGpuRenderer(handle: Long, surface: LegacySurface): Boolean {
        initGpuCalls++
        return productionInitGpuRenderer(handle, surface)
    }
    fun nativeGetGles3VertexShader(): String? = if (initGpuOk) "vs" else null
    fun nativeGetGles3FragmentShader(): String? = "fs"
    // Mode of each nativeStepFrame. A CPU step is where the raw CPU callback draws.
    val stepModes = ArrayList<Boolean>()
    fun nativeStepFrame(handle: Long, dt: Long): Int {
        stepModes.add(gpu)
        return 1
    }
    fun nativeTakeDamage(handle: Long, requested: Boolean) = requested
    var lastA11yGen = 0L
    var lastA11yContentHash = 0L
    var a11yBindingGen = 0L
    fun nativeA11yGetGeneration(handle: Long) = 0L
    fun nativeA11yGetContentHash(handle: Long) = 0L
    fun retireA11yVirtualBindings(generation: Long) {}
    fun sendAccessibilityEvent(kind: Int) {}
    var gpuSubmits = 0
    var cpuPosts = 0
    fun presentGpuInstanced(handle: Long, renderer: LegacyRenderer): Boolean {
        check(gpu)
        if (renderer.state == BurinGles3Renderer.Admission.FAILED) return false
        gpuSubmits++
        renderer.completedPresents++
        redrawPending = false
        redrawCompletions.presented(redrawCompletions.snapshot())
        return true
    }
    fun presentCurrentFramebufferResult(handle: Long): BurinCpuPresentResult {
        check(!gpu)
        cpuPosts++
        return BurinCpuPresentResult.POSTED
    }
    val posted = ArrayList<() -> Unit>()
    fun post(action: () -> Unit): Boolean = posted.add(action)
    // INSERT_RESIZE
}
private object AccessibilityEvent { const val TYPE_WINDOW_CONTENT_CHANGED = 2048 }
private class FrameProbe {
    val holder = LegacyHolder()
    var running = true
    var lifecycleActive = true
    var lifecycleTerminated = false
    var surfaceExists = true
    var surfaceAttached = true
    var sessionRemoved = false
    var surfaceCpuOnly = false
    var ownsNativeSession = true
    var presentationError: String? = null
    var legacyRedrawError: String? = null
    var nativeHandle = 1L
    var lastFrameNs = 0L
    var redrawPending = true
    var cpuFallbackPending = false
    var eglRetireStartedNs = 0L
    var gpuWaitElapsedNs = 0L
    var gpuWaitSampleNs = 0L
    var lastGpuPresentCount = 0L
    var stalledRenderer: LegacyRenderer? = null
    // Accepted and observed geometry agree here, so requestRedraw never resizes.
    var surfacePxWidth = 96
    var surfacePxHeight = 64
    var surfaceDpr = 1f
    var fbWidth = 96
    var fbHeight = 64
    var observedPxWidth = 96
    var observedPxHeight = 64
    var observedDpr = 1f
    fun nativeResize(handle: Long, w: Int, h: Int, scale: Float, orientation: Int): Int = error("unexpected resize")
    // Attached throughout, so requestRedraw never readmits.
    fun admitSurface(): Unit = error("unexpected admission")
    // Waiters the last blocked swap was submitted with, as production snapshots them.
    var submitted: BurinRedrawCompletions.Ticket? = null
    val LIFECYCLE_FOREGROUND = 1
    val LIFECYCLE_BACKGROUND = 2
    val LIFECYCLE_TERMINATED = 3
    fun nativeOnLifecycle(handle: Long, state: Int) {}
    val redrawCompletions = BurinRedrawCompletions()
    var lastA11yGen = 0L
    var lastA11yContentHash = 0L
    var a11yBindingGen = 0L
    var gpu = false
    var gpuOnFirstFrame: Boolean? = null
    var gpuOnEveryFrame: Boolean? = null
    var acceptCpuMode = true
    var gpuRenderer: LegacyRenderer? = null
    var steps = 0
    var stepResult = 1
    var nativeDamage = false
    var stepProducesDamage = false
    var failedInit = false
    var created = 0
    var fallbacks = 0
    var gpuSubmits = 0
    var gpuSubmitMode = 0 // 0=succeed, 1=block swap (BUSY), 2=fence retry (READY+retry), 3=fail
    var copy = true
    var failures = 0
    var posts = 0
    fun nativeStepFrame(handle: Long, dt: Long): Int {
        steps++
        val selection = gpuOnEveryFrame ?: if (steps == 1) gpuOnFirstFrame else null
        if (selection != null) gpu = selection
        if (stepProducesDamage) nativeDamage = true
        return stepResult
    }
    fun nativeTakeDamage(handle: Long, requested: Boolean): Boolean {
        val pending = requested || nativeDamage
        nativeDamage = false
        return pending
    }
    fun nativeA11yGetGeneration(handle: Long) = 0L
    fun nativeA11yGetContentHash(handle: Long) = 0L
    fun retireA11yVirtualBindings(generation: Long) {}
    fun sendAccessibilityEvent(kind: Int) {}
    fun nativeIsGpuMode(handle: Long) = if (gpu) 1 else 0
    fun nativeSetGpuMode(handle: Long, enabled: Boolean): Int {
        if (!enabled && !acceptCpuMode) return -1
        gpu = enabled
        fallbacks++
        return 0
    }
    fun initGpuRenderer(handle: Long, surface: LegacySurface): Boolean {
        created++
        if (failedInit) return false
        gpuRenderer = LegacyRenderer()
        lastGpuPresentCount = 0L
        return true
    }
    fun presentGpuInstanced(handle: Long, renderer: LegacyRenderer): Boolean {
        when (renderer.state) {
            BurinGles3Renderer.Admission.BUSY -> return true
            BurinGles3Renderer.Admission.FAILED -> return false
            BurinGles3Renderer.Admission.READY -> Unit
        }
        gpuSubmits++
        return when (gpuSubmitMode) {
            1 -> {
                // Mirrors production: only this swap's success may complete these waiters.
                submitted = redrawCompletions.snapshot()
                renderer.busy = true
                renderer.retry = false
                redrawPending = false
                true
            }
            2 -> {
                renderer.busy = false
                renderer.retry = true
                redrawPending = false
                true
            }
            3 -> false
            else -> {
                val completion = redrawCompletions.snapshot()
                renderer.busy = false
                renderer.retry = false
                renderer.completedPresents++
                redrawPending = false
                redrawCompletions.presented(completion)
                true
            }
        }
    }
    var copyResult: BurinCpuPresentResult? = null
    var presentAttempts = 0
    fun presentCurrentFramebufferResult(handle: Long): BurinCpuPresentResult {
        check(!gpu)
        presentAttempts++
        copyResult?.let { return it }
        if (failures > 0) { failures--; return BurinCpuPresentResult.CANVAS_UNAVAILABLE }
        if (!copy) return BurinCpuPresentResult.CANVAS_UNAVAILABLE
        posts++
        return BurinCpuPresentResult.POSTED
    }
    // Stands in for View.post: runs only when a test drains it.
    val posted = ArrayList<() -> Unit>()
    fun post(action: () -> Unit): Boolean = posted.add(action)
    fun drainPosts() { while (posted.isNotEmpty()) posted.removeAt(0)() }
    // INSERT_FRAME
}
private class LegacyProbe {
    val holder = LegacyHolder()
    var cpuFallbackPending = false
    var eglRetireStartedNs = 0L
    var gpuWaitElapsedNs = 0L
    var gpuWaitSampleNs = 0L
    var lastGpuPresentCount = 0L
    @Volatile var lifecycleActive = true
    @Volatile var surfaceExists = true
    @Volatile var surfaceAttached = true
    var sessionRemoved = false
    var surfaceCpuOnly = false
    var ownsNativeSession = true
    var copyReadyAt = 0L
    var clock = LegacyClock()
    var created = 0
    var fallbacks = 0
    @Volatile var running = true
    var nativeHandle = 1L
    var lastFrameNs = 0L
    @Volatile var redrawPending = false
    val redrawCompletions = BurinRedrawCompletions()
    var lastA11yGen = 0L
    var lastA11yContentHash = 0L
    var a11yBindingGen = 0L
    var gpuRenderer: LegacyRenderer? = null
    var gpu = false
    @Volatile var copy = true
    @Volatile var copyResult: BurinCpuPresentResult? = null
    @Volatile var posts = 0
    var gpuPosts = 0
    var failures = 0
    var nativeDamage = false
    var stepProducesDamage = true
    fun nativeIsGpuMode(handle: Long) = if (gpu) 1 else 0
    fun nativeA11yGetGeneration(handle: Long) = 0L
    fun nativeA11yGetContentHash(handle: Long) = 0L
    fun retireA11yVirtualBindings(generation: Long) {}
    fun sendAccessibilityEvent(kind: Int) {}
    var steps = 0
    var stepResult = 1
    var modeOnFirstStep: Boolean? = null
    var modeOnEveryStep: Boolean? = null
    var acceptCpuMode = true
    var onPresentAttempt: (() -> Unit)? = null
    var failInit = false
    var rejectInit = false
    fun nativeStepFrame(handle: Long, dt: Long): Int {
        steps++
        val selection = modeOnEveryStep ?: if (steps == 1) modeOnFirstStep else null
        if (selection != null) gpu = selection
        if (stepProducesDamage) nativeDamage = true
        return stepResult
    }
    fun nativeTakeDamage(handle: Long, requested: Boolean): Boolean {
        val pending = requested || nativeDamage
        nativeDamage = false
        return pending
    }
    fun nativeSetGpuMode(handle: Long, enabled: Boolean): Int {
        if (!enabled) fallbacks++
        if (!enabled && !acceptCpuMode) return -1
        gpu = enabled
        return 0
    }
    fun presentCurrentFramebufferResult(handle: Long): BurinCpuPresentResult {
        check(!gpu)
        onPresentAttempt?.invoke()
        copyResult?.let { return it }
        if (clock.nanoTime() < copyReadyAt) return BurinCpuPresentResult.CANVAS_UNAVAILABLE
        if (failures > 0) { failures--; return BurinCpuPresentResult.CANVAS_UNAVAILABLE }
        if (copy) {
            posts++
            return BurinCpuPresentResult.POSTED
        }
        return BurinCpuPresentResult.CANVAS_UNAVAILABLE
    }
    fun presentCurrentFramebuffer(handle: Long): Boolean =
        presentCurrentFramebufferResult(handle) == BurinCpuPresentResult.POSTED
    val error: String? get() = presentationError
    @Volatile var presentationError: String? = null
    @Volatile var legacyRedrawError: String? = null
    var lifecycleTerminated = false
    var stalledRenderer: LegacyRenderer? = null
    // Accepted and observed geometry agree here, so requestRedraw never resizes.
    var surfacePxWidth = 96
    var surfacePxHeight = 64
    var surfaceDpr = 1f
    var fbWidth = 96
    var fbHeight = 64
    var observedPxWidth = 96
    var observedPxHeight = 64
    var observedDpr = 1f
    fun nativeResize(handle: Long, w: Int, h: Int, scale: Float, orientation: Int): Int = error("unexpected resize")
    // Attached throughout, so requestRedraw never readmits.
    fun admitSurface(): Unit = error("unexpected admission")
    var swap = true
    fun initGpuRenderer(handle: Long, surface: LegacySurface): Boolean {
        created++
        if (rejectInit) return false
        gpuRenderer = LegacyRenderer().apply { failed = failInit }
        lastGpuPresentCount = 0L
        return true
    }
    fun presentGpuInstanced(handle: Long, renderer: LegacyRenderer): Boolean {
        check(gpu)
        if (renderer.state == BurinGles3Renderer.Admission.FAILED) return false
        if (swap) {
            gpuPosts++
            renderer.completedPresents++
            redrawPending = false
            redrawCompletions.presented(redrawCompletions.snapshot())
        }
        return swap
    }
    val posted = ArrayList<() -> Unit>()
    fun post(action: () -> Unit): Boolean = posted.add(action)
    // INSERT_LEGACY
}
fun main() {
    val post = PostProbe()
    post.holder.failLock = true
    check(!post.presentCurrentFramebuffer(1))
    post.holder.failLock = false
    post.holder.nullLock = true
    check(!post.presentCurrentFramebuffer(1))
    post.holder.nullLock = false
    post.holder.failPost = true
    check(!post.presentCurrentFramebuffer(1))
    post.holder.failPost = false
    check(post.presentCurrentFramebuffer(1) && post.holder.canvas.clamped)
    post.w = 48; post.h = 32
    check(post.presentCurrentFramebuffer(1) && post.holder.canvas.fitted)
    val locksBeforeCopyFail = post.holder.lockCalls
    post.failCopy = true
    check(post.presentCurrentFramebufferResult(1) == BurinCpuPresentResult.NATIVE_COPY_FAILED &&
        !post.presentCurrentFramebuffer(1) && post.holder.lockCalls == locksBeforeCopyFail)
    post.failCopy = false
    post.holder.nullLock = true
    check(post.presentCurrentFramebufferResult(1) == BurinCpuPresentResult.CANVAS_UNAVAILABLE)
    post.holder.nullLock = false
    post.holder.failLock = true
    check(post.presentCurrentFramebufferResult(1) == BurinCpuPresentResult.SURFACE_ERROR)
    post.holder.failLock = false
    post.holder.failPost = true
    check(post.presentCurrentFramebufferResult(1) == BurinCpuPresentResult.SURFACE_ERROR)
    post.holder.failPost = false
    check(post.presentCurrentFramebufferResult(1) == BurinCpuPresentResult.POSTED)
    // An independent one-pixel replay resize at 1x is a distinct viewport: fit, never crop.
    post.w = 95; post.h = 64
    post.holder.canvas = Canvas(96, 64)
    check(post.presentCurrentFramebuffer(1) && post.holder.canvas.fitted && !post.holder.canvas.clamped)
    // The admitted framebuffer itself still clamps.
    post.w = 96
    post.holder.canvas = Canvas(96, 64)
    check(post.presentCurrentFramebuffer(1) && post.holder.canvas.clamped && !post.holder.canvas.fitted)
    // Actual density rounding: 1080x1900 at 1.625 admits 664x1169 dp, which native sizes 1079x1900.
    post.surfacePxWidth = 1080; post.surfacePxHeight = 1900
    post.fbWidth = 664; post.fbHeight = 1169; post.surfaceDpr = 1.625f
    post.w = 1079; post.h = 1900
    post.holder.canvas = Canvas(1080, 1900)
    check(post.presentCurrentFramebuffer(1) && post.holder.canvas.clamped && !post.holder.canvas.fitted)
    // A canvas that is not the admitted surface is fitted even at the expected bitmap size.
    post.holder.canvas = Canvas(1081, 1900)
    check(post.presentCurrentFramebuffer(1) && post.holder.canvas.fitted && !post.holder.canvas.clamped)

    val resize = ResizeProbe()
    val resizeHolder = LegacyHolder()
    var canceled = 0
    resize.redrawCompletions.request(Runnable { canceled++ })
    resize.accepted = false
    resize.surfaceChanged(resizeHolder, 0, 100000, 100000)
    // A fault on the attached surface reports the failure but posts nothing.
    check(!resize.running && canceled == 0 && resize.redrawCompletions.hasPending() &&
        resize.surfacePxWidth == 96 && resize.fbWidth == 96)
    resize.onLifecycle(resize.LIFECYCLE_FOREGROUND)
    check(!resize.running && resize.presentationError != null) // A resize failure survives a foreground transition.
    resize.onLifecycle(resize.LIFECYCLE_BACKGROUND)
    resize.accepted = true
    resize.redrawPending = false
    resize.surfaceChanged(resizeHolder, 0, 48, 32)
    check(!resize.running && resize.presentationError == null && resize.redrawPending) // Resizing cannot unpause.
    resize.redrawPending = false
    resize.onLifecycle(resize.LIFECYCLE_FOREGROUND)
    check(resize.running && resize.presentationError == null && resize.fbWidth == 48 && resize.redrawPending)
    // Actual teardown guard: surfaceDestroyed clears physical existence; later surfaceChanged is rejected.
    resize.surfaceDestroyed(resizeHolder)
    check(!resize.surfaceExists && !resize.surfaceAttached && !resize.running && canceled == 1)
    val resizesBeforeDestroy = resize.resizeCalls
    val attachesBeforeDestroy = resize.attachCalls
    resize.surfaceChanged(resizeHolder, 0, 24, 16)
    resize.onLifecycle(resize.LIFECYCLE_FOREGROUND)
    check(!resize.running && !resize.surfaceExists && !resize.surfaceAttached &&
        resize.fbWidth == 48 && resize.resizeCalls == resizesBeforeDestroy &&
        resize.attachCalls == attachesBeforeDestroy)
    resize.surfaceExists = true
    resize.surfaceAttached = true
    resize.accepted = false
    check(!resize.fallbackToCpu(1) && !resize.running)
    resize.accepted = true
    check(resize.fallbackToCpu(1))

    // Finding 1: Initial surface admission failure followed by smaller valid surfaceChanged retry.
    val initialReject = ResizeProbe().apply {
        surfaceExists = false
        surfaceAttached = false
        running = false
        width = 100000
        height = 100000
        attachAccepted = false
    }
    initialReject.surfaceCreated(initialReject.holder)
    check(initialReject.surfaceExists && !initialReject.surfaceAttached &&
        !initialReject.running && initialReject.presentationError != null &&
        initialReject.attachCalls == 1 && initialReject.fbWidth == 96)
    initialReject.onLifecycle(initialReject.LIFECYCLE_FOREGROUND)
    check(!initialReject.running && initialReject.presentationError != null)
    initialReject.requestRedraw() // Retries admission at the observed size, rejected again.
    check(!initialReject.running && !initialReject.surfaceAttached && initialReject.presentationError != null &&
        initialReject.attachCalls == 2)
    // Still-too-large surfaceChanged stays rejected.
    initialReject.surfaceChanged(initialReject.holder, 0, 50000, 50000)
    check(initialReject.surfaceExists && !initialReject.surfaceAttached &&
        !initialReject.running && initialReject.presentationError != null && initialReject.attachCalls == 3)
    // Smaller valid surfaceChanged admits and restarts when active.
    initialReject.attachAccepted = true
    val admitCallbacksBefore = Choreographer.callbacks
    initialReject.surfaceChanged(initialReject.holder, 0, 48, 32)
    check(initialReject.surfaceExists && initialReject.surfaceAttached && initialReject.running &&
        initialReject.presentationError == null && initialReject.fbWidth == 48 &&
        initialReject.fbHeight == 32 && initialReject.surfacePxWidth == 48 &&
        initialReject.surfacePxHeight == 32 && initialReject.attachCalls == 4 &&
        Choreographer.callbacks == admitCallbacksBefore + 1)
    // Background pause preserved when smaller retry succeeds while paused.
    val bgReject = ResizeProbe().apply {
        surfaceExists = false
        surfaceAttached = false
        running = false
        lifecycleActive = false
        attachAccepted = false
    }
    bgReject.surfaceCreated(bgReject.holder)
    check(bgReject.surfaceExists && !bgReject.surfaceAttached && !bgReject.running)
    bgReject.attachAccepted = true
    bgReject.surfaceChanged(bgReject.holder, 0, 64, 48)
    check(bgReject.surfaceExists && bgReject.surfaceAttached && !bgReject.running &&
        bgReject.presentationError == null && bgReject.fbWidth == 64)
    bgReject.onLifecycle(bgReject.LIFECYCLE_FOREGROUND)
    check(bgReject.running && bgReject.fbWidth == 64)
    // View-owned session creation rejected at too-large initial size, then admitted on smaller retry.
    val viewOwnedReject = ResizeProbe().apply {
        nativeHandle = 0L
        ownsNativeSession = true
        surfaceExists = false
        surfaceAttached = false
        running = false
        createAccepted = false
    }
    viewOwnedReject.surfaceCreated(viewOwnedReject.holder)
    check(viewOwnedReject.surfaceExists && !viewOwnedReject.surfaceAttached &&
        viewOwnedReject.nativeHandle == 0L && !viewOwnedReject.running &&
        viewOwnedReject.presentationError != null)
    viewOwnedReject.createAccepted = true
    viewOwnedReject.surfaceChanged(viewOwnedReject.holder, 0, 40, 30)
    check(viewOwnedReject.surfaceExists && viewOwnedReject.surfaceAttached &&
        viewOwnedReject.nativeHandle != 0L && viewOwnedReject.running &&
        viewOwnedReject.presentationError == null && viewOwnedReject.fbWidth == 40)

    // View-owned creation fails on surfaceCreated and surfaceChanged. An explicit requestRedraw
    // after repair retries creation on the live surface at the observed geometry and density;
    // the pending waiter completes exactly once, on the new session's presentation.
    fun failedCreation(active: Boolean) = ResizeProbe().apply {
        nativeHandle = 0L
        ownsNativeSession = true
        surfaceExists = false
        surfaceAttached = false
        running = false
        lifecycleActive = active
        createAccepted = false
    }
    val createRetry = failedCreation(active = true)
    createRetry.surfaceCreated(createRetry.holder)
    var createRetryDone = 0
    createRetry.surfaceRedrawNeededAsync(createRetry.holder, Runnable { createRetryDone++ })
    createRetry.resources.displayMetrics.density = 2f
    createRetry.surfaceChanged(createRetry.holder, 0, 80, 60)
    check(createRetry.createdSessions == 2 && createRetry.nativeHandle == 0L &&
        !createRetry.surfaceAttached && !createRetry.running && createRetry.presentationError != null &&
        createRetryDone == 0 && createRetry.redrawCompletions.hasPending())
    createRetry.requestRedraw() // Not repaired yet: fails again, waiter kept.
    check(createRetry.createdSessions == 3 && createRetry.nativeHandle == 0L && !createRetry.running &&
        createRetry.presentationError != null && createRetryDone == 0 && createRetry.redrawCompletions.hasPending())
    createRetry.createAccepted = true
    val createRetryCbBefore = Choreographer.callbacks
    createRetry.requestRedraw()
    val createdHandle = createRetry.nativeHandle
    check(createRetry.createdSessions == 4 && createdHandle != 0L && createRetry.ownsNativeSession &&
        createRetry.attaches == listOf(listOf<Number>(createdHandle, 40, 30, 2f)) &&
        createRetry.surfaceAttached && createRetry.running && createRetry.presentationError == null &&
        createRetry.fbWidth == 40 && createRetry.surfacePxWidth == 80 && createRetry.surfaceDpr == 2f &&
        Choreographer.callbacks == createRetryCbBefore + 1 &&
        createRetryDone == 0 && createRetry.redrawCompletions.hasPending())
    createRetry.redrawCompletions.presented(createRetry.redrawCompletions.snapshot())
    createRetry.redrawCompletions.presented(createRetry.redrawCompletions.snapshot())
    check(createRetryDone == 1 && !createRetry.redrawCompletions.hasPending())
    // The same healthy handle is idempotent.
    createRetry.requestRedraw()
    check(createRetry.createdSessions == 4 && createRetry.nativeHandle == createdHandle &&
        createRetry.attaches.size == 1 && Choreographer.callbacks == createRetryCbBefore + 1)
    // Paused: the retry creates and admits without unpausing; foreground resumes.
    val createPaused = failedCreation(active = false)
    createPaused.surfaceCreated(createPaused.holder)
    var createPausedDone = 0
    createPaused.surfaceRedrawNeededAsync(createPaused.holder, Runnable { createPausedDone++ })
    createPaused.surfaceChanged(createPaused.holder, 0, 96, 64)
    createPaused.createAccepted = true
    val createPausedCbBefore = Choreographer.callbacks
    createPaused.requestRedraw()
    check(createPaused.createdSessions == 3 && createPaused.nativeHandle != 0L && createPaused.surfaceAttached &&
        !createPaused.running && createPaused.presentationError == null &&
        Choreographer.callbacks == createPausedCbBefore && createPausedDone == 0)
    createPaused.onLifecycle(createPaused.LIFECYCLE_FOREGROUND)
    check(createPaused.running && Choreographer.callbacks == createPausedCbBefore + 1 && createPausedDone == 0)
    // A borrowed session not provided yet is never fabricated.
    val createBorrowed = ResizeProbe().apply {
        nativeHandle = 0L
        ownsNativeSession = false
        surfaceAttached = false
        running = false
        presentationError = "borrowed fault"
    }
    createBorrowed.requestRedraw()
    check(createBorrowed.createdSessions == 0 && createBorrowed.attachCalls == 0 &&
        createBorrowed.nativeHandle == 0L && !createBorrowed.running)
    // Explicit removal, an invalid surface, a destroyed surface or termination never create.
    val createRemoved = failedCreation(active = true)
    createRemoved.createAccepted = true
    createRemoved.surfaceCreated(createRemoved.holder)
    createRemoved.attachNativeSession(0L)
    createRemoved.failPresentation("removed")
    createRemoved.requestRedraw()
    check(createRemoved.createdSessions == 1 && createRemoved.nativeHandle == 0L &&
        createRemoved.attachCalls == 1 && !createRemoved.running)
    val createInvalid = failedCreation(active = true)
    createInvalid.surfaceCreated(createInvalid.holder)
    createInvalid.createAccepted = true
    createInvalid.holder.surface.isValid = false
    createInvalid.requestRedraw()
    check(createInvalid.createdSessions == 1 && createInvalid.nativeHandle == 0L && !createInvalid.running)
    val createDestroyed = failedCreation(active = true)
    createDestroyed.surfaceCreated(createDestroyed.holder)
    var createDestroyedDone = 0
    createDestroyed.surfaceRedrawNeededAsync(createDestroyed.holder, Runnable { createDestroyedDone++ })
    createDestroyed.surfaceDestroyed(createDestroyed.holder)
    createDestroyed.createAccepted = true
    createDestroyed.requestRedraw()
    check(createDestroyed.createdSessions == 1 && createDestroyed.nativeHandle == 0L &&
        !createDestroyed.running && createDestroyedDone == 1)
    val createTerminated = failedCreation(active = true)
    createTerminated.surfaceCreated(createTerminated.holder)
    createTerminated.onLifecycle(createTerminated.LIFECYCLE_TERMINATED)
    createTerminated.createAccepted = true
    createTerminated.requestRedraw()
    check(createTerminated.createdSessions == 1 && createTerminated.nativeHandle == 0L &&
        !createTerminated.running)

    // Finding 2: Attaching healthy session B after session A failed on a live admitted surface.
    val replaceFailed = ResizeProbe().apply {
        ownsNativeSession = false
        nativeHandle = 1L
        presentationError = "session A failed"
        legacyRedrawError = "stale legacy"
        cpuFallbackPending = true
        eglRetireStartedNs = 123L
        gpuWaitElapsedNs = 456L
        gpuWaitSampleNs = 789L
        running = false
        gpuRenderer = LegacyRenderer().apply { retired = false }
    }
    val prevRenderer = replaceFailed.gpuRenderer!!
    // Re-attaching the same failed handle must not clear error or restart.
    replaceFailed.attachNativeSession(1L, takeOwnership = false)
    check(replaceFailed.presentationError != null && !replaceFailed.running && !prevRenderer.retiring)
    // Attaching healthy session B clears A's recovery state and schedules B.
    val replaceCbBefore = Choreographer.callbacks
    replaceFailed.attachNativeSession(2L, takeOwnership = false)
    check(replaceFailed.nativeHandle == 2L && replaceFailed.presentationError == null &&
        replaceFailed.legacyRedrawError == null && !replaceFailed.cpuFallbackPending &&
        replaceFailed.eglRetireStartedNs == 0L && replaceFailed.gpuWaitElapsedNs == 0L &&
        replaceFailed.gpuWaitSampleNs == 0L && replaceFailed.running && replaceFailed.redrawPending &&
        replaceFailed.detached == 1 && prevRenderer.retiring &&
        Choreographer.callbacks == replaceCbBefore + 1)
    // Replacing an active session invalidates A's tickets without completing valid-surface promises.
    var replacePromiseDone = 0
    replaceFailed.surfaceRedrawNeededAsync(replaceFailed.holder, Runnable { replacePromiseDone++ })
    val sessionATicket = replaceFailed.redrawCompletions.snapshot()
    val runningCbBefore = Choreographer.callbacks
    replaceFailed.attachNativeSession(3L, takeOwnership = false)
    check(replacePromiseDone == 0 && Choreographer.callbacks == runningCbBefore)
    replaceFailed.redrawCompletions.presented(sessionATicket)
    check(replacePromiseDone == 0) // Old ticket from session A cannot complete valid-surface promise.
    replaceFailed.redrawCompletions.presented(replaceFailed.redrawCompletions.snapshot())
    check(replacePromiseDone == 1)
    // Preserves background pause when attaching healthy session B after A failed.
    val replaceBg = ResizeProbe().apply {
        ownsNativeSession = false
        nativeHandle = 1L
        lifecycleActive = false
        presentationError = "session A failed"
        running = false
    }
    replaceBg.attachNativeSession(2L, takeOwnership = false)
    check(replaceBg.presentationError == null && !replaceBg.running)
    replaceBg.onLifecycle(replaceBg.LIFECYCLE_FOREGROUND)
    check(replaceBg.running)
    // A live surface that never admitted A still admits B at its observed geometry. A held nothing,
    // so it is not detached.
    val replaceUnadmitted = ResizeProbe().apply {
        ownsNativeSession = false
        nativeHandle = 1L
        surfaceExists = true
        surfaceAttached = false
        presentationError = "attach failed"
        running = false
    }
    val unadmittedCbBefore = Choreographer.callbacks
    replaceUnadmitted.attachNativeSession(2L, takeOwnership = false)
    check(replaceUnadmitted.presentationError == null && replaceUnadmitted.running &&
        replaceUnadmitted.surfaceAttached && replaceUnadmitted.detachedHandles.isEmpty() &&
        replaceUnadmitted.attaches == listOf(listOf<Number>(2L, 96, 64, 1f)) &&
        Choreographer.callbacks == unadmittedCbBefore + 1)
    // A rejected replacement keeps the waiters of the observed 400x800 surface; a later healthy
    // session attaches without surfaceChanged, the rejected one is not detached, and only the
    // new session's presentation completes them.
    val replaceInvalid = ResizeProbe().apply {
        ownsNativeSession = false
        nativeHandle = 1L
        surfacePxWidth = 400
        surfacePxHeight = 800
        fbWidth = 400
        fbHeight = 800
        observedPxWidth = 400
        observedPxHeight = 800
    }
    var invalidPromiseDone = 0
    replaceInvalid.surfaceRedrawNeededAsync(replaceInvalid.holder, Runnable { invalidPromiseDone++ })
    replaceInvalid.attachAccepted = false
    replaceInvalid.attachNativeSession(2L, takeOwnership = false)
    check(replaceInvalid.nativeHandle == 2L && !replaceInvalid.surfaceAttached &&
        replaceInvalid.detachedHandles == listOf(1L) && replaceInvalid.presentationError != null &&
        !replaceInvalid.running && replaceInvalid.attaches.last().subList(0, 3) == listOf<Number>(2L, 400, 800) &&
        invalidPromiseDone == 0 && replaceInvalid.redrawCompletions.hasPending())
    replaceInvalid.surfaceRedrawNeededAsync(replaceInvalid.holder, Runnable { invalidPromiseDone++ })
    check(invalidPromiseDone == 0 && replaceInvalid.redrawCompletions.hasPending())
    val failedSessionTicket = replaceInvalid.redrawCompletions.snapshot()
    replaceInvalid.attachAccepted = true
    val invalidCbBefore = Choreographer.callbacks
    replaceInvalid.attachNativeSession(3L, takeOwnership = false)
    check(replaceInvalid.nativeHandle == 3L && replaceInvalid.surfaceAttached &&
        replaceInvalid.detachedHandles == listOf(1L) && replaceInvalid.presentationError == null &&
        replaceInvalid.running && replaceInvalid.attaches.last().subList(0, 3) == listOf<Number>(3L, 400, 800) &&
        replaceInvalid.fbWidth == 400 && replaceInvalid.fbHeight == 800 &&
        replaceInvalid.resizeCalls == 0 && invalidPromiseDone == 0 &&
        Choreographer.callbacks == invalidCbBefore + 1)
    replaceInvalid.redrawCompletions.presented(failedSessionTicket)
    check(invalidPromiseDone == 0) // The failed session's ticket cannot release the waiters.
    replaceInvalid.redrawCompletions.presented(replaceInvalid.redrawCompletions.snapshot())
    check(invalidPromiseDone == 2 && !replaceInvalid.redrawCompletions.hasPending())

    // Review of 7a8d8f45, second finding: a replacement session on an already-live admitted surface is
    // attached at the latest accepted viewport and density before its first frame, without any
    // surfaceChanged event. The session created at 100x100 never keeps that viewport.
    val viewport = ResizeProbe().apply {
        nativeHandle = 0L
        ownsNativeSession = true
        surfaceExists = false
        surfaceAttached = false
        running = false
        width = 800
        height = 1600
        hasCachedInsets = true
    }
    viewport.resources.displayMetrics.density = 2f
    viewport.surfaceCreated(viewport.holder)
    val viewportFirst = viewport.nativeHandle
    check(viewport.attaches == listOf(listOf<Number>(viewportFirst, 400, 800, 2f)) && viewport.running)
    viewport.surfaceChanged(viewport.holder, 0, 800, 1600) // Accepted again; still no attach.
    viewport.resources.displayMetrics.density = 3f // Not yet accepted by any surface event.
    var viewportDone = 0
    viewport.surfaceRedrawNeededAsync(viewport.holder, Runnable { viewportDone++ })
    val viewportOldTicket = viewport.redrawCompletions.snapshot()
    val fontsBefore = viewport.fontLoads.size
    val insetsBefore = viewport.insetHandles.size
    viewport.attachNativeSession(50L, takeOwnership = true) // Embedder created it at 100x100.
    check(viewport.attaches.size == 2 && viewport.attaches[1] == listOf<Number>(50L, 400, 800, 2f) &&
        viewport.destroyedHandles == listOf(viewportFirst) && viewport.detachedHandles.isEmpty() &&
        viewport.fontLoads.size == fontsBefore + 1 && viewport.fontLoads.last() == 50L &&
        viewport.insetHandles.size == insetsBefore + 1 && viewport.insetHandles.last() == 50L &&
        viewport.surfaceAttached && viewport.running && viewport.presentationError == null && viewportDone == 0)
    viewport.redrawCompletions.presented(viewportOldTicket)
    check(viewportDone == 0) // The replaced session's frame does not count.
    // Same handle: no second attach, no release.
    viewport.attachNativeSession(50L, takeOwnership = true)
    check(viewport.attaches.size == 2 && viewport.destroyedHandles == listOf(viewportFirst) &&
        viewport.detachedHandles.isEmpty() && viewportDone == 0)
    // Surface loss detaches the replacement exactly once and releases its waiter.
    viewport.surfaceDestroyed(viewport.holder)
    check(viewport.detachedHandles == listOf(50L) && viewport.destroyedHandles == listOf(viewportFirst) &&
        viewportDone == 1)
    // Replacing a session while no surface exists attaches nothing; admission attaches it later.
    viewport.attachNativeSession(51L, takeOwnership = true)
    check(viewport.attaches.size == 2 && viewport.destroyedHandles == listOf(viewportFirst, 50L))
    viewport.surfaceCreated(viewport.holder)
    check(viewport.attaches.size == 3 && viewport.attaches[2] == listOf<Number>(51L, 266, 533, 3f))

    // Rejected attach of a replacement: the previous session is released once. Re-attaching the same
    // handle and requestRedraw each retry admission at the identical viewport; while native keeps
    // rejecting, the waiter stays pending until the surface is actually lost. A valid surfaceChanged
    // also admits the replacement and presentation resumes.
    val rejectedAttach = ResizeProbe().apply {
        nativeHandle = 7L
        ownsNativeSession = false
        surfaceExists = false
        surfaceAttached = false
        running = false
        width = 400
        height = 800
    }
    rejectedAttach.surfaceCreated(rejectedAttach.holder)
    check(rejectedAttach.attaches == listOf(listOf<Number>(7L, 400, 800, 1f)) && rejectedAttach.running)
    var rejectedAttachDone = 0
    rejectedAttach.surfaceRedrawNeededAsync(rejectedAttach.holder, Runnable { rejectedAttachDone++ })
    rejectedAttach.attachAccepted = false
    rejectedAttach.attachNativeSession(8L, takeOwnership = false)
    check(rejectedAttach.attaches.size == 2 && rejectedAttach.attaches[1] == listOf<Number>(8L, 400, 800, 1f) &&
        rejectedAttach.detachedHandles == listOf(7L) && rejectedAttach.destroyedHandles.isEmpty() &&
        rejectedAttach.nativeHandle == 8L && rejectedAttach.surfaceExists && !rejectedAttach.surfaceAttached &&
        !rejectedAttach.running && rejectedAttach.presentationError?.contains("rejected") == true &&
        rejectedAttachDone == 0 && rejectedAttach.redrawCompletions.hasPending())
    rejectedAttach.attachNativeSession(8L, takeOwnership = false)
    rejectedAttach.requestRedraw()
    check(rejectedAttach.attaches.size == 4 &&
        rejectedAttach.attaches.drop(1).all { it == listOf<Number>(8L, 400, 800, 1f) } &&
        rejectedAttach.detachedHandles == listOf(7L) && !rejectedAttach.surfaceAttached &&
        !rejectedAttach.running && rejectedAttach.presentationError != null &&
        rejectedAttachDone == 0 && rejectedAttach.redrawCompletions.hasPending())
    rejectedAttach.attachAccepted = true
    rejectedAttach.surfaceChanged(rejectedAttach.holder, 0, 400, 800)
    check(rejectedAttach.attaches.size == 5 && rejectedAttach.attaches[4] == listOf<Number>(8L, 400, 800, 1f) &&
        rejectedAttach.surfaceAttached && rejectedAttach.running && rejectedAttach.presentationError == null &&
        rejectedAttach.detachedHandles == listOf(7L) &&
        rejectedAttachDone == 0 && rejectedAttach.redrawCompletions.hasPending())
    // Only the actual surface loss releases the waiter.
    rejectedAttach.surfaceDestroyed(rejectedAttach.holder)
    check(rejectedAttach.detachedHandles == listOf(7L, 8L) && rejectedAttachDone == 1)

    // Review of #114: the OS grows the surface at the current density and native rejects the resize
    // (CPU out of budget). Accepted geometry stays at the old viewport. A replacement GPU session with
    // no further surfaceChanged attaches at the latest observed geometry and event density, not the
    // accepted one and not a later density, and an old in-flight frame cannot answer the new viewport.
    val grown = ResizeProbe().apply {
        nativeHandle = 0L
        ownsNativeSession = true
        surfaceExists = false
        surfaceAttached = false
        running = false
        width = 400
        height = 800
    }
    grown.resources.displayMetrics.density = 2f
    grown.surfaceCreated(grown.holder)
    val grownFirst = grown.nativeHandle
    check(grown.attaches == listOf(listOf<Number>(grownFirst, 200, 400, 2f)) && grown.running)
    var grownDone = 0
    grown.surfaceRedrawNeededAsync(grown.holder, Runnable { grownDone++ })
    val grownOldTicket = grown.redrawCompletions.snapshot() // Session A's swap at 400x800 px.
    grown.resources.displayMetrics.density = 2.5f
    grown.accepted = false
    grown.surfaceChanged(grown.holder, 0, 1000, 2000)
    check(grown.resizes == listOf(listOf<Number>(grownFirst, 400, 800, 2.5f, 0)) &&
        grown.presentationError?.contains("resize") == true && !grown.running &&
        grown.fbWidth == 200 && grown.fbHeight == 400 && grown.surfaceDpr == 2f &&
        grown.surfacePxWidth == 400 && grown.surfacePxHeight == 800 &&
        grown.surfaceAttached && grownDone == 0)
    grown.surfaceRedrawNeededAsync(grown.holder, Runnable { grownDone++ })
    // Session A's delayed post lands after the rejection: neither waiter is acknowledged.
    grown.redrawCompletions.presented(grownOldTicket)
    check(grownDone == 0 && grown.redrawCompletions.hasPending())
    grown.resources.displayMetrics.density = 4f // A later resource change no surface event delivered.
    grown.accepted = true
    grown.attachSelectsGpu = true
    val grownCbBefore = Choreographer.callbacks
    grown.attachNativeSession(60L, takeOwnership = true)
    check(grown.attaches.size == 2 && grown.attaches[1] == listOf<Number>(60L, 400, 800, 2.5f) &&
        grown.resizes.size == 1 && grown.nativeIsGpuMode(60L) == 1 &&
        grown.fbWidth == 400 && grown.fbHeight == 800 && grown.surfaceDpr == 2.5f &&
        grown.surfacePxWidth == 1000 && grown.surfacePxHeight == 2000 &&
        grown.destroyedHandles == listOf(grownFirst) && grown.surfaceAttached &&
        grown.running && grown.presentationError == null && grown.redrawPending &&
        Choreographer.callbacks == grownCbBefore + 1 && grownDone == 0)
    // Still delayed past the replacement: the old frame cannot acknowledge the new geometry.
    grown.redrawCompletions.presented(grownOldTicket)
    check(grownDone == 0 && grown.redrawCompletions.hasPending())
    grown.redrawCompletions.presented(grown.redrawCompletions.snapshot())
    check(grownDone == 2 && !grown.redrawCompletions.hasPending())
    // A later repair of the replacement does not resize again: its viewport is current.
    grown.failPresentation("replacement failed")
    grown.requestRedraw()
    check(grown.resizes.size == 1 && grown.presentationError == null && grown.running)

    // The same rejected growth repaired by requestRedraw without a new surfaceChanged retries the
    // observed viewport instead of presenting stale smaller frames, and only native success accepts it.
    val grownRepair = ResizeProbe().apply {
        nativeHandle = 0L
        ownsNativeSession = true
        surfaceExists = false
        surfaceAttached = false
        running = false
        width = 400
        height = 800
    }
    grownRepair.resources.displayMetrics.density = 2f
    grownRepair.surfaceCreated(grownRepair.holder)
    val grownRepairHandle = grownRepair.nativeHandle
    grownRepair.resources.displayMetrics.density = 2.5f
    grownRepair.accepted = false
    grownRepair.surfaceChanged(grownRepair.holder, 0, 2000, 1000)
    var grownRepairDone = 0
    grownRepair.surfaceRedrawNeededAsync(grownRepair.holder, Runnable { grownRepairDone++ })
    grownRepair.resources.displayMetrics.density = 4f
    grownRepair.requestRedraw() // Still out of budget.
    check(grownRepair.resizes.size == 2 &&
        grownRepair.resizes[1] == listOf<Number>(grownRepairHandle, 800, 400, 2.5f, 1) &&
        grownRepair.presentationError != null && !grownRepair.running &&
        grownRepair.fbWidth == 200 && grownRepair.fbHeight == 400 && grownRepair.surfaceDpr == 2f &&
        grownRepair.surfacePxWidth == 400 && grownRepair.surfacePxHeight == 800 &&
        grownRepair.attaches.size == 1 && grownRepairDone == 0)
    grownRepair.accepted = true
    val grownRepairCbBefore = Choreographer.callbacks
    grownRepair.requestRedraw()
    check(grownRepair.resizes.size == 3 &&
        grownRepair.resizes[2] == listOf<Number>(grownRepairHandle, 800, 400, 2.5f, 1) &&
        grownRepair.presentationError == null && grownRepair.running && grownRepair.redrawPending &&
        grownRepair.fbWidth == 800 && grownRepair.fbHeight == 400 && grownRepair.surfaceDpr == 2.5f &&
        grownRepair.surfacePxWidth == 2000 && grownRepair.surfacePxHeight == 1000 &&
        grownRepair.attaches.size == 1 && Choreographer.callbacks == grownRepairCbBefore + 1 &&
        grownRepairDone == 0)
    grownRepair.redrawCompletions.presented(grownRepair.redrawCompletions.snapshot())
    check(grownRepairDone == 1)

    // Review of #114: a swap submitted before an accepted resize to a different size or density lands
    // late. It cannot acknowledge waiters before the new geometry is presented, nor after native accepted
    // it but CPU-only enforcement failed. An identical successful surfaceChanged keeps the ticket.
    val late = ResizeProbe()
    var lateDone = 0
    late.surfaceRedrawNeededAsync(late.holder, Runnable { lateDone++ })
    val lateSame = late.redrawCompletions.snapshot()
    late.surfaceChanged(late.holder, 0, 96, 64)
    check(late.resizes.size == 1 && late.presentationError == null && lateDone == 0)
    late.redrawCompletions.presented(lateSame)
    check(lateDone == 1 && !late.redrawCompletions.hasPending())
    late.surfaceRedrawNeededAsync(late.holder, Runnable { lateDone++ })
    val lateSize = late.redrawCompletions.snapshot()
    late.surfaceChanged(late.holder, 0, 48, 32)
    check(late.resizes.size == 2 && late.presentationError == null && late.surfacePxWidth == 48)
    late.redrawCompletions.presented(lateSize)
    check(lateDone == 1 && late.redrawCompletions.hasPending())
    val lateDensity = late.redrawCompletions.snapshot()
    late.resources.displayMetrics.density = 2f
    late.surfaceChanged(late.holder, 0, 48, 32)
    check(late.resizes.size == 3 && late.presentationError == null && late.surfaceDpr == 2f)
    late.redrawCompletions.presented(lateDensity)
    check(lateDone == 1 && late.redrawCompletions.hasPending())
    val lateCpu = late.redrawCompletions.snapshot()
    late.surfaceCpuOnly = true
    late.gpu = true
    late.cpuModeAccepted = false
    late.surfaceChanged(late.holder, 0, 64, 48)
    check(late.resizes.size == 4 && late.presentationError?.contains("CPU mode") == true && !late.running)
    late.redrawCompletions.presented(lateCpu)
    check(lateDone == 1 && late.redrawCompletions.hasPending())
    late.redrawCompletions.presented(late.redrawCompletions.snapshot())
    late.redrawCompletions.presented(late.redrawCompletions.snapshot())
    check(lateDone == 2 && !late.redrawCompletions.hasPending())

    // #114: an oversize first admission of the view-owned CPU session is rejected, and so is the
    // same-size surfaceChanged. No viewport was ever accepted, yet a GPU replacement with no further
    // surface event attaches at the latest observed geometry and event density, creates its
    // presenter and presents to the waiters held since before any admission.
    val oversize = ResizeProbe().apply {
        nativeHandle = 0L
        ownsNativeSession = true
        surfaceExists = false
        surfaceAttached = false
        running = false
        width = 5000
        height = 9000
        attachAccepted = false
        hasCachedInsets = true
    }
    oversize.resources.displayMetrics.density = 2f
    oversize.surfaceCreated(oversize.holder)
    val oversizeCpu = oversize.nativeHandle
    var oversizeDone = 0
    oversize.surfaceRedrawNeededAsync(oversize.holder, Runnable { oversizeDone++ })
    oversize.resources.displayMetrics.density = 2.5f
    oversize.surfaceChanged(oversize.holder, 0, 5000, 9000)
    check(oversize.lastCreatedGpuMode == false && oversize.attaches == listOf(
            listOf<Number>(oversizeCpu, 2500, 4500, 2f), listOf<Number>(oversizeCpu, 2000, 3600, 2.5f)) &&
        oversize.resizes.isEmpty() && !oversize.surfaceAttached && !oversize.running &&
        oversize.presentationError?.contains("rejected") == true && oversize.fontLoads.isEmpty() &&
        oversize.insetHandles.isEmpty() && oversizeDone == 0 && oversize.redrawCompletions.hasPending())
    val oversizeStale = oversize.redrawCompletions.snapshot()
    oversize.resources.displayMetrics.density = 4f // No surface event delivered it.
    oversize.attachAccepted = true
    oversize.attachSelectsGpu = true
    val oversizeCbBefore = Choreographer.callbacks
    oversize.attachNativeSession(70L, takeOwnership = true)
    check(oversize.attaches.size == 3 && oversize.attaches[2] == listOf<Number>(70L, 2000, 3600, 2.5f) &&
        oversize.destroyedHandles == listOf(oversizeCpu) && oversize.detachedHandles.isEmpty() &&
        oversize.surfaceAttached && oversize.running && oversize.presentationError == null &&
        oversize.nativeIsGpuMode(70L) == 1 && oversize.initGpuCalls == 1 && oversize.gpuRenderer != null &&
        oversize.fbWidth == 2000 && oversize.fbHeight == 3600 && oversize.surfaceDpr == 2.5f &&
        oversize.surfacePxWidth == 5000 && oversize.surfacePxHeight == 9000 &&
        oversize.fontLoads == listOf(70L) && oversize.insetHandles == listOf(70L) &&
        oversize.redrawPending && Choreographer.callbacks == oversizeCbBefore + 1 && oversizeDone == 0)
    oversize.redrawCompletions.presented(oversizeStale)
    check(oversizeDone == 0) // Predates the session that now presents.
    oversize.redrawCompletions.presented(oversize.redrawCompletions.snapshot())
    check(oversizeDone == 1)
    oversize.surfaceDestroyed(oversize.holder)
    check(oversize.detachedHandles == listOf(70L) && oversize.destroyedHandles == listOf(oversizeCpu))

    // A surface created before the borrowed session is provided holds its waiters (attaching 0L
    // before any session is not a removal) and admits that session at the latest observed geometry.
    val preHandle = ResizeProbe().apply {
        nativeHandle = 0L
        ownsNativeSession = false
        surfaceExists = false
        surfaceAttached = false
        running = false
        width = 300
        height = 600
        hasCachedInsets = true
    }
    preHandle.resources.displayMetrics.density = 1.5f
    preHandle.surfaceCreated(preHandle.holder)
    var preDone = 0
    preHandle.surfaceRedrawNeededAsync(preHandle.holder, Runnable { preDone++ })
    preHandle.attachNativeSession(0L)
    preHandle.resources.displayMetrics.density = 2f
    preHandle.surfaceChanged(preHandle.holder, 0, 400, 800)
    preHandle.requestRedraw()
    check(preHandle.surfaceExists && !preHandle.surfaceAttached && !preHandle.running &&
        preHandle.presentationError == null && preHandle.attaches.isEmpty() &&
        preHandle.createdSessions == 0 && preDone == 0 && preHandle.redrawCompletions.hasPending())
    val preCbBefore = Choreographer.callbacks
    preHandle.attachNativeSession(80L)
    check(preHandle.attaches == listOf(listOf<Number>(80L, 200, 400, 2f)) && preHandle.surfaceAttached &&
        preHandle.running && preHandle.presentationError == null && preHandle.fbWidth == 200 &&
        preHandle.surfacePxHeight == 800 && preHandle.insetHandles == listOf(80L) &&
        preHandle.fontLoads.isEmpty() && preHandle.detachedHandles.isEmpty() &&
        preHandle.destroyedHandles.isEmpty() && Choreographer.callbacks == preCbBefore + 1 && preDone == 0)
    preHandle.redrawCompletions.presented(preHandle.redrawCompletions.snapshot())
    check(preDone == 1)
    // Pause holds across admission of a replacement. An explicit final removal releases the waiters
    // and answers new requests at once, until another session is attached and admitted.
    preHandle.onLifecycle(preHandle.LIFECYCLE_BACKGROUND)
    preHandle.surfaceRedrawNeededAsync(preHandle.holder, Runnable { preDone++ })
    val pausedCbBefore = Choreographer.callbacks
    preHandle.attachNativeSession(81L)
    check(preHandle.attaches.size == 2 && preHandle.attaches[1] == listOf<Number>(81L, 200, 400, 2f) &&
        preHandle.detachedHandles == listOf(80L) && preHandle.surfaceAttached && !preHandle.running &&
        Choreographer.callbacks == pausedCbBefore && preDone == 1)
    preHandle.onLifecycle(preHandle.LIFECYCLE_FOREGROUND)
    check(preHandle.running && Choreographer.callbacks == pausedCbBefore + 1 && preDone == 1)
    preHandle.attachNativeSession(0L)
    check(preDone == 2 && !preHandle.running && !preHandle.surfaceAttached &&
        preHandle.detachedHandles == listOf(80L, 81L))
    preHandle.surfaceRedrawNeededAsync(preHandle.holder, Runnable { preDone++ })
    check(preDone == 3)
    preHandle.attachNativeSession(82L)
    preHandle.surfaceRedrawNeededAsync(preHandle.holder, Runnable { preDone++ })
    check(preHandle.attaches.last() == listOf<Number>(82L, 200, 400, 2f) && preHandle.running && preDone == 3)
    preHandle.surfaceDestroyed(preHandle.holder)
    check(preDone == 4 && preHandle.detachedHandles == listOf(80L, 81L, 82L))

    // A replacement whose attachment is rejected is repaired in place and recovered either by
    // requestRedraw or by re-attaching the same handle, with no surface event. Repeated failed
    // retries at the identical viewport keep every waiter; old tickets never answer the new session.
    for (viaAttach in listOf(false, true)) {
        val same = ResizeProbe().apply {
            nativeHandle = 0L
            ownsNativeSession = true
            surfaceExists = false
            surfaceAttached = false
            running = false
            width = 600
            height = 300
        }
        same.resources.displayMetrics.density = 1.5f
        same.surfaceCreated(same.holder)
        val sameFirst = same.nativeHandle
        var sameDone = 0
        same.surfaceRedrawNeededAsync(same.holder, Runnable { sameDone++ })
        val sameStale = same.redrawCompletions.snapshot()
        same.attachAccepted = false
        same.attachNativeSession(90L)
        same.surfaceRedrawNeededAsync(same.holder, Runnable { sameDone++ })
        repeat(2) { if (viaAttach) same.attachNativeSession(90L) else same.requestRedraw() }
        check(same.attaches.size == 4 &&
            same.attaches.drop(1).all { it == listOf<Number>(90L, 400, 200, 1.5f) } &&
            !same.surfaceAttached && !same.running && same.presentationError != null &&
            same.destroyedHandles == listOf(sameFirst) && same.detachedHandles.isEmpty() &&
            same.resizes.isEmpty() && sameDone == 0 && same.redrawCompletions.hasPending())
        same.resources.displayMetrics.density = 3f // No surface event delivered it.
        same.attachAccepted = true
        same.attachSelectsGpu = true
        val sameCbBefore = Choreographer.callbacks
        if (viaAttach) same.attachNativeSession(90L) else same.requestRedraw()
        check(same.attaches.size == 5 && same.attaches[4] == listOf<Number>(90L, 400, 200, 1.5f) &&
            same.surfaceAttached && same.running && same.presentationError == null &&
            same.fbWidth == 400 && same.fbHeight == 200 && same.surfaceDpr == 1.5f &&
            same.surfacePxWidth == 600 && same.nativeIsGpuMode(90L) == 1 && same.gpuRenderer != null &&
            Choreographer.callbacks == sameCbBefore + 1 && sameDone == 0)
        same.redrawCompletions.presented(sameStale)
        check(sameDone == 0)
        // The same healthy handle is idempotent through either route.
        same.attachNativeSession(90L)
        same.requestRedraw()
        check(same.attaches.size == 5 && same.detachedHandles.isEmpty() && same.running &&
            Choreographer.callbacks == sameCbBefore + 1)
        same.redrawCompletions.presented(same.redrawCompletions.snapshot())
        check(sameDone == 2)
        same.surfaceDestroyed(same.holder)
        check(same.detachedHandles == listOf(90L) && same.destroyedHandles == listOf(sameFirst))
    }

    // A destroyed surface's observations are never inherited: the next surface is admitted at its own
    // creation geometry and density, also when that admission is first rejected and then retried.
    // A surface whose session was never admitted is lost without detaching anything.
    val recreate = ResizeProbe().apply {
        nativeHandle = 0L
        ownsNativeSession = true
        surfaceExists = false
        surfaceAttached = false
        running = false
        width = 800
        height = 400
    }
    recreate.resources.displayMetrics.density = 2f
    recreate.surfaceCreated(recreate.holder)
    val recreateHandle = recreate.nativeHandle
    recreate.resources.displayMetrics.density = 4f
    recreate.accepted = false
    recreate.surfaceChanged(recreate.holder, 0, 2000, 1000)
    recreate.surfaceDestroyed(recreate.holder)
    check(recreate.detachedHandles == listOf(recreateHandle) && !recreate.surfaceExists)
    recreate.accepted = true
    recreate.width = 640
    recreate.height = 320
    recreate.resources.displayMetrics.density = 1f
    recreate.attachAccepted = false
    recreate.surfaceCreated(recreate.holder)
    var recreateDone = 0
    recreate.surfaceRedrawNeededAsync(recreate.holder, Runnable { recreateDone++ })
    recreate.attachAccepted = true
    recreate.requestRedraw()
    check(recreate.attaches.size == 3 && recreate.attaches[1] == listOf<Number>(recreateHandle, 640, 320, 1f) &&
        recreate.attaches[2] == recreate.attaches[1] && recreate.resizes.size == 1 &&
        recreate.surfaceAttached && recreate.running && recreate.presentationError == null &&
        recreate.fbWidth == 640 && recreate.surfacePxWidth == 640 && recreate.surfaceDpr == 1f &&
        recreateDone == 0)
    recreate.surfaceDestroyed(recreate.holder)
    recreate.attachAccepted = false
    recreate.surfaceCreated(recreate.holder)
    recreate.surfaceDestroyed(recreate.holder)
    check(recreate.detachedHandles == listOf(recreateHandle, recreateHandle) && recreateDone == 1 &&
        recreate.destroyedHandles.isEmpty())

    // Finding 3: Explicit caller requestRedraw recovers after native-only repair without resizing,
    // while internal invalidation and foregrounding do not reset fatal state.
    val repair = ResizeProbe().apply {
        presentationError = "native step failed"
        cpuFallbackPending = true
        eglRetireStartedNs = 111L
        gpuWaitElapsedNs = 222L
        running = false
    }
    repair.onLifecycle(repair.LIFECYCLE_FOREGROUND)
    check(!repair.running && repair.presentationError != null) // Foregrounding cannot reset fatal state.
    var asyncWhileFailed = 0
    repair.surfaceRedrawNeededAsync(repair.holder, Runnable { asyncWhileFailed++ })
    check(asyncWhileFailed == 0 && !repair.running && repair.presentationError != null &&
        repair.redrawCompletions.hasPending()) // A fault on a live surface is not a frame.
    val repairCbBefore = Choreographer.callbacks
    repair.requestRedraw()
    check(repair.running && repair.presentationError == null && !repair.cpuFallbackPending &&
        repair.eglRetireStartedNs == 0L && repair.gpuWaitElapsedNs == 0L &&
        repair.redrawPending && Choreographer.callbacks == repairCbBefore + 1)
    // Explicit requestRedraw in background clears error without unpausing.
    repair.onLifecycle(repair.LIFECYCLE_BACKGROUND)
    repair.failPresentation("native failure while paused")
    repair.requestRedraw()
    check(repair.presentationError == null && !repair.running)
    repair.onLifecycle(repair.LIFECYCLE_FOREGROUND)
    check(repair.running)
    // Explicit requestRedraw cannot bypass terminated lifecycle or invalid/destroyed surface.
    check(asyncWhileFailed == 0)
    repair.onLifecycle(repair.LIFECYCLE_TERMINATED)
    check(asyncWhileFailed == 1) // Session termination is the first event that ends it.
    repair.failPresentation("terminated error")
    repair.requestRedraw()
    check(repair.presentationError != null && !repair.running)
    repair.onLifecycle(repair.LIFECYCLE_FOREGROUND)
    repair.holder.surface.isValid = false
    repair.requestRedraw()
    check(repair.presentationError != null && !repair.running)

    // Density rounding: admitted px -> floor(px / dpr) dp -> native (dp * dpr + 0.5) px.
    check(burinClampFrame(1079, 1900, 1080, 1900, 1080, 1900, 664, 1169, 1.625f))
    check(burinClampFrame(100, 100, 102, 101, 102, 101, 38, 38, 2.625f))
    check(burinClampFrame(96, 64, 96, 64, 96, 64, 96, 64, 1f))
    check(!burinClampFrame(48, 32, 96, 64, 96, 64, 96, 64, 1f))
    check(!burinClampFrame(96, 64, 48, 32, 48, 32, 48, 32, 1f))
    // Independent replay resizes within an edge pixel are fitted, not cropped.
    check(!burinClampFrame(95, 64, 96, 64, 96, 64, 96, 64, 1f))
    check(!burinClampFrame(96, 63, 96, 64, 96, 64, 96, 64, 1f))
    check(!burinClampFrame(1080, 1900, 1080, 1900, 1080, 1900, 664, 1169, 1.625f))
    // Canvas size must be the admitted surface size.
    check(!burinClampFrame(1079, 1900, 1081, 1900, 1080, 1900, 664, 1169, 1.625f))

    val lifecycle = ResizeProbe()
    var lifecycleFinished = 0
    lifecycle.surfaceRedrawNeededAsync(lifecycle.holder, Runnable { lifecycleFinished++ })
    val inFlight = lifecycle.redrawCompletions.snapshot()
    lifecycle.eglRetireStartedNs = System.nanoTime() - TimeUnit.SECONDS.toNanos(3)
    lifecycle.onLifecycle(lifecycle.LIFECYCLE_BACKGROUND)
    check(lifecycle.eglRetireStartedNs == 0L)
    check(lifecycleFinished == 0 && !lifecycle.running)
    lifecycle.surfaceRedrawNeededAsync(lifecycle.holder, Runnable { lifecycleFinished++ })
    check(lifecycleFinished == 0) // New requests also wait through background.
    lifecycle.redrawCompletions.presented(inFlight)
    check(lifecycleFinished == 1) // Only the old, successfully posted frame can complete.
    lifecycle.redrawPending = false
    lifecycle.onLifecycle(lifecycle.LIFECYCLE_FOREGROUND)
    check(lifecycle.running && lifecycle.redrawPending && lifecycleFinished == 1)
    lifecycle.redrawCompletions.presented(lifecycle.redrawCompletions.snapshot())
    check(lifecycleFinished == 2)
    lifecycle.surfaceRedrawNeededAsync(lifecycle.holder, Runnable { lifecycleFinished++ })
    lifecycle.onLifecycle(lifecycle.LIFECYCLE_BACKGROUND)
    lifecycle.onLifecycle(lifecycle.LIFECYCLE_TERMINATED)
    check(lifecycleFinished == 3)
    lifecycle.surfaceRedrawNeededAsync(lifecycle.holder, Runnable { lifecycleFinished++ })
    check(lifecycleFinished == 4) // A terminated session has no future presentation.
    lifecycle.onLifecycle(lifecycle.LIFECYCLE_FOREGROUND)
    lifecycle.surfaceRedrawNeededAsync(lifecycle.holder, Runnable { lifecycleFinished++ })
    lifecycle.onLifecycle(lifecycle.LIFECYCLE_BACKGROUND)
    lifecycle.surfaceDestroyed(lifecycle.holder)
    check(lifecycleFinished == 5 && lifecycle.detached == 1 && !lifecycle.surfaceAttached && !lifecycle.surfaceExists)
    lifecycle.surfaceRedrawNeededAsync(lifecycle.holder, Runnable { lifecycleFinished++ })
    check(lifecycleFinished == 6) // No surface can hold a new waiter.
    lifecycle.surfaceExists = true
    lifecycle.surfaceAttached = true
    lifecycle.presentationError = "failed session"
    lifecycle.surfaceRedrawNeededAsync(lifecycle.holder, Runnable { lifecycleFinished++ })
    check(lifecycleFinished == 6 && lifecycle.redrawCompletions.hasPending()) // Faulted, yet attached.
    lifecycle.attachNativeSession(0L)
    check(lifecycleFinished == 7 && lifecycle.destroyedHandles == listOf(1L)) // Session loss.
    lifecycle.surfaceRedrawNeededAsync(lifecycle.holder, Runnable { lifecycleFinished++ })
    check(lifecycleFinished == 8)

    val negativeFrame = FrameProbe()
    var negativeDone = 0
    negativeFrame.redrawCompletions.request(Runnable { negativeDone++ })
    negativeFrame.stepResult = -1
    negativeFrame.doFrame(1L)
    negativeFrame.doFrame(2L)
    // A fatal error stays visible without claiming the redraw was presented.
    check(!negativeFrame.running && negativeDone == 0 && negativeFrame.steps == 1 &&
        negativeFrame.presentationError != null)
    negativeFrame.surfaceRedrawNeededAsync(negativeFrame.holder, Runnable { negativeDone++ })
    check(negativeDone == 0)
    negativeFrame.onLifecycle(negativeFrame.LIFECYCLE_TERMINATED)
    check(negativeDone == 2 && !negativeFrame.redrawCompletions.hasPending())
    val invalidSurface = FrameProbe()
    var invalidDone = 0
    invalidSurface.redrawCompletions.request(Runnable { invalidDone++ })
    invalidSurface.holder.surface.isValid = false
    invalidSurface.doFrame(1L)
    invalidSurface.doFrame(2L)
    // surfaceDestroyed, which always follows invalidation, releases it (see lostSwap).
    check(invalidDone == 0 && invalidSurface.steps == 0 && !invalidSurface.running &&
        invalidSurface.presentationError != null)
    val repeatGpu = FrameProbe()
    var repeatDone = 0
    repeatGpu.redrawCompletions.request(Runnable { repeatDone++ })
    repeatGpu.gpu = true
    repeatGpu.gpuOnEveryFrame = true
    repeatGpu.failedInit = true
    repeatGpu.doFrame(1L)
    check(repeatGpu.cpuFallbackPending && repeatGpu.running && repeatDone == 0)
    repeatGpu.doFrame(2L)
    repeatGpu.doFrame(3L)
    repeatGpu.doFrame(4L)
    // Permanent outage: one initialization, no further frames, waiter still pending.
    check(!repeatGpu.running && repeatGpu.created == 1 && repeatGpu.steps == 2 && repeatDone == 0 &&
        repeatGpu.posts == 0 && repeatGpu.presentationError != null)
    val transientPost = FrameProbe()
    var transientDone = 0
    transientPost.redrawCompletions.request(Runnable { transientDone++ })
    transientPost.failures = 1
    transientPost.doFrame(1L)
    check(transientDone == 0 && transientPost.running && transientPost.redrawPending &&
        transientPost.posts == 0 && transientPost.eglRetireStartedNs == 0L)
    transientPost.doFrame(2L)
    check(transientDone == 1 && transientPost.posts == 1 && !transientPost.redrawPending)
    transientPost.doFrame(3L)
    check(transientDone == 1 && transientPost.posts == 1)
    val persistentPost = FrameProbe()
    var persistentDone = 0
    persistentPost.surfaceRedrawNeededAsync(persistentPost.holder, Runnable { persistentDone++ })
    persistentPost.copy = false
    val outageStart = System.nanoTime()
    val callbacksBefore = Choreographer.callbacks
    persistentPost.doFrame(outageStart)
    check(persistentDone == 0 && persistentPost.running && persistentPost.presentationError == null &&
        persistentPost.redrawPending && persistentPost.posts == 0 &&
        persistentPost.eglRetireStartedNs == 0L && Choreographer.callbacks == callbacksBefore + 1)
    Thread.sleep(2100)
    val afterOutage = System.nanoTime()
    check(afterOutage - outageStart >= TimeUnit.SECONDS.toNanos(2))
    persistentPost.doFrame(afterOutage)
    check(persistentDone == 0 && persistentPost.running && persistentPost.presentationError == null &&
        persistentPost.redrawPending && persistentPost.posts == 0 && persistentPost.steps == 2 &&
        Choreographer.callbacks == callbacksBefore + 2)
    persistentPost.copy = true
    persistentPost.doFrame(afterOutage + 16_000_000L)
    check(persistentDone == 1 && persistentPost.posts == 1 && persistentPost.running &&
        persistentPost.presentationError == null && !persistentPost.redrawPending)
    persistentPost.doFrame(afterOutage + 32_000_000L)
    check(persistentDone == 1 && persistentPost.posts == 1 && persistentPost.steps == 4)
    val stuckEglRetire = FrameProbe()
    var stuckDone = 0
    stuckEglRetire.redrawCompletions.request(Runnable { stuckDone++ })
    stuckEglRetire.gpuRenderer = LegacyRenderer().apply { retired = false; retiring = true }
    stuckEglRetire.doFrame(1L)
    check(stuckDone == 0 && stuckEglRetire.running && stuckEglRetire.posts == 0 &&
        stuckEglRetire.eglRetireStartedNs != 0L)
    stuckEglRetire.eglRetireStartedNs = System.nanoTime() - TimeUnit.SECONDS.toNanos(3)
    stuckEglRetire.doFrame(2L)
    stuckEglRetire.doFrame(3L)
    val stuckOwner = stuckEglRetire.gpuRenderer!!
    check(stuckDone == 0 && !stuckEglRetire.running && stuckEglRetire.steps == 2 &&
        stuckEglRetire.posts == 0 && stuckEglRetire.presentationError?.contains("watchdog") == true &&
        stuckEglRetire.stalledRenderer === stuckOwner)
    // The owner unblocks and releases EGL: presentation resumes without requestRedraw.
    stuckOwner.retired = true
    stuckEglRetire.rendererRetired(stuckOwner)
    check(stuckEglRetire.running && stuckEglRetire.presentationError == null &&
        stuckEglRetire.gpuRenderer == null && stuckEglRetire.stalledRenderer == null && stuckDone == 0)
    stuckEglRetire.doFrame(4L)
    check(stuckDone == 1 && stuckEglRetire.posts == 1 && stuckEglRetire.running)
    stuckEglRetire.rendererRetired(stuckOwner) // A repeated notice changes nothing.
    stuckEglRetire.doFrame(5L)
    check(stuckDone == 1 && stuckEglRetire.posts == 1 && stuckEglRetire.running)
    val retireRecovery = FrameProbe()
    var retireDone = 0
    retireRecovery.redrawCompletions.request(Runnable { retireDone++ })
    retireRecovery.gpuRenderer = LegacyRenderer().apply { retired = false; retiring = true }
    retireRecovery.doFrame(1L)
    check(retireDone == 0 && retireRecovery.running && retireRecovery.eglRetireStartedNs != 0L)
    retireRecovery.gpuRenderer!!.retired = true
    retireRecovery.doFrame(2L)
    check(retireDone == 1 && retireRecovery.posts == 1 && retireRecovery.running &&
        retireRecovery.gpuRenderer == null && retireRecovery.eglRetireStartedNs == 0L)
    val switchedRenderer = FrameProbe()
    switchedRenderer.failures = 1
    switchedRenderer.doFrame(1L)
    check(switchedRenderer.running && switchedRenderer.redrawPending && switchedRenderer.eglRetireStartedNs == 0L)
    switchedRenderer.gpuOnEveryFrame = true
    switchedRenderer.doFrame(2L)
    check(switchedRenderer.running && !switchedRenderer.redrawPending && switchedRenderer.eglRetireStartedNs == 0L)

    val recoveredCpu = FrameProbe()
    var recoveredDone = 0
    recoveredCpu.redrawCompletions.request(Runnable { recoveredDone++ })
    recoveredCpu.gpu = true
    recoveredCpu.failedInit = true
    recoveredCpu.failures = 1
    recoveredCpu.doFrame(1L)
    recoveredCpu.doFrame(2L)
    check(recoveredCpu.posts == 0 && recoveredDone == 0 && recoveredCpu.cpuFallbackPending &&
        recoveredCpu.eglRetireStartedNs == 0L && recoveredCpu.running && recoveredCpu.redrawPending)
    recoveredCpu.doFrame(3L)
    check(recoveredCpu.posts == 1 && recoveredDone == 1 && !recoveredCpu.cpuFallbackPending && recoveredCpu.running)

    // Explicit async CPU faults stop retrying, keep every waiter and damage, and
    // recover through requestRedraw on the same surface.
    for (fault in listOf(BurinCpuPresentResult.NATIVE_COPY_FAILED, BurinCpuPresentResult.SURFACE_ERROR)) {
        val cpuFault = FrameProbe()
        var faultDone = 0
        cpuFault.surfaceRedrawNeededAsync(cpuFault.holder, Runnable { faultDone++ })
        cpuFault.copyResult = fault
        val faultCbBefore = Choreographer.callbacks
        cpuFault.doFrame(1L)
        check(!cpuFault.running && cpuFault.presentationError != null && cpuFault.presentAttempts == 1 &&
            cpuFault.redrawPending && faultDone == 0 && cpuFault.redrawCompletions.hasPending() &&
            Choreographer.callbacks == faultCbBefore)
        cpuFault.doFrame(2L)
        cpuFault.doFrame(3L)
        check(cpuFault.presentAttempts == 1 && cpuFault.steps == 1 && faultDone == 0) // No retry loop.
        cpuFault.surfaceRedrawNeededAsync(cpuFault.holder, Runnable { faultDone++ })
        check(faultDone == 0) // A faulted, attached surface accepts and holds new waiters.
        cpuFault.copyResult = null
        cpuFault.requestRedraw()
        check(cpuFault.running && cpuFault.presentationError == null && cpuFault.redrawPending &&
            Choreographer.callbacks == faultCbBefore + 1)
        cpuFault.doFrame(4L)
        check(faultDone == 2 && cpuFault.posts == 1 && cpuFault.presentAttempts == 2 &&
            !cpuFault.redrawPending && cpuFault.running && !cpuFault.redrawCompletions.hasPending())
        cpuFault.doFrame(5L)
        check(faultDone == 2 && cpuFault.posts == 1 && cpuFault.presentAttempts == 2)
    }
    val surfaceErrorMessage = FrameProbe().apply { copyResult = BurinCpuPresentResult.SURFACE_ERROR }
    surfaceErrorMessage.doFrame(1L)
    check(surfaceErrorMessage.presentationError == "CPU surface presentation failed")
    val copyFaultLoss = FrameProbe()
    var copyFaultLossDone = 0
    copyFaultLoss.redrawCompletions.request(Runnable { copyFaultLossDone++ })
    copyFaultLoss.copyResult = BurinCpuPresentResult.NATIVE_COPY_FAILED
    copyFaultLoss.doFrame(1L)
    check(copyFaultLoss.presentationError?.contains("copy") == true && copyFaultLossDone == 0)
    copyFaultLoss.onLifecycle(copyFaultLoss.LIFECYCLE_TERMINATED)
    check(copyFaultLossDone == 1 && !copyFaultLoss.redrawCompletions.hasPending()) // Session loss ends it.
    // A null canvas never faults: it keeps retrying asynchronously until a post.
    val nullCanvas = FrameProbe()
    var nullCanvasDone = 0
    nullCanvas.redrawCompletions.request(Runnable { nullCanvasDone++ })
    nullCanvas.copyResult = BurinCpuPresentResult.CANVAS_UNAVAILABLE
    repeat(50) { nullCanvas.doFrame((it + 1).toLong()) }
    check(nullCanvas.running && nullCanvas.presentationError == null && nullCanvas.presentAttempts == 50 &&
        nullCanvas.redrawPending && nullCanvasDone == 0)
    nullCanvas.copyResult = null
    nullCanvas.doFrame(51L)
    check(nullCanvasDone == 1 && nullCanvas.posts == 1 && !nullCanvas.redrawPending && nullCanvas.running)

    // Finding 4a: Watchdog before any submission (init stuck in BUSY) reports a fault without stealing
    // EGL ownership or acknowledging the redraw. The presenter is kept: once its init succeeds,
    // presentation resumes on it, not on a cold fresh presenter, and its first successful swap
    // completes every waiter.
    val initialBusyGpu = FrameProbe()
    var initialBusyDone = 0
    initialBusyGpu.gpu = true
    initialBusyGpu.gpuRenderer = LegacyRenderer().apply { busy = true; retired = false }
    initialBusyGpu.surfaceRedrawNeededAsync(initialBusyGpu.holder, Runnable { initialBusyDone++ })
    initialBusyGpu.doFrame(1L)
    check(initialBusyDone == 0 && initialBusyGpu.running && initialBusyGpu.gpuWaitSampleNs != 0L &&
        initialBusyGpu.gpuSubmits == 0 && initialBusyGpu.posts == 0)
    initialBusyGpu.gpuWaitSampleNs = System.nanoTime() - TimeUnit.SECONDS.toNanos(3)
    initialBusyGpu.doFrame(2L)
    initialBusyGpu.doFrame(3L)
    val initialBusyOwner = initialBusyGpu.gpuRenderer!!
    check(initialBusyDone == 0 && !initialBusyGpu.running && initialBusyGpu.posts == 0 &&
        initialBusyGpu.presentationError?.contains("watchdog") == true &&
        !initialBusyOwner.retiring && initialBusyGpu.stalledRenderer === initialBusyOwner &&
        initialBusyGpu.gpuRenderer === initialBusyOwner && initialBusyGpu.redrawCompletions.hasPending())
    initialBusyGpu.surfaceRedrawNeededAsync(initialBusyGpu.holder, Runnable { initialBusyDone++ })
    check(initialBusyDone == 0) // Requests during the fault wait as well.
    check(initialBusyGpu.posted.isEmpty())
    initialBusyOwner.unstall()
    check(initialBusyGpu.presentationError != null && initialBusyGpu.posted.size == 1) // The worker only posts.
    initialBusyGpu.drainPosts()
    check(initialBusyGpu.running && initialBusyGpu.presentationError == null &&
        initialBusyGpu.gpuRenderer === initialBusyOwner && !initialBusyOwner.retiring &&
        initialBusyGpu.stalledRenderer == null && initialBusyDone == 0 && initialBusyGpu.created == 0)
    initialBusyGpu.doFrame(4L)
    check(initialBusyDone == 2 && initialBusyGpu.created == 0 && initialBusyGpu.gpuSubmits == 1 &&
        initialBusyGpu.gpuRenderer === initialBusyOwner && initialBusyGpu.running)
    // Init fails once it unblocks: that presenter retires, and its retirement resumes
    // presentation on a fresh one, whose first successful swap completes the waiter.
    val failedBusyGpu = FrameProbe()
    var failedBusyDone = 0
    failedBusyGpu.gpu = true
    failedBusyGpu.gpuRenderer = LegacyRenderer().apply { busy = true; retired = false }
    failedBusyGpu.surfaceRedrawNeededAsync(failedBusyGpu.holder, Runnable { failedBusyDone++ })
    failedBusyGpu.doFrame(1L)
    failedBusyGpu.gpuWaitSampleNs = System.nanoTime() - TimeUnit.SECONDS.toNanos(3)
    failedBusyGpu.doFrame(2L)
    val failedBusyOwner = failedBusyGpu.gpuRenderer!!
    check(failedBusyGpu.presentationError?.contains("watchdog") == true && !failedBusyOwner.retiring &&
        failedBusyGpu.stalledRenderer === failedBusyOwner)
    failedBusyOwner.unstall(ok = false)
    failedBusyGpu.drainPosts()
    check(failedBusyOwner.retiring && !failedBusyGpu.running && failedBusyDone == 0 &&
        failedBusyGpu.presentationError?.contains("watchdog") == true &&
        failedBusyGpu.stalledRenderer === failedBusyOwner && failedBusyGpu.gpuRenderer === failedBusyOwner)
    failedBusyOwner.retired = true
    failedBusyGpu.rendererRetired(failedBusyOwner)
    check(failedBusyGpu.running && failedBusyGpu.presentationError == null &&
        failedBusyGpu.gpuRenderer == null && failedBusyDone == 0 && failedBusyGpu.created == 0)
    failedBusyGpu.doFrame(3L)
    check(failedBusyDone == 1 && failedBusyGpu.created == 1 && failedBusyGpu.gpuSubmits == 1 &&
        failedBusyGpu.gpuRenderer !== failedBusyOwner && failedBusyGpu.running)
    // A stall notice for a presenter that is no longer the stalled one changes nothing.
    failedBusyGpu.rendererUnstalled(failedBusyOwner)
    check(failedBusyGpu.running && failedBusyGpu.presentationError == null && failedBusyGpu.created == 1)
    // Init turns READY just before the expiring tick: the healthy presenter submits, not retires.
    val lateReadyGpu = FrameProbe()
    var lateReadyDone = 0
    lateReadyGpu.gpu = true
    lateReadyGpu.gpuRenderer = LegacyRenderer().apply { busy = true; retired = false }
    lateReadyGpu.surfaceRedrawNeededAsync(lateReadyGpu.holder, Runnable { lateReadyDone++ })
    lateReadyGpu.doFrame(1L)
    check(lateReadyDone == 0 && lateReadyGpu.gpuSubmits == 0 && lateReadyGpu.gpuWaitSampleNs != 0L)
    val lateReadyOwner = lateReadyGpu.gpuRenderer!!
    lateReadyGpu.gpuWaitSampleNs = System.nanoTime() - TimeUnit.SECONDS.toNanos(3)
    lateReadyOwner.busy = false
    lateReadyGpu.doFrame(2L)
    check(lateReadyDone == 1 && lateReadyGpu.gpuSubmits == 1 && lateReadyGpu.running &&
        lateReadyGpu.presentationError == null && lateReadyGpu.gpuRenderer === lateReadyOwner &&
        !lateReadyOwner.retiring && lateReadyGpu.stalledRenderer == null && lateReadyGpu.created == 0 &&
        !lateReadyGpu.redrawPending && !lateReadyGpu.redrawCompletions.hasPending())

    // Finding 4b: Blocked GPU swap after a prior successful swap times out. The watchdog reports
    // the fault but cannot acknowledge the redraw the swap carries; only the swap's success does,
    // exactly once, and a repeated stale completion does not re-fire. The same presenter then recovers.
    val blockedSwapGpu = FrameProbe()
    var blockedSwapDone = 0
    blockedSwapGpu.gpu = true
    blockedSwapGpu.gpuRenderer = LegacyRenderer().apply { retired = false }
    blockedSwapGpu.doFrame(1L) // First swap succeeds (completedPresents = 1).
    check(blockedSwapGpu.gpuRenderer!!.completedPresents == 1L && blockedSwapGpu.gpuWaitSampleNs == 0L)
    blockedSwapGpu.gpuSubmitMode = 1 // Next swap blocks in BUSY.
    blockedSwapGpu.surfaceRedrawNeededAsync(blockedSwapGpu.holder, Runnable { blockedSwapDone++ })
    val blockedTicket = blockedSwapGpu.redrawCompletions.snapshot()
    blockedSwapGpu.doFrame(2L)
    check(blockedSwapDone == 0 && blockedSwapGpu.running && !blockedSwapGpu.redrawPending &&
        blockedSwapGpu.gpuRenderer!!.busy && blockedSwapGpu.gpuWaitSampleNs != 0L &&
        blockedSwapGpu.submitted == blockedTicket)
    val blockedOwner = blockedSwapGpu.gpuRenderer!!
    blockedSwapGpu.gpuWaitSampleNs = System.nanoTime() - TimeUnit.SECONDS.toNanos(3)
    blockedSwapGpu.doFrame(3L)
    check(blockedSwapDone == 0 && !blockedSwapGpu.running && blockedSwapGpu.posts == 0 &&
        blockedSwapGpu.presentationError?.contains("watchdog") == true &&
        !blockedOwner.retiring && blockedSwapGpu.stalledRenderer === blockedOwner)
    blockedSwapGpu.redrawCompletions.presented(blockedTicket) // The late swap succeeded.
    check(blockedSwapDone == 1 && blockedSwapGpu.presentationError != null)
    blockedSwapGpu.redrawCompletions.presented(blockedTicket) // Stale completion must not re-fire.
    check(blockedSwapDone == 1)
    blockedOwner.unstall()
    blockedSwapGpu.drainPosts()
    check(blockedSwapDone == 1 && blockedSwapGpu.running && blockedSwapGpu.presentationError == null &&
        blockedSwapGpu.gpuRenderer === blockedOwner && !blockedOwner.retiring && blockedSwapGpu.created == 0)
    // The blocked swap completes on the worker after the tick sampled completedPresents but
    // before the expiry decision: the re-read sees progress, resets the budget and keeps the presenter.
    val lateSwapGpu = FrameProbe()
    var lateSwapDone = 0
    lateSwapGpu.gpu = true
    lateSwapGpu.gpuRenderer = LegacyRenderer().apply { retired = false }
    lateSwapGpu.doFrame(1L)
    lateSwapGpu.gpuSubmitMode = 1
    lateSwapGpu.surfaceRedrawNeededAsync(lateSwapGpu.holder, Runnable { lateSwapDone++ })
    lateSwapGpu.doFrame(2L)
    val lateSwapOwner = lateSwapGpu.gpuRenderer!!
    check(lateSwapDone == 0 && lateSwapOwner.busy && lateSwapGpu.gpuWaitSampleNs != 0L &&
        lateSwapGpu.lastGpuPresentCount == 1L)
    lateSwapGpu.gpuWaitSampleNs = System.nanoTime() - TimeUnit.SECONDS.toNanos(3)
    lateSwapOwner.presentReads = 0
    lateSwapOwner.advanceOnRead = 2 // Read 1 is the tick's sample; read 2 is the expiry re-read.
    lateSwapOwner.onAdvance = {
        lateSwapOwner.busy = false
        lateSwapGpu.redrawCompletions.presented(lateSwapGpu.submitted!!)
    }
    lateSwapGpu.doFrame(3L)
    check(lateSwapOwner.presentReads >= 2 && lateSwapDone == 1 && lateSwapGpu.running &&
        lateSwapGpu.presentationError == null && lateSwapGpu.gpuRenderer === lateSwapOwner &&
        !lateSwapOwner.retiring && lateSwapGpu.stalledRenderer == null && lateSwapGpu.created == 0 &&
        lateSwapGpu.gpuSubmits == 2 && lateSwapGpu.lastGpuPresentCount == 2L &&
        lateSwapGpu.gpuWaitElapsedNs == 0L && lateSwapGpu.gpuWaitSampleNs == 0L)
    // Every interleaving of a successful blocked swap with the expiring tick: the worker counts
    // the swap, then publishes READY, at any of the tick's reads or after it. Whether the tick
    // sees progress or a stall, the same presenter keeps EGL and presents again, never retired
    // as an idle presenter without progress.
    fun expiringSwap(): Pair<FrameProbe, IntArray> {
        val probe = FrameProbe()
        val done = IntArray(1)
        probe.gpu = true
        probe.gpuRenderer = LegacyRenderer().apply { retired = false }
        probe.doFrame(1L)
        probe.gpuSubmitMode = 1
        probe.surfaceRedrawNeededAsync(probe.holder, Runnable { done[0]++ })
        probe.doFrame(2L)
        check(done[0] == 0 && probe.gpuRenderer!!.busy && probe.lastGpuPresentCount == 1L)
        probe.gpuWaitSampleNs = System.nanoTime() - TimeUnit.SECONDS.toNanos(3)
        probe.gpuRenderer!!.accesses = 0
        return probe to done
    }
    val (readProbe, _) = expiringSwap()
    readProbe.doFrame(3L)
    val tickReads = readProbe.gpuRenderer!!.accesses
    check(tickReads >= 2 && readProbe.stalledRenderer != null)
    var interleavings = 0
    for (countAt in 1..tickReads + 1) {
        for (readyAt in countAt..tickReads + 1) {
            val (probe, done) = expiringSwap()
            val owner = probe.gpuRenderer!!
            val ticket = probe.submitted!!
            owner.countOnAccess = countAt
            owner.readyOnAccess = readyAt
            owner.onCount = { probe.redrawCompletions.presented(ticket) }
            probe.doFrame(3L)
            check(probe.gpuRenderer === owner && !owner.retiring) { "retired at $countAt/$readyAt" }
            // The rest of the worker's job runs after the tick.
            owner.countOnAccess = 0
            owner.readyOnAccess = 0
            if (owner.accesses < countAt) {
                owner.completedPresents++
                probe.redrawCompletions.presented(ticket)
            }
            if (owner.busy) owner.unstall()
            probe.drainPosts()
            check(done[0] == 1 && probe.running && probe.presentationError == null &&
                probe.gpuRenderer === owner && !owner.retiring && probe.stalledRenderer == null &&
                probe.created == 0) { "lost presenter at $countAt/$readyAt" }
            interleavings++
        }
    }
    check(interleavings == (tickReads + 1) * (tickReads + 2) / 2)
    // Normal failure: a blocked job that ends in failure is a stall, then retirement.
    val (failedJob, failedDone) = expiringSwap()
    val failedOwner = failedJob.gpuRenderer!!
    failedJob.doFrame(3L)
    check(!failedJob.running && failedJob.presentationError?.contains("watchdog") == true &&
        failedJob.stalledRenderer === failedOwner && !failedOwner.retiring)
    failedOwner.unstall(ok = false)
    failedJob.drainPosts()
    check(failedDone[0] == 0 && failedOwner.retiring && failedJob.redrawCompletions.hasPending())
    failedOwner.retired = true // The worker released EGL; its retirement resumes on a fresh presenter.
    failedJob.rendererRetired(failedOwner)
    check(failedJob.running && failedJob.presentationError == null && failedJob.gpuRenderer == null &&
        failedJob.stalledRenderer == null && failedJob.redrawCompletions.hasPending())
    // A job that ended before the tick without a swap is idle without progress: still retired.
    val (idleJob, idleDone) = expiringSwap()
    val idleOwner = idleJob.gpuRenderer!!
    idleOwner.busy = false
    idleJob.doFrame(3L)
    check(idleDone[0] == 0 && !idleJob.running && idleJob.presentationError?.contains("watchdog") == true &&
        idleOwner.retiring && idleJob.stalledRenderer == null && idleJob.redrawCompletions.hasPending())

    // Finding 4c: Repeated fence admission (READY + retry) never progresses and expires without stealing
    // EGL ownership. An idle presenter that never progresses is a lasting outage: its retirement
    // does not reinitialize EGL, the waiter stays pending, and an explicit retry presents it.
    val fenceLoopGpu = FrameProbe()
    var fenceLoopDone = 0
    fenceLoopGpu.gpu = true
    fenceLoopGpu.gpuRenderer = LegacyRenderer().apply { retired = false }
    fenceLoopGpu.gpuSubmitMode = 2 // Fence BUSY -> READY + retry without incrementing completedPresents.
    fenceLoopGpu.surfaceRedrawNeededAsync(fenceLoopGpu.holder, Runnable { fenceLoopDone++ })
    fenceLoopGpu.doFrame(1L)
    fenceLoopGpu.doFrame(2L)
    check(fenceLoopDone == 0 && fenceLoopGpu.running && fenceLoopGpu.gpuSubmits == 2 &&
        fenceLoopGpu.gpuRenderer!!.completedPresents == 0L && fenceLoopGpu.gpuRenderer!!.needsAttention)
    fenceLoopGpu.gpuWaitSampleNs = System.nanoTime() - TimeUnit.SECONDS.toNanos(3)
    fenceLoopGpu.doFrame(3L)
    val fenceOwner = fenceLoopGpu.gpuRenderer!!
    check(fenceLoopDone == 0 && !fenceLoopGpu.running && fenceLoopGpu.gpuSubmits == 2 &&
        fenceLoopGpu.presentationError?.contains("watchdog") == true &&
        fenceOwner.retiring && fenceLoopGpu.stalledRenderer == null)
    fenceOwner.retired = true
    fenceLoopGpu.rendererRetired(fenceOwner)
    fenceLoopGpu.doFrame(4L)
    check(fenceLoopDone == 0 && !fenceLoopGpu.running && fenceLoopGpu.created == 0 &&
        fenceLoopGpu.gpuSubmits == 2 && fenceLoopGpu.presentationError?.contains("watchdog") == true)
    fenceLoopGpu.gpuSubmitMode = 0
    fenceLoopGpu.requestRedraw()
    fenceLoopGpu.doFrame(5L) // Drops the retired owner.
    fenceLoopGpu.doFrame(6L) // A fresh presenter swaps.
    check(fenceLoopDone == 1 && fenceLoopGpu.running && fenceLoopGpu.created == 1 &&
        fenceLoopGpu.gpuRenderer !== fenceOwner && fenceLoopGpu.presentationError == null)

    // Finding 4d: Continuous GPU animation with successful swaps resets active waiting and never expires.
    val continuousGpu = FrameProbe()
    var continuousDone = 0
    continuousGpu.gpu = true
    continuousGpu.gpuRenderer = LegacyRenderer().apply { retired = false }
    continuousGpu.stepProducesDamage = true
    repeat(5) { i ->
        continuousGpu.surfaceRedrawNeededAsync(continuousGpu.holder, Runnable { continuousDone++ })
        continuousGpu.doFrame((i + 1).toLong())
        // Simulate active waiting that would exceed 2s if the completed swap did not reset it.
        continuousGpu.gpuWaitElapsedNs = TimeUnit.MILLISECONDS.toNanos(1500)
        continuousGpu.gpuWaitSampleNs = System.nanoTime() - TimeUnit.MILLISECONDS.toNanos(700)
    }
    check(continuousGpu.running && continuousGpu.presentationError == null &&
        continuousGpu.gpuRenderer!!.completedPresents == 5L && continuousDone == 5)

    // Finding 4e: Background pause time is excluded from GPU wait timeout; active foreground waiting still expires.
    val bgPausedGpu = FrameProbe()
    var bgPausedDone = 0
    bgPausedGpu.gpu = true
    bgPausedGpu.gpuRenderer = LegacyRenderer().apply { busy = true; retired = false }
    bgPausedGpu.surfaceRedrawNeededAsync(bgPausedGpu.holder, Runnable { bgPausedDone++ })
    bgPausedGpu.doFrame(1L)
    bgPausedGpu.gpuWaitElapsedNs = TimeUnit.MILLISECONDS.toNanos(1850)
    bgPausedGpu.gpuWaitSampleNs = System.nanoTime()
    bgPausedGpu.onLifecycle(bgPausedGpu.LIFECYCLE_BACKGROUND)
    check(!bgPausedGpu.running && bgPausedGpu.gpuWaitSampleNs == 0L)
    Thread.sleep(250) // Wall clock exceeds 2.1s, but background pause must be excluded.
    bgPausedGpu.onLifecycle(bgPausedGpu.LIFECYCLE_FOREGROUND)
    bgPausedGpu.doFrame(2L)
    check(bgPausedGpu.running && bgPausedGpu.presentationError == null && bgPausedDone == 0)
    Thread.sleep(200) // Active foreground wait now pushes total active wait past 2.0s.
    bgPausedGpu.doFrame(3L)
    check(!bgPausedGpu.running && bgPausedGpu.presentationError?.contains("watchdog") == true &&
        bgPausedDone == 0 && bgPausedGpu.gpuRenderer != null && !bgPausedGpu.gpuRenderer!!.retiring &&
        bgPausedGpu.stalledRenderer === bgPausedGpu.gpuRenderer)
    // The stalled presenter unblocks while paused: the fault clears, but pause holds until foreground.
    val bgOwner = bgPausedGpu.gpuRenderer!!
    bgPausedGpu.onLifecycle(bgPausedGpu.LIFECYCLE_BACKGROUND)
    bgOwner.unstall()
    bgPausedGpu.drainPosts()
    check(!bgPausedGpu.running && bgPausedGpu.presentationError == null && bgPausedDone == 0)
    bgPausedGpu.onLifecycle(bgPausedGpu.LIFECYCLE_FOREGROUND)
    bgPausedGpu.doFrame(4L)
    check(bgPausedGpu.running && bgPausedDone == 1 && bgPausedGpu.gpuRenderer === bgOwner)

    // Finding 4f (review of 7a8d8f45): A valid swap taking >2500ms of real time. Request A rides the
    // swap; request B arrives after submission; request C arrives during the fault. The watchdog
    // reports a bounded fault at 2s without waiting on the UI thread and acknowledges none of them.
    // The late swap completes A alone. The end of that job on its worker then resumes presentation
    // on the same presenter without requestRedraw, and its next successful swap completes B and C
    // exactly once.
    val slowSwap = FrameProbe()
    var slowDone = 0
    var slowLateDone = 0
    var slowFaultDone = 0
    slowSwap.gpu = true
    slowSwap.gpuRenderer = LegacyRenderer().apply { retired = false }
    slowSwap.gpuSubmitMode = 1
    slowSwap.surfaceRedrawNeededAsync(slowSwap.holder, Runnable { slowDone++ })
    val slowStart = System.nanoTime()
    slowSwap.doFrame(1L)
    val slowTicket = slowSwap.submitted!!
    val slowRenderer = slowSwap.gpuRenderer!!
    check(slowRenderer.busy && slowSwap.running && slowDone == 0 && slowSwap.gpuWaitSampleNs != 0L)
    // A newer request is not carried by the in-flight swap.
    slowSwap.surfaceRedrawNeededAsync(slowSwap.holder, Runnable { slowLateDone++ })
    val swapRelease = CountDownLatch(1)
    val swapEnded = CountDownLatch(1)
    val uiQueue = LinkedBlockingQueue<Runnable>() // Stands in for View.post to the UI thread.
    // Stands in for the presenter worker: the swap's success, then the end of that job.
    val egl = Thread {
        if (swapRelease.await(10, TimeUnit.SECONDS)) {
            uiQueue.put(Runnable {
                slowRenderer.completedPresents++
                slowSwap.redrawCompletions.presented(slowTicket)
            })
        }
        uiQueue.put(Runnable {
            slowRenderer.unstall()
            slowSwap.drainPosts()
        })
        swapEnded.countDown()
    }
    egl.start()
    try {
        Thread.sleep(2100)
        val watchdogStart = System.nanoTime()
        slowSwap.doFrame(2L)
        check(System.nanoTime() - watchdogStart < TimeUnit.MILLISECONDS.toNanos(100)) // No UI wait.
        check(!slowSwap.running && slowSwap.presentationError?.contains("watchdog") == true &&
            slowDone == 0 && slowLateDone == 0 && !slowRenderer.retiring && slowSwap.gpuRenderer === slowRenderer &&
            slowSwap.stalledRenderer === slowRenderer)
        slowSwap.surfaceRedrawNeededAsync(slowSwap.holder, Runnable { slowFaultDone++ })
        check(slowDone == 0 && slowLateDone == 0 && slowFaultDone == 0)
        val untilSlow = slowStart + TimeUnit.MILLISECONDS.toNanos(2600) - System.nanoTime()
        if (untilSlow > 0L) Thread.sleep(TimeUnit.NANOSECONDS.toMillis(untilSlow) + 1)
        check(uiQueue.isEmpty() && slowDone == 0 && slowLateDone == 0 && slowFaultDone == 0) // Beyond 2500ms.
        slowSwap.gpuSubmitMode = 0
        swapRelease.countDown()
        check(swapEnded.await(1, TimeUnit.SECONDS))
        checkNotNull(uiQueue.poll(1, TimeUnit.SECONDS)).run()
        check(slowDone == 1 && slowLateDone == 0 && slowFaultDone == 0 &&
            slowSwap.presentationError != null && !slowSwap.running)
        checkNotNull(uiQueue.poll(1, TimeUnit.SECONDS)).run()
    } finally {
        swapRelease.countDown()
        egl.join(1000)
    }
    check(System.nanoTime() - slowStart >= TimeUnit.MILLISECONDS.toNanos(2500) &&
        slowSwap.running && slowSwap.presentationError == null && slowSwap.gpuRenderer === slowRenderer &&
        slowSwap.stalledRenderer == null && slowDone == 1 && slowLateDone == 0 && slowFaultDone == 0)
    slowSwap.doFrame(3L) // No requestRedraw: the warm presenter swaps again.
    check(slowSwap.running && slowSwap.presentationError == null && slowSwap.gpuRenderer === slowRenderer &&
        slowSwap.created == 0 && slowRenderer.completedPresents == 2L &&
        slowDone == 1 && slowLateDone == 1 && slowFaultDone == 1)
    slowSwap.redrawCompletions.presented(slowTicket) // The stale swap result cannot re-fire.
    slowSwap.doFrame(4L)
    check(slowDone == 1 && slowLateDone == 1 && slowFaultDone == 1 && slowSwap.created == 0)

    // Finding 4g: The stalled swap actually fails. A requestRedraw while the presenter is still blocked
    // hits the GPU watchdog again, which keeps the redraw as well. The failed swap posts no
    // presented(), so nothing is acknowledged until the presenter retires, presentation resumes by
    // itself, and a fresh presenter's successful swap completes the redraw.
    val failedSlowSwap = FrameProbe()
    var failedSlowDone = 0
    failedSlowSwap.gpu = true
    failedSlowSwap.gpuRenderer = LegacyRenderer().apply { retired = false }
    failedSlowSwap.gpuSubmitMode = 1
    failedSlowSwap.surfaceRedrawNeededAsync(failedSlowSwap.holder, Runnable { failedSlowDone++ })
    failedSlowSwap.doFrame(1L)
    val failedSlowOwner = failedSlowSwap.gpuRenderer!!
    failedSlowSwap.gpuWaitSampleNs = System.nanoTime() - TimeUnit.SECONDS.toNanos(3)
    failedSlowSwap.doFrame(2L)
    check(failedSlowDone == 0 && failedSlowSwap.presentationError?.contains("watchdog") == true &&
        failedSlowSwap.stalledRenderer === failedSlowOwner)
    failedSlowSwap.requestRedraw()
    check(failedSlowSwap.stalledRenderer == null)
    failedSlowSwap.doFrame(3L)
    check(failedSlowSwap.running && failedSlowSwap.gpuWaitSampleNs != 0L && failedSlowDone == 0 &&
        failedSlowSwap.eglRetireStartedNs == 0L && !failedSlowOwner.retiring)
    failedSlowSwap.gpuWaitSampleNs = System.nanoTime() - TimeUnit.SECONDS.toNanos(3)
    failedSlowSwap.doFrame(4L)
    check(!failedSlowSwap.running && failedSlowSwap.presentationError?.contains("GPU presentation watchdog") == true &&
        failedSlowDone == 0 && failedSlowSwap.stalledRenderer === failedSlowOwner)
    // Swap failed: no presented() was posted. The end of the job retires the presenter.
    failedSlowOwner.unstall(ok = false)
    failedSlowSwap.drainPosts()
    check(failedSlowOwner.retiring && !failedSlowSwap.running && failedSlowDone == 0 &&
        failedSlowSwap.stalledRenderer === failedSlowOwner)
    // The worker then releases EGL and reports retirement.
    failedSlowOwner.retired = true
    failedSlowSwap.gpuSubmitMode = 0
    failedSlowSwap.rendererRetired(failedSlowOwner)
    check(failedSlowDone == 0 && failedSlowSwap.running && failedSlowSwap.presentationError == null &&
        failedSlowSwap.gpuRenderer == null && failedSlowOwner.completedPresents == 0L)
    failedSlowSwap.doFrame(5L)
    check(failedSlowDone == 1 && failedSlowSwap.created == 1 && failedSlowSwap.running)

    // A failed swap without a stall falls back to CPU. The redraw waits for the CPU post; when the
    // fallback is rejected the fatal error stays visible, the redraw stays pending, and EGL is not
    // reinitialized on later ticks.
    val failedSwapCpu = FrameProbe()
    var failedSwapCpuDone = 0
    failedSwapCpu.gpu = true
    failedSwapCpu.gpuRenderer = LegacyRenderer().apply { failed = true }
    failedSwapCpu.surfaceRedrawNeededAsync(failedSwapCpu.holder, Runnable { failedSwapCpuDone++ })
    failedSwapCpu.doFrame(1L)
    check(failedSwapCpuDone == 0 && !failedSwapCpu.gpu && failedSwapCpu.cpuFallbackPending && failedSwapCpu.running)
    failedSwapCpu.doFrame(2L)
    check(failedSwapCpuDone == 1 && failedSwapCpu.posts == 1 && failedSwapCpu.presentationError == null)
    val rejectedFallback = FrameProbe()
    var rejectedFallbackDone = 0
    rejectedFallback.gpu = true
    rejectedFallback.acceptCpuMode = false
    rejectedFallback.gpuRenderer = LegacyRenderer().apply { failed = true }
    rejectedFallback.surfaceRedrawNeededAsync(rejectedFallback.holder, Runnable { rejectedFallbackDone++ })
    rejectedFallback.doFrame(1L)
    rejectedFallback.doFrame(2L)
    check(rejectedFallbackDone == 0 && !rejectedFallback.running && rejectedFallback.created == 0 &&
        rejectedFallback.steps == 1 && rejectedFallback.presentationError?.contains("CPU fallback") == true &&
        rejectedFallback.redrawCompletions.hasPending())

    // Surface loss releases a redraw even while its swap is in flight. A late result from the lost
    // surface cannot complete a waiter of the next surface.
    val lostSwap = ResizeProbe()
    var lostDone = 0
    lostSwap.surfaceRedrawNeededAsync(lostSwap.holder, Runnable { lostDone++ })
    val lostTicket = lostSwap.redrawCompletions.snapshot()
    lostSwap.failPresentation("GPU presentation watchdog expired")
    check(lostDone == 0 && !lostSwap.running && lostSwap.redrawCompletions.hasPending())
    lostSwap.surfaceDestroyed(lostSwap.holder)
    check(lostDone == 1 && !lostSwap.redrawCompletions.hasPending())
    lostSwap.surfaceCreated(lostSwap.holder)
    var nextSurfaceDone = 0
    lostSwap.surfaceRedrawNeededAsync(lostSwap.holder, Runnable { nextSurfaceDone++ })
    lostSwap.redrawCompletions.presented(lostTicket)
    check(nextSurfaceDone == 0 && lostDone == 1 && lostSwap.running && lostSwap.presentationError == null)
    lostSwap.redrawCompletions.presented(lostSwap.redrawCompletions.snapshot())
    check(nextSurfaceDone == 1)

    // Session replacement while session 1's swap is in flight: that swap shows session 1's frame, so
    // its late success is stale and the waiter stays pending for session 2's first presentation.
    val staleSession = ResizeProbe().apply { ownsNativeSession = false }
    var staleDone = 0
    staleSession.surfaceRedrawNeededAsync(staleSession.holder, Runnable { staleDone++ })
    val staleTicket = staleSession.redrawCompletions.snapshot()
    staleSession.failPresentation("GPU presentation watchdog expired")
    staleSession.attachNativeSession(2L, takeOwnership = false)
    check(staleDone == 0 && staleSession.presentationError == null && staleSession.running &&
        staleSession.detachedHandles == listOf(1L))
    staleSession.redrawCompletions.presented(staleTicket)
    check(staleDone == 0)
    staleSession.redrawCompletions.presented(staleSession.redrawCompletions.snapshot())
    check(staleDone == 1)

    val damageFake = LegacyProbe()
    damageFake.nativeStepFrame(1L, 0L)
    damageFake.stepProducesDamage = false
    damageFake.nativeStepFrame(1L, 0L)
    check(damageFake.nativeDamage)
    check(damageFake.nativeTakeDamage(1L, false) && !damageFake.nativeDamage)
    check(!damageFake.nativeTakeDamage(1L, false))

    val holder = LegacyHolder()
    // Finding 5 (CPU legacy): transient CPU post outage recovers synchronously and clears legacyRedrawError.
    val cpuDelay = LegacyProbe()
    cpuDelay.legacyRedrawError = "prior gpu deferral"
    cpuDelay.copyReadyAt = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(150)
    cpuDelay.redrawCompletions.request(Runnable { check(cpuDelay.posts == 1) })
    cpuDelay.surfaceRedrawNeeded(cpuDelay.holder)
    check(cpuDelay.posts == 1 && cpuDelay.error == null && cpuDelay.legacyRedrawError == null &&
        cpuDelay.steps == 1 && !cpuDelay.nativeDamage && !cpuDelay.redrawPending)
    cpuDelay.stepProducesDamage = false
    cpuDelay.doFrame(1L)
    check(cpuDelay.posts == 1 && cpuDelay.steps == 2 && !cpuDelay.nativeDamage && !cpuDelay.redrawPending)

    // Finding 5 (GPU legacy rejection): GPU-selected legacy callback preserves GPU mode and async renderer,
    // records unavailability in legacyRedrawError, keeps presentationError clean, retains async promises,
    // avoids lockCanvas and synchronous eglSwapBuffers, and lets normal async doFrame present.
    val gpuLegacy = LegacyProbe()
    var gpuLegacyPromiseDone = 0
    gpuLegacy.gpu = true
    val existingGpuRenderer = LegacyRenderer().apply { retired = false }
    gpuLegacy.gpuRenderer = existingGpuRenderer
    gpuLegacy.redrawCompletions.request(Runnable { gpuLegacyPromiseDone++ })
    gpuLegacy.surfaceRedrawNeeded(gpuLegacy.holder)
    check(gpuLegacy.gpu && gpuLegacy.gpuRenderer === existingGpuRenderer && !existingGpuRenderer.retiring &&
        gpuLegacy.posts == 0 && gpuLegacy.gpuPosts == 0 && gpuLegacy.created == 0 && gpuLegacy.fallbacks == 0 &&
        gpuLegacy.legacyRedrawError != null && gpuLegacy.presentationError == null &&
        gpuLegacy.running && gpuLegacy.redrawPending && gpuLegacyPromiseDone == 0 && gpuLegacy.steps == 1)
    gpuLegacy.stepProducesDamage = false
    gpuLegacy.doFrame(1L)
    check(gpuLegacy.gpu && gpuLegacy.posts == 0 && gpuLegacy.gpuPosts == 1 &&
        gpuLegacy.presentationError == null && !gpuLegacy.redrawPending && gpuLegacyPromiseDone == 1)

    // Finding 5 (GPU legacy with retiring predecessor): defers asynchronously without blocking or downgrading.
    val gpuRetiringLegacy = LegacyProbe()
    var gpuRetiringPromiseDone = 0
    gpuRetiringLegacy.gpu = true
    val retiringPred = LegacyRenderer().apply {
        retiring = true; retired = false
        releaseAt = System.nanoTime() + TimeUnit.SECONDS.toNanos(5)
    }
    gpuRetiringLegacy.gpuRenderer = retiringPred
    gpuRetiringLegacy.redrawCompletions.request(Runnable { gpuRetiringPromiseDone++ })
    val retiringStart = System.nanoTime()
    gpuRetiringLegacy.surfaceRedrawNeeded(gpuRetiringLegacy.holder)
    check(System.nanoTime() - retiringStart < TimeUnit.MILLISECONDS.toNanos(500) &&
        gpuRetiringLegacy.gpu && gpuRetiringLegacy.gpuRenderer === retiringPred &&
        gpuRetiringLegacy.posts == 0 && gpuRetiringLegacy.gpuPosts == 0 &&
        gpuRetiringLegacy.legacyRedrawError != null && gpuRetiringLegacy.presentationError == null &&
        gpuRetiringLegacy.running && gpuRetiringLegacy.redrawPending && gpuRetiringPromiseDone == 0)

    // Finding 5 (CPU legacy with predecessor EGL retirement): posts synchronously only after EGL retires.
    val retirement = LegacyProbe()
    retirement.gpuRenderer = LegacyRenderer().apply {
        retired = false; releaseAt = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(150)
    }
    retirement.surfaceRedrawNeeded(retirement.holder)
    check(retirement.posts == 1 && retirement.error == null && retirement.legacyRedrawError == null &&
        retirement.gpuRenderer == null && retirement.steps == 1 &&
        !retirement.nativeDamage && !retirement.redrawPending)

    // Finding 5 (CPU legacy with stuck predecessor EGL): expires via watchdog without stealing EGL ownership
    // or calling lockCanvas. Note: watchdog bounds view-side waiting, not native driver teardown in release().
    val stuckPredecessor = LegacyProbe()
    val stuckPredRenderer = LegacyRenderer().apply {
        retired = false; releaseAt = System.nanoTime() + TimeUnit.SECONDS.toNanos(10)
    }
    stuckPredecessor.gpuRenderer = stuckPredRenderer
    var stuckPredDone = 0
    stuckPredecessor.redrawCompletions.request(Runnable { stuckPredDone++ })
    stuckPredecessor.surfaceRedrawNeeded(stuckPredecessor.holder)
    check(stuckPredecessor.posts == 0 && stuckPredecessor.error?.contains("watchdog") == true &&
        !stuckPredecessor.running && stuckPredecessor.gpuRenderer === stuckPredRenderer &&
        stuckPredRenderer.retiring && stuckPredecessor.stalledRenderer === stuckPredRenderer && stuckPredDone == 0)
    // Once the predecessor releases EGL, frame callbacks resume and post on their own.
    stuckPredRenderer.retired = true
    stuckPredecessor.rendererRetired(stuckPredRenderer)
    check(stuckPredecessor.running && stuckPredecessor.presentationError == null &&
        stuckPredecessor.gpuRenderer == null && stuckPredDone == 0)
    stuckPredecessor.doFrame(1L)
    check(stuckPredecessor.posts == 1 && stuckPredDone == 1 && stuckPredecessor.running)

    // Finding 5 (CPU legacy on unadmitted surface): returns early without stepping or calling lockCanvas.
    val unadmittedLegacy = LegacyProbe().apply { surfaceAttached = false }
    unadmittedLegacy.surfaceRedrawNeeded(unadmittedLegacy.holder)
    check(unadmittedLegacy.posts == 0 && unadmittedLegacy.steps == 0 && unadmittedLegacy.presentationError == null)

    // Recoverable CPU legacy lockCanvas null beyond 2s bounds blocking, records
    // legacyRedrawError, preserves pending damage and async completions, resumes
    // normal callbacks, and allows later doFrame success without resize.
    val watchdog = LegacyProbe()
    var watchdogDone = 0
    watchdog.copy = false
    watchdog.redrawCompletions.request(Runnable { watchdogDone++ })
    val watchdogCbBefore = Choreographer.callbacks
    val watchdogStart = System.nanoTime()
    watchdog.surfaceRedrawNeeded(watchdog.holder)
    val watchdogElapsed = System.nanoTime() - watchdogStart
    check(watchdogElapsed >= TimeUnit.MILLISECONDS.toNanos(1900) &&
        watchdogElapsed < TimeUnit.MILLISECONDS.toNanos(5000))
    check(watchdog.posts == 0 && watchdog.error == null && watchdog.presentationError == null &&
        watchdog.legacyRedrawError != null && watchdog.running &&
        !watchdog.nativeDamage && watchdog.redrawPending && watchdogDone == 0 &&
        Choreographer.callbacks == watchdogCbBefore + 1)
    watchdog.stepProducesDamage = false
    watchdog.doFrame(1L)
    check(watchdog.posts == 0 && watchdog.running && watchdog.presentationError == null &&
        watchdog.legacyRedrawError != null && watchdog.redrawPending && watchdogDone == 0)
    watchdog.copy = true
    watchdog.doFrame(2L)
    check(watchdog.posts == 1 && watchdog.running && watchdog.presentationError == null &&
        watchdog.legacyRedrawError == null && !watchdog.redrawPending && watchdogDone == 1)
    watchdog.doFrame(3L)
    check(watchdog.posts == 1 && watchdog.running && watchdogDone == 1)

    // Real fatal errors and teardown during CPU legacy redraw still terminate promptly.
    val stepFailLegacy = LegacyProbe()
    var stepFailDone = 0
    stepFailLegacy.stepResult = -1
    stepFailLegacy.redrawCompletions.request(Runnable { stepFailDone++ })
    stepFailLegacy.surfaceRedrawNeeded(stepFailLegacy.holder)
    check(stepFailLegacy.posts == 0 && stepFailLegacy.presentationError != null &&
        !stepFailLegacy.running && stepFailDone == 0)

    val invalidDuringLegacy = LegacyProbe()
    var invalidDuringDone = 0
    invalidDuringLegacy.copy = false
    invalidDuringLegacy.redrawCompletions.request(Runnable { invalidDuringDone++ })
    invalidDuringLegacy.onPresentAttempt = { invalidDuringLegacy.holder.surface.isValid = false }
    val invalidStart = System.nanoTime()
    invalidDuringLegacy.surfaceRedrawNeeded(invalidDuringLegacy.holder)
    check(System.nanoTime() - invalidStart < TimeUnit.SECONDS.toNanos(1) &&
        invalidDuringLegacy.posts == 0 && invalidDuringLegacy.presentationError != null &&
        !invalidDuringLegacy.running && invalidDuringDone == 0) // surfaceDestroyed releases it.

    val teardownDuringLegacy = LegacyProbe()
    var teardownDuringDone = 0
    teardownDuringLegacy.copy = false
    teardownDuringLegacy.redrawCompletions.request(Runnable { teardownDuringDone++ })
    teardownDuringLegacy.onPresentAttempt = {
        teardownDuringLegacy.surfaceExists = false
        teardownDuringLegacy.surfaceAttached = false
        teardownDuringLegacy.running = false
        teardownDuringLegacy.redrawCompletions.cancel()
    }
    val teardownStart = System.nanoTime()
    teardownDuringLegacy.surfaceRedrawNeeded(teardownDuringLegacy.holder)
    check(System.nanoTime() - teardownStart < TimeUnit.SECONDS.toNanos(1) &&
        teardownDuringLegacy.posts == 0 && teardownDuringLegacy.presentationError == null &&
        !teardownDuringLegacy.running && teardownDuringDone == 1)

    val interrupted = LegacyProbe()
    Thread.currentThread().interrupt()
    interrupted.surfaceRedrawNeeded(holder)
    check(interrupted.error?.contains("interrupted") == true && Thread.interrupted())

    // Finding 5 (CPU -> GPU switch during on_frame): preserves GPU mode without sync GPU swap or lockCanvas.
    val cpuToGpu = LegacyProbe()
    var cpuToGpuPromiseDone = 0
    cpuToGpu.modeOnFirstStep = true
    cpuToGpu.redrawCompletions.request(Runnable { cpuToGpuPromiseDone++ })
    cpuToGpu.surfaceRedrawNeeded(cpuToGpu.holder)
    check(cpuToGpu.gpu && cpuToGpu.posts == 0 && cpuToGpu.gpuPosts == 0 && cpuToGpu.created == 0 &&
        cpuToGpu.fallbacks == 0 && cpuToGpu.legacyRedrawError != null && cpuToGpu.presentationError == null &&
        cpuToGpu.running && cpuToGpu.redrawPending && cpuToGpuPromiseDone == 0 && cpuToGpu.steps == 1)
    cpuToGpu.stepProducesDamage = false
    cpuToGpu.doFrame(1L)
    check(cpuToGpu.gpu && cpuToGpu.posts == 0 && cpuToGpu.gpuPosts == 1 && cpuToGpu.created == 1 &&
        cpuToGpu.presentationError == null && !cpuToGpu.redrawPending && cpuToGpuPromiseDone == 1)

    // Finding 5 (GPU -> CPU switch during on_frame): safely retires EGL then posts CPU synchronously.
    val gpuToCpu = LegacyProbe()
    gpuToCpu.gpu = true
    gpuToCpu.gpuRenderer = LegacyRenderer()
    gpuToCpu.modeOnFirstStep = false
    gpuToCpu.surfaceRedrawNeeded(gpuToCpu.holder)
    check(!gpuToCpu.gpu && gpuToCpu.posts == 1 && gpuToCpu.gpuPosts == 0 && gpuToCpu.created == 0 &&
        gpuToCpu.gpuRenderer == null && gpuToCpu.legacyRedrawError == null && gpuToCpu.presentationError == null &&
        gpuToCpu.steps == 1 && !gpuToCpu.nativeDamage && !gpuToCpu.redrawPending)
    gpuToCpu.stepProducesDamage = false
    gpuToCpu.doFrame(1L)
    check(gpuToCpu.posts == 1 && gpuToCpu.steps == 2 && !gpuToCpu.nativeDamage)

    // If CPU fallback was already pending and on_frame insists on GPU again, fail presentation cleanly.
    val insistGpu = LegacyProbe()
    insistGpu.cpuFallbackPending = true
    insistGpu.modeOnEveryStep = true
    insistGpu.surfaceRedrawNeeded(insistGpu.holder)
    check(insistGpu.posts == 0 && insistGpu.gpuPosts == 0 &&
        insistGpu.error?.contains("selected GPU again") == true && !insistGpu.running && insistGpu.steps == 1)

    // API 26+ preserves GPU mode on normal admission and async route.
    val api26Gpu = ResizeProbe().apply {
        nativeHandle = 0L
        ownsNativeSession = true
        preferGpuInstanced = true
        surfaceExists = false
        surfaceAttached = false
        running = false
    }
    api26Gpu.surfaceCreated(api26Gpu.holder)
    check(api26Gpu.surfaceAttached && !api26Gpu.surfaceCpuOnly && api26Gpu.lastCreatedGpuMode == true &&
        api26Gpu.gpu && api26Gpu.initGpuCalls == 1 && api26Gpu.gpuRenderer != null &&
        api26Gpu.running && api26Gpu.presentationError == null)

    // #114: preferGpuInstanced only requests a mode at view-owned creation. A session supplied through
    // attachNativeSession keeps native's mode through admission before or after the surface, either
    // ownership, resize, repeated attach, explicit repair, lifecycle and a new surface. A CPU session is
    // never switched to GPU, so its first frame steps in CPU mode and posts the CPU framebuffer.
    fun checkFrame(p: ResizeProbe, gpu: Boolean) {
        val steps = p.stepModes.size
        val cpuPosts = p.cpuPosts
        val gpuSubmits = p.gpuSubmits
        p.doFrame(1L)
        check(p.stepModes.size == steps + 1 && p.stepModes.last() == gpu && p.running &&
            p.presentationError == null && p.cpuFramebufferReleases == 0)
        if (gpu) check(p.gpuSubmits == gpuSubmits + 1 && p.cpuPosts == cpuPosts)
        else check(p.cpuPosts == cpuPosts + 1 && p.gpuSubmits == gpuSubmits && p.gpuRenderer == null)
    }
    fun checkMode(p: ResizeProbe, gpu: Boolean, inits: Int) {
        check(p.surfaceAttached && p.running && p.presentationError == null && p.gpu == gpu &&
            p.cpuFramebufferReleases == 0 && p.initGpuCalls == inits && (p.gpuRenderer != null) == gpu)
    }
    for (prefer in listOf(false, true)) for (externalGpu in listOf(false, true))
    for (surfaceFirst in listOf(false, true)) for (own in listOf(false, true)) {
        val ext = ResizeProbe().apply {
            nativeHandle = 0L
            // A borrowed session not provided yet: the surface must not create one.
            ownsNativeSession = false
            preferGpuInstanced = prefer
            surfaceExists = false
            surfaceAttached = false
            running = false
        }
        ext.gpu = externalGpu // The mode native created the embedder's session in.
        if (surfaceFirst) ext.surfaceCreated(ext.holder)
        ext.attachNativeSession(100L, takeOwnership = own)
        if (!surfaceFirst) ext.surfaceCreated(ext.holder)
        val inits = if (externalGpu) 1 else 0
        checkMode(ext, externalGpu, inits)
        check(ext.createdSessions == 0 && ext.lastCreatedGpuMode == null && ext.stepModes.isEmpty() &&
            ext.attaches == listOf(listOf<Number>(100L, 96, 64, 1f)))
        checkFrame(ext, externalGpu)
        ext.surfaceChanged(ext.holder, 0, 48, 32)
        checkMode(ext, externalGpu, inits)
        checkFrame(ext, externalGpu)
        // Repeated attach of the admitted handle is idempotent.
        repeat(2) { ext.attachNativeSession(100L, takeOwnership = own) }
        checkMode(ext, externalGpu, inits)
        check(ext.attaches.size == 1 && ext.detachedHandles.isEmpty() && ext.destroyedHandles.isEmpty())
        // Explicit repair retries on the admitted surface without touching the mode.
        ext.failPresentation("embedder fault")
        ext.requestRedraw()
        checkMode(ext, externalGpu, inits)
        checkFrame(ext, externalGpu)
        ext.onLifecycle(ext.LIFECYCLE_BACKGROUND)
        ext.onLifecycle(ext.LIFECYCLE_FOREGROUND)
        checkMode(ext, externalGpu, inits)
        checkFrame(ext, externalGpu)
        // A new surface admits the same session in the same mode.
        ext.surfaceDestroyed(ext.holder)
        ext.surfaceCreated(ext.holder)
        checkMode(ext, externalGpu, if (externalGpu) 2 else 0)
        check(ext.attaches.size == 2 && ext.detachedHandles == listOf(100L) && ext.destroyedHandles.isEmpty())
        checkFrame(ext, externalGpu)
    }

    // A rejected admission of a supplied session, repaired by re-attaching the same handle, by
    // requestRedraw or by a replacement, admits in native's mode. The replacement may change mode.
    for (prefer in listOf(false, true)) for (firstGpu in listOf(false, true))
    for (nextGpu in listOf(false, true)) for (own in listOf(false, true)) for (route in 0..2) {
        if (route != 2 && nextGpu != firstGpu) continue
        val rej = ResizeProbe().apply {
            nativeHandle = 0L
            ownsNativeSession = false
            preferGpuInstanced = prefer
            surfaceExists = false
            surfaceAttached = false
            running = false
            attachAccepted = false
        }
        rej.surfaceCreated(rej.holder)
        rej.gpu = firstGpu
        rej.attachNativeSession(110L, takeOwnership = own)
        check(!rej.surfaceAttached && !rej.running && rej.presentationError != null && rej.gpu == firstGpu &&
            rej.initGpuCalls == 0 && rej.gpuRenderer == null && rej.cpuFramebufferReleases == 0)
        rej.attachAccepted = true
        when (route) {
            0 -> rej.attachNativeSession(110L, takeOwnership = own)
            1 -> rej.requestRedraw()
            else -> {
                rej.gpu = nextGpu
                rej.attachNativeSession(111L, takeOwnership = own)
            }
        }
        checkMode(rej, nextGpu, if (nextGpu) 1 else 0)
        check(rej.createdSessions == 0 && rej.detachedHandles.isEmpty() &&
            rej.destroyedHandles == (if (route == 2 && own) listOf(110L) else emptyList<Long>()))
        checkFrame(rej, nextGpu)
        repeat(2) { rej.attachNativeSession(rej.nativeHandle, takeOwnership = own) }
        checkMode(rej, nextGpu, if (nextGpu) 1 else 0)
        check(rej.attaches.size == 2)
    }

    // Replacing an admitted session switches renderer with native's mode in both directions.
    for (prefer in listOf(false, true)) for (firstGpu in listOf(false, true)) for (own in listOf(false, true)) {
        val swap = ResizeProbe().apply {
            nativeHandle = 0L
            ownsNativeSession = false
            preferGpuInstanced = prefer
            surfaceExists = false
            surfaceAttached = false
            running = false
        }
        swap.surfaceCreated(swap.holder)
        swap.gpu = firstGpu
        swap.attachNativeSession(120L, takeOwnership = own)
        checkMode(swap, firstGpu, if (firstGpu) 1 else 0)
        checkFrame(swap, firstGpu)
        val first = swap.gpuRenderer
        swap.gpu = !firstGpu
        swap.attachNativeSession(121L, takeOwnership = own)
        check(swap.surfaceAttached && swap.running && swap.presentationError == null && swap.gpu == !firstGpu &&
            swap.cpuFramebufferReleases == 0 && swap.initGpuCalls == 1 && first?.retiring != false)
        checkFrame(swap, !firstGpu)
        check(swap.initGpuCalls == 1 && (swap.gpuRenderer != null) == !firstGpu)
    }

    // A view-created session keeps the mode native returned for preferGpuInstanced, including a
    // native CPU fallback, and the first frame runs in that mode.
    for (prefer in listOf(false, true)) for (nativeFallback in listOf(false, true)) {
        val owned = ResizeProbe().apply {
            nativeHandle = 0L
            ownsNativeSession = true
            preferGpuInstanced = prefer
            surfaceExists = false
            surfaceAttached = false
            running = false
            createFallsBackToCpu = nativeFallback
        }
        owned.surfaceCreated(owned.holder)
        val gpu = prefer && !nativeFallback
        check(owned.createdSessions == 1 && owned.lastCreatedGpuMode == prefer)
        checkMode(owned, gpu, if (gpu) 1 else 0)
        checkFrame(owned, gpu)
        owned.surfaceChanged(owned.holder, 0, 48, 32)
        checkMode(owned, gpu, if (gpu) 1 else 0)
        checkFrame(owned, gpu)
    }

    // Native selection on attach and resize is honored for supplied sessions without preferGpuInstanced.
    val attachGpu = ResizeProbe().apply {
        nativeHandle = 0L
        ownsNativeSession = false
        surfaceExists = false
        surfaceAttached = false
        running = false
        attachSelectsGpu = true
    }
    attachGpu.surfaceCreated(attachGpu.holder)
    attachGpu.attachNativeSession(130L)
    checkMode(attachGpu, true, 1)
    checkFrame(attachGpu, true)
    val resizeGpu = ResizeProbe().apply {
        nativeHandle = 0L
        ownsNativeSession = false
        preferGpuInstanced = true
        surfaceExists = false
        surfaceAttached = false
        running = false
    }
    resizeGpu.surfaceCreated(resizeGpu.holder)
    resizeGpu.attachNativeSession(131L)
    checkMode(resizeGpu, false, 0)
    resizeGpu.resizeSelectsGpu = true
    resizeGpu.surfaceChanged(resizeGpu.holder, 0, 48, 32)
    check(resizeGpu.gpu && resizeGpu.initGpuCalls == 0 && resizeGpu.gpuRenderer == null)
    checkFrame(resizeGpu, true) // The next tick creates the presenter native's selection needs.
    check(resizeGpu.initGpuCalls == 1 && resizeGpu.gpuRenderer != null)

    // GPU sessions still fall back to CPU where native permits: a failed presenter init at admission
    // (supplied or view-created) and a presenter that fails later. Rejected CPU fails explicitly.
    for (owned in listOf(false, true)) for (cpuAccepted in listOf(true, false)) {
        val fb = ResizeProbe().apply {
            nativeHandle = 0L
            ownsNativeSession = owned
            preferGpuInstanced = owned
            surfaceExists = false
            surfaceAttached = false
            running = false
            initGpuOk = false
            cpuModeAccepted = cpuAccepted
        }
        if (!owned) fb.gpu = true
        fb.surfaceCreated(fb.holder)
        if (!owned) fb.attachNativeSession(140L)
        check(fb.initGpuCalls == 1 && fb.gpuRenderer == null && fb.cpuFramebufferReleases == 0)
        if (cpuAccepted) {
            check(!fb.gpu && fb.cpuFallbackPending && fb.surfaceAttached && fb.running &&
                fb.presentationError == null)
            checkFrame(fb, false)
            check(!fb.cpuFallbackPending)
        } else {
            check(fb.gpu && !fb.running && fb.presentationError?.contains("CPU fallback was rejected") == true)
        }
    }
    val lateFail = ResizeProbe().apply {
        nativeHandle = 0L
        ownsNativeSession = false
        surfaceExists = false
        surfaceAttached = false
        running = false
    }
    lateFail.gpu = true
    lateFail.surfaceCreated(lateFail.holder)
    lateFail.attachNativeSession(141L)
    checkMode(lateFail, true, 1)
    lateFail.gpuRenderer!!.failed = true
    lateFail.doFrame(1L)
    check(!lateFail.gpu && lateFail.cpuFallbackPending && lateFail.running && lateFail.gpuSubmits == 0 &&
        lateFail.stepModes == listOf(true) && lateFail.cpuFramebufferReleases == 0)
    checkFrame(lateFail, false)

    // Android API < 26 lacks surfaceRedrawNeededAsync: admit CPU for the surface lifetime
    // BEFORE EGL ownership, explicitly reject if CPU is unavailable, and account for native
    // callbacks reselecting GPU without ever creating EGL or mixing producers.
    try {
        Build.VERSION.SDK_INT = 25

        // View-owned session with preferGpuInstanced=true forces CPU from creation before EGL.
        val api25Owned = ResizeProbe().apply {
            nativeHandle = 0L
            ownsNativeSession = true
            preferGpuInstanced = true
            surfaceExists = false
            surfaceAttached = false
            running = false
        }
        api25Owned.surfaceCreated(api25Owned.holder)
        check(api25Owned.surfaceAttached && api25Owned.surfaceCpuOnly &&
            api25Owned.lastCreatedGpuMode == false && !api25Owned.gpu &&
            api25Owned.initGpuCalls == 0 && api25Owned.gpuRenderer == null &&
            api25Owned.running && api25Owned.presentationError == null)
        api25Owned.surfaceDestroyed(api25Owned.holder)
        check(!api25Owned.surfaceCpuOnly && !api25Owned.surfaceAttached && !api25Owned.running)

        // Embedder-owned GPU session switches to CPU at admission BEFORE EGL ownership.
        val api25Embedder = ResizeProbe().apply {
            ownsNativeSession = false
            nativeHandle = 1L
            gpu = true
            surfaceExists = false
            surfaceAttached = false
            running = false
        }
        api25Embedder.surfaceCreated(api25Embedder.holder)
        check(api25Embedder.surfaceAttached && api25Embedder.surfaceCpuOnly && !api25Embedder.gpu &&
            api25Embedder.initGpuCalls == 0 && api25Embedder.gpuRenderer == null &&
            api25Embedder.running && api25Embedder.presentationError == null)

        // Embedder-owned GPU session when CPU mode is rejected fails explicitly before EGL,
        // cannot be bypassed by foreground/requestRedraw, and admits on a smaller valid retry.
        val api25Reject = ResizeProbe().apply {
            ownsNativeSession = false
            nativeHandle = 1L
            gpu = true
            cpuModeAccepted = false
            surfaceExists = false
            surfaceAttached = false
            running = false
        }
        api25Reject.surfaceCreated(api25Reject.holder)
        check(api25Reject.surfaceExists && !api25Reject.surfaceAttached && api25Reject.surfaceCpuOnly &&
            api25Reject.gpu && api25Reject.initGpuCalls == 0 && api25Reject.gpuRenderer == null &&
            api25Reject.detached == 1 && !api25Reject.running && api25Reject.presentationError != null)
        api25Reject.onLifecycle(api25Reject.LIFECYCLE_FOREGROUND)
        api25Reject.requestRedraw()
        check(!api25Reject.running && !api25Reject.surfaceAttached && api25Reject.presentationError != null)
        api25Reject.cpuModeAccepted = true
        api25Reject.surfaceChanged(api25Reject.holder, 0, 48, 32)
        check(api25Reject.surfaceAttached && api25Reject.surfaceCpuOnly && !api25Reject.gpu &&
            api25Reject.initGpuCalls == 0 && api25Reject.gpuRenderer == null &&
            api25Reject.running && api25Reject.presentationError == null && api25Reject.fbWidth == 48)

        // Native callbacks reselecting GPU on API < 26 (attach, resize, lifecycle, session swap).
        val api25Callbacks = ResizeProbe().apply {
            ownsNativeSession = false
            nativeHandle = 1L
            attachSelectsGpu = true
            surfaceExists = false
            surfaceAttached = false
            running = false
        }
        api25Callbacks.surfaceCreated(api25Callbacks.holder)
        check(api25Callbacks.surfaceAttached && api25Callbacks.surfaceCpuOnly && !api25Callbacks.gpu &&
            api25Callbacks.initGpuCalls == 0 && api25Callbacks.gpuRenderer == null && api25Callbacks.running)
        api25Callbacks.resizeSelectsGpu = true
        api25Callbacks.surfaceChanged(api25Callbacks.holder, 0, 64, 48)
        check(!api25Callbacks.gpu && api25Callbacks.initGpuCalls == 0 && api25Callbacks.running &&
            api25Callbacks.presentationError == null && api25Callbacks.fbWidth == 64)
        api25Callbacks.cpuModeAccepted = false
        api25Callbacks.surfaceChanged(api25Callbacks.holder, 0, 80, 60)
        check(api25Callbacks.presentationError != null && !api25Callbacks.running &&
            api25Callbacks.initGpuCalls == 0 && api25Callbacks.fbWidth == 64)
        // requestRedraw cannot clear error while CPU mode is still rejected.
        api25Callbacks.requestRedraw()
        check(api25Callbacks.presentationError != null && !api25Callbacks.running)
        api25Callbacks.cpuModeAccepted = true
        api25Callbacks.requestRedraw()
        check(api25Callbacks.presentationError == null && !api25Callbacks.gpu && api25Callbacks.running)
        api25Callbacks.resizeSelectsGpu = false
        api25Callbacks.lifecycleSelectsGpu = true
        api25Callbacks.onLifecycle(api25Callbacks.LIFECYCLE_BACKGROUND)
        api25Callbacks.onLifecycle(api25Callbacks.LIFECYCLE_FOREGROUND)
        check(!api25Callbacks.gpu && api25Callbacks.running && api25Callbacks.presentationError == null &&
            api25Callbacks.initGpuCalls == 0)
        api25Callbacks.onLifecycle(api25Callbacks.LIFECYCLE_BACKGROUND)
        api25Callbacks.cpuModeAccepted = false
        api25Callbacks.onLifecycle(api25Callbacks.LIFECYCLE_FOREGROUND)
        check(api25Callbacks.presentationError != null && !api25Callbacks.running && api25Callbacks.initGpuCalls == 0)
        // Session replacement with a GPU-mode session enforces CPU or rejects cleanly.
        api25Callbacks.lifecycleSelectsGpu = false
        api25Callbacks.gpu = true
        api25Callbacks.attachNativeSession(2L, takeOwnership = false)
        check(api25Callbacks.presentationError != null && !api25Callbacks.running && api25Callbacks.initGpuCalls == 0)
        api25Callbacks.cpuModeAccepted = true
        api25Callbacks.gpu = true
        api25Callbacks.attachNativeSession(3L, takeOwnership = false)
        check(api25Callbacks.presentationError == null && !api25Callbacks.gpu &&
            api25Callbacks.running && api25Callbacks.initGpuCalls == 0)

        // #114 on API < 26: preferGpuInstanced never selects GPU for any session, supplied GPU sessions
        // still switch to CPU before EGL, and the first frame posts the CPU framebuffer.
        for (prefer in listOf(false, true)) for (externalGpu in listOf(false, true))
        for (surfaceFirst in listOf(false, true)) for (own in listOf(false, true)) {
            val ext25 = ResizeProbe().apply {
                nativeHandle = 0L
                ownsNativeSession = false
                preferGpuInstanced = prefer
                surfaceExists = false
                surfaceAttached = false
                running = false
            }
            ext25.gpu = externalGpu
            if (surfaceFirst) ext25.surfaceCreated(ext25.holder)
            ext25.attachNativeSession(150L, takeOwnership = own)
            if (!surfaceFirst) ext25.surfaceCreated(ext25.holder)
            check(ext25.surfaceCpuOnly && ext25.createdSessions == 0)
            checkMode(ext25, false, 0)
            checkFrame(ext25, false)
            ext25.attachNativeSession(150L, takeOwnership = own)
            ext25.surfaceChanged(ext25.holder, 0, 48, 32)
            checkMode(ext25, false, 0)
            checkFrame(ext25, false)
            check(ext25.attaches.size == 1)
        }
        for (nativeFallback in listOf(false, true)) {
            val owned25 = ResizeProbe().apply {
                nativeHandle = 0L
                ownsNativeSession = true
                preferGpuInstanced = true
                surfaceExists = false
                surfaceAttached = false
                running = false
                createFallsBackToCpu = nativeFallback
            }
            owned25.surfaceCreated(owned25.holder)
            check(owned25.lastCreatedGpuMode == false && owned25.surfaceCpuOnly)
            checkMode(owned25, false, 0)
            checkFrame(owned25, false)
        }

        // API < 26 doFrame: native on_frame reselecting GPU never creates EGL.
        val api25FrameOnce = FrameProbe().apply {
            surfaceCpuOnly = true
            gpuOnFirstFrame = true
        }
        api25FrameOnce.doFrame(1L)
        check(api25FrameOnce.running && api25FrameOnce.cpuFallbackPending && !api25FrameOnce.gpu &&
            api25FrameOnce.created == 0 && api25FrameOnce.gpuRenderer == null && api25FrameOnce.posts == 0)
        api25FrameOnce.doFrame(2L)
        check(api25FrameOnce.running && !api25FrameOnce.cpuFallbackPending && !api25FrameOnce.gpu &&
            api25FrameOnce.created == 0 && api25FrameOnce.gpuRenderer == null && api25FrameOnce.posts == 1 &&
            api25FrameOnce.presentationError == null)

        val api25FrameInsist = FrameProbe().apply {
            surfaceCpuOnly = true
            gpuOnEveryFrame = true
        }
        var api25InsistDone = 0
        api25FrameInsist.redrawCompletions.request(Runnable { api25InsistDone++ })
        api25FrameInsist.doFrame(1L)
        check(api25FrameInsist.running && api25FrameInsist.cpuFallbackPending &&
            api25FrameInsist.created == 0 && api25InsistDone == 0)
        api25FrameInsist.doFrame(2L)
        check(!api25FrameInsist.running && api25FrameInsist.presentationError != null &&
            api25FrameInsist.created == 0 && api25FrameInsist.gpuRenderer == null &&
            api25FrameInsist.posts == 0 && api25InsistDone == 0)

        val api25FrameRejectCpu = FrameProbe().apply {
            surfaceCpuOnly = true
            gpuOnFirstFrame = true
            acceptCpuMode = false
        }
        var api25RejectDone = 0
        api25FrameRejectCpu.redrawCompletions.request(Runnable { api25RejectDone++ })
        api25FrameRejectCpu.doFrame(1L)
        check(!api25FrameRejectCpu.running && api25FrameRejectCpu.presentationError != null &&
            api25FrameRejectCpu.created == 0 && api25FrameRejectCpu.gpuRenderer == null &&
            api25FrameRejectCpu.posts == 0 && api25RejectDone == 0)

        // API < 26 synchronous surfaceRedrawNeeded: native on_frame reselecting GPU switches
        // back to CPU and posts synchronously (or rejects cleanly if GPU is insisted / CPU rejected).
        val api25LegacyOnce = LegacyProbe().apply {
            surfaceCpuOnly = true
            modeOnFirstStep = true
        }
        var api25LegacyOnceDone = 0
        api25LegacyOnce.redrawCompletions.request(Runnable { api25LegacyOnceDone++ })
        api25LegacyOnce.surfaceRedrawNeeded(api25LegacyOnce.holder)
        check(!api25LegacyOnce.gpu && api25LegacyOnce.posts == 1 && api25LegacyOnce.gpuPosts == 0 &&
            api25LegacyOnce.created == 0 && api25LegacyOnce.gpuRenderer == null &&
            api25LegacyOnce.presentationError == null && api25LegacyOnce.legacyRedrawError == null &&
            !api25LegacyOnce.redrawPending && api25LegacyOnce.steps == 2 && api25LegacyOnceDone == 1)

        val api25LegacyInsist = LegacyProbe().apply {
            surfaceCpuOnly = true
            modeOnEveryStep = true
        }
        var api25LegacyInsistDone = 0
        api25LegacyInsist.redrawCompletions.request(Runnable { api25LegacyInsistDone++ })
        api25LegacyInsist.surfaceRedrawNeeded(api25LegacyInsist.holder)
        check(api25LegacyInsist.posts == 0 && api25LegacyInsist.gpuPosts == 0 &&
            api25LegacyInsist.created == 0 && api25LegacyInsist.gpuRenderer == null &&
            !api25LegacyInsist.running && api25LegacyInsist.error?.contains("selected GPU again") == true &&
            api25LegacyInsistDone == 0)

        val api25LegacyRejectCpu = LegacyProbe().apply {
            surfaceCpuOnly = true
            modeOnFirstStep = true
            acceptCpuMode = false
        }
        var api25LegacyRejectDone = 0
        api25LegacyRejectCpu.redrawCompletions.request(Runnable { api25LegacyRejectDone++ })
        api25LegacyRejectCpu.surfaceRedrawNeeded(api25LegacyRejectCpu.holder)
        check(api25LegacyRejectCpu.posts == 0 && api25LegacyRejectCpu.gpuPosts == 0 &&
            api25LegacyRejectCpu.created == 0 && api25LegacyRejectCpu.gpuRenderer == null &&
            !api25LegacyRejectCpu.running && api25LegacyRejectCpu.presentationError != null &&
            api25LegacyRejectDone == 0)

        // API 25 synchronous Callback2: recoverable lockCanvas() == null for 2.1s keeps
        // retrying synchronously with backoff while session/surface remain valid, does NOT
        // return on a 2s timeout, and returns only once the frame is actually posted.
        // Time is virtual and advances only through the retry sleeps.
        val api25NullClock = ManualClock()
        val api25NullCanvas = LegacyProbe().apply {
            surfaceCpuOnly = true
            clock = api25NullClock
        }
        val api25NullStart = api25NullClock.now
        api25NullCanvas.copyReadyAt = api25NullStart + TimeUnit.MILLISECONDS.toNanos(2100)
        var api25NullAttempts = 0
        var api25NullAttemptsPast2s = 0
        var api25NullDone = 0
        api25NullCanvas.onPresentAttempt = {
            api25NullAttempts++
            if (api25NullClock.now < api25NullCanvas.copyReadyAt) {
                // Every attempt during the outage still has nothing posted and nothing failed.
                check(api25NullCanvas.posts == 0 && api25NullDone == 0 && api25NullCanvas.running &&
                    api25NullCanvas.presentationError == null && api25NullCanvas.legacyRedrawError == null)
                if (api25NullClock.now - api25NullStart >= TimeUnit.SECONDS.toNanos(2)) api25NullAttemptsPast2s++
            }
        }
        api25NullCanvas.redrawCompletions.request(Runnable {
            check(api25NullCanvas.posts == 1)
            api25NullDone++
        })
        api25NullCanvas.surfaceRedrawNeeded(api25NullCanvas.holder)
        val api25NullElapsed = api25NullClock.now - api25NullStart
        // Posted on the first retry after recovery, within one capped (16ms) backoff interval.
        check(api25NullAttemptsPast2s > 0 &&
            api25NullElapsed >= TimeUnit.MILLISECONDS.toNanos(2100) &&
            api25NullElapsed < TimeUnit.MILLISECONDS.toNanos(2100 + 16) &&
            api25NullCanvas.posts == 1 && api25NullDone == 1 &&
            api25NullCanvas.presentationError == null && api25NullCanvas.legacyRedrawError == null &&
            api25NullCanvas.running && !api25NullCanvas.redrawPending &&
            !api25NullCanvas.gpu && api25NullCanvas.created == 0 && api25NullCanvas.gpuRenderer == null &&
            api25NullAttempts in 2..500)

        // API 25 synchronous Callback2: recovery within the final capped (16ms) backoff interval
        // before the 3s budget still posts before returning, without a budget failure.
        val api25EdgeClock = ManualClock()
        val api25Edge = LegacyProbe().apply {
            surfaceCpuOnly = true
            clock = api25EdgeClock
        }
        val api25EdgeStart = api25EdgeClock.now
        api25Edge.copyReadyAt = api25EdgeStart + TimeUnit.MILLISECONDS.toNanos(3000 - 16)
        var api25EdgeDone = 0
        api25Edge.redrawCompletions.request(Runnable { api25EdgeDone++ })
        api25Edge.surfaceRedrawNeeded(api25Edge.holder)
        val api25EdgeElapsed = api25EdgeClock.now - api25EdgeStart
        check(api25EdgeElapsed >= TimeUnit.MILLISECONDS.toNanos(3000 - 16) &&
            api25EdgeElapsed < TimeUnit.SECONDS.toNanos(3) &&
            api25Edge.posts == 1 && api25EdgeDone == 1 && !api25Edge.redrawPending &&
            api25Edge.running && api25Edge.presentationError == null && api25Edge.legacyRedrawError == null)

        // API 25 synchronous Callback2: lockCanvas() == null for 3.1s on a still-valid surface.
        // The 3s budget expires without failing presentation: legacyRedrawError is recorded,
        // damage and the waiter are kept, exactly one frame callback is scheduled, and that
        // callback recovers automatically without requestRedraw once the canvas returns.
        val api25RecoverClock = ManualClock()
        val api25Recover = LegacyProbe().apply {
            surfaceCpuOnly = true
            clock = api25RecoverClock
        }
        var api25RecoverDone = 0
        api25Recover.redrawCompletions.request(Runnable {
            check(api25Recover.posts == 1) // Only a real post may complete it.
            api25RecoverDone++
        })
        val api25RecoverStart = api25RecoverClock.now
        api25Recover.copyReadyAt = api25RecoverStart + TimeUnit.MILLISECONDS.toNanos(3100)
        val api25RecoverCbBefore = Choreographer.callbacks
        api25Recover.surfaceRedrawNeeded(api25Recover.holder)
        val api25RecoverReturned = api25RecoverClock.now - api25RecoverStart
        check(api25RecoverReturned >= TimeUnit.SECONDS.toNanos(3) &&
            api25RecoverReturned < TimeUnit.MILLISECONDS.toNanos(3000 + 16) &&
            api25RecoverClock.now < api25Recover.copyReadyAt &&
            api25Recover.posts == 0 && api25RecoverDone == 0 && api25Recover.redrawPending &&
            api25Recover.running && api25Recover.presentationError == null &&
            api25Recover.legacyRedrawError?.contains("3s UI safety budget") == true &&
            api25Recover.redrawCompletions.hasPending() &&
            Choreographer.callbacks == api25RecoverCbBefore + 1)
        api25Recover.stepProducesDamage = false
        // Still inside the outage: the scheduled callback retries and stays alive.
        api25Recover.doFrame(1L)
        check(api25Recover.posts == 0 && api25RecoverDone == 0 && api25Recover.redrawPending &&
            api25Recover.running && api25Recover.presentationError == null &&
            api25Recover.legacyRedrawError != null && Choreographer.callbacks == api25RecoverCbBefore + 2)
        // Past 3.1s of virtual time the next callback posts, clears the error and acknowledges.
        api25RecoverClock.now = api25Recover.copyReadyAt
        api25Recover.doFrame(2L)
        check(api25Recover.posts == 1 && api25RecoverDone == 1 && !api25Recover.redrawPending &&
            api25Recover.running && api25Recover.presentationError == null &&
            api25Recover.legacyRedrawError == null && !api25Recover.redrawCompletions.hasPending() &&
            Choreographer.callbacks == api25RecoverCbBefore + 3)
        api25Recover.doFrame(3L)
        check(api25Recover.posts == 1 && api25RecoverDone == 1 && api25Recover.running)

        // API 25 synchronous Callback2: lockCanvas() == null for 6s on a still-valid surface
        // cannot hold the UI thread indefinitely. Retrying stops at the absolute 3s budget with
        // a nonfatal legacyRedrawError, no post, pending damage and an uncompleted waiter. The
        // single scheduled frame callback keeps retrying through the outage without
        // requestRedraw and completes the waiter on a real post.
        val api25StuckClock = ManualClock()
        val api25Stuck = LegacyProbe().apply {
            surfaceCpuOnly = true
            clock = api25StuckClock
        }
        var api25StuckDone = 0
        var api25StuckAttempts = 0
        var api25StuckLastAttempt = 0L
        api25Stuck.onPresentAttempt = {
            api25StuckAttempts++
            api25StuckLastAttempt = api25StuckClock.now
        }
        api25Stuck.redrawCompletions.request(Runnable {
            check(api25Stuck.posts == 1) // Only a real post may complete it.
            api25StuckDone++
        })
        val api25StuckStart = api25StuckClock.now
        api25Stuck.copyReadyAt = api25StuckStart + TimeUnit.SECONDS.toNanos(6)
        val api25StuckCbBefore = Choreographer.callbacks
        api25Stuck.surfaceRedrawNeeded(api25Stuck.holder)
        val api25StuckReturned = api25StuckClock.now - api25StuckStart
        // Retried right up to the budget, then returned at it rather than at a 2s timeout.
        check(api25StuckReturned >= TimeUnit.SECONDS.toNanos(3) &&
            api25StuckReturned < TimeUnit.MILLISECONDS.toNanos(3000 + 16) &&
            api25StuckLastAttempt - api25StuckStart >= TimeUnit.MILLISECONDS.toNanos(3000 - 16) &&
            api25StuckLastAttempt - api25StuckStart < TimeUnit.SECONDS.toNanos(3) &&
            api25StuckClock.now < api25Stuck.copyReadyAt && api25Stuck.holder.surface.isValid &&
            api25Stuck.posts == 0 && api25StuckDone == 0 && api25Stuck.redrawPending &&
            api25Stuck.running && api25Stuck.presentationError == null &&
            api25Stuck.legacyRedrawError?.contains("3s UI safety budget") == true &&
            api25Stuck.redrawCompletions.hasPending() &&
            Choreographer.callbacks == api25StuckCbBefore + 1 &&
            !api25Stuck.gpu && api25Stuck.created == 0 && api25StuckAttempts in 2..500)
        api25Stuck.stepProducesDamage = false
        api25Stuck.doFrame(1L)
        check(api25Stuck.posts == 0 && api25StuckDone == 0 && api25Stuck.redrawPending &&
            api25Stuck.running && api25Stuck.presentationError == null &&
            api25Stuck.legacyRedrawError != null)
        // Just before the outage expires the canvas is still unavailable.
        api25StuckClock.now = api25Stuck.copyReadyAt - 1L
        api25Stuck.doFrame(2L)
        check(api25Stuck.posts == 0 && api25StuckDone == 0 && api25Stuck.redrawPending &&
            api25Stuck.running && api25Stuck.presentationError == null &&
            api25Stuck.legacyRedrawError != null)
        api25StuckClock.now = api25Stuck.copyReadyAt
        api25Stuck.doFrame(3L)
        check(api25Stuck.posts == 1 && api25StuckDone == 1 && !api25Stuck.redrawPending &&
            api25Stuck.running && api25Stuck.presentationError == null &&
            api25Stuck.legacyRedrawError == null)

        // API 25 synchronous Callback2: interruption during null-canvas retry exits promptly.
        val api25Interrupted = LegacyProbe().apply {
            surfaceCpuOnly = true
            copy = false
        }
        val api25IntEntered = CountDownLatch(1)
        val api25IntFinished = CountDownLatch(1)
        val api25IntDone = AtomicInteger(0)
        val api25IntFlagPreserved = AtomicInteger(0)
        var api25IntFailure: Throwable? = null
        api25Interrupted.onPresentAttempt = { api25IntEntered.countDown() }
        api25Interrupted.redrawCompletions.request(Runnable { api25IntDone.incrementAndGet() })
        val api25IntThread = Thread {
            try {
                api25Interrupted.surfaceRedrawNeeded(api25Interrupted.holder)
                if (Thread.interrupted()) api25IntFlagPreserved.set(1)
            } catch (t: Throwable) {
                api25IntFailure = t
            } finally {
                api25IntFinished.countDown()
            }
        }
        api25IntThread.start()
        try {
            check(api25IntEntered.await(1, TimeUnit.SECONDS))
            Thread.sleep(25)
            val intStart = System.nanoTime()
            api25IntThread.interrupt()
            check(api25IntFinished.await(1, TimeUnit.SECONDS))
            check(System.nanoTime() - intStart < TimeUnit.MILLISECONDS.toNanos(500))
        } finally {
            if (api25IntFinished.count > 0L) api25IntThread.interrupt()
            api25IntThread.join(1000)
        }
        check(api25IntFailure == null && api25IntFlagPreserved.get() == 1 &&
            api25Interrupted.posts == 0 && !api25Interrupted.running &&
            api25Interrupted.error?.contains("interrupted") == true &&
            api25Interrupted.presentationError?.contains("interrupted") == true &&
            api25IntDone.get() == 0)

        // API 25 synchronous Callback2: surface invalidation during null-canvas retry exits promptly.
        val api25Invalidated = LegacyProbe().apply {
            surfaceCpuOnly = true
            copy = false
        }
        val api25InvEntered = CountDownLatch(1)
        val api25InvFinished = CountDownLatch(1)
        val api25InvDone = AtomicInteger(0)
        var api25InvFailure: Throwable? = null
        api25Invalidated.onPresentAttempt = { api25InvEntered.countDown() }
        api25Invalidated.redrawCompletions.request(Runnable { api25InvDone.incrementAndGet() })
        val api25InvThread = Thread {
            try {
                api25Invalidated.surfaceRedrawNeeded(api25Invalidated.holder)
            } catch (t: Throwable) {
                api25InvFailure = t
            } finally {
                api25InvFinished.countDown()
            }
        }
        api25InvThread.start()
        try {
            check(api25InvEntered.await(1, TimeUnit.SECONDS))
            Thread.sleep(25)
            val invStart = System.nanoTime()
            api25Invalidated.holder.surface.isValid = false
            check(api25InvFinished.await(1, TimeUnit.SECONDS))
            check(System.nanoTime() - invStart < TimeUnit.MILLISECONDS.toNanos(500))
        } finally {
            api25Invalidated.holder.surface.isValid = false
            if (api25InvFinished.count > 0L) api25InvThread.interrupt()
            api25InvThread.join(1000)
        }
        check(api25InvFailure == null && api25Invalidated.posts == 0 && !api25Invalidated.running &&
            api25Invalidated.presentationError?.contains("invalid") == true &&
            api25InvDone.get() == 0)

        // API 25 synchronous Callback2: native copy failure fails terminally on first attempt (no endless retry).
        val api25CopyFail = LegacyProbe().apply {
            surfaceCpuOnly = true
            copyResult = BurinCpuPresentResult.NATIVE_COPY_FAILED
        }
        var api25CopyFailAttempts = 0
        var api25CopyFailDone = 0
        api25CopyFail.onPresentAttempt = { api25CopyFailAttempts++ }
        api25CopyFail.redrawCompletions.request(Runnable { api25CopyFailDone++ })
        val copyFailStart = System.nanoTime()
        api25CopyFail.surfaceRedrawNeeded(api25CopyFail.holder)
        check(System.nanoTime() - copyFailStart < TimeUnit.MILLISECONDS.toNanos(500) &&
            api25CopyFailAttempts == 1 && api25CopyFail.posts == 0 && !api25CopyFail.running &&
            api25CopyFail.presentationError?.contains("copy") == true && api25CopyFailDone == 0)

        // API 25 synchronous Callback2: terminal surface lock/post error fails immediately without retry.
        val api25SurfErr = LegacyProbe().apply {
            surfaceCpuOnly = true
            copyResult = BurinCpuPresentResult.SURFACE_ERROR
        }
        var api25SurfErrAttempts = 0
        var api25SurfErrDone = 0
        api25SurfErr.onPresentAttempt = { api25SurfErrAttempts++ }
        api25SurfErr.redrawCompletions.request(Runnable { api25SurfErrDone++ })
        val surfErrStart = System.nanoTime()
        api25SurfErr.surfaceRedrawNeeded(api25SurfErr.holder)
        check(System.nanoTime() - surfErrStart < TimeUnit.MILLISECONDS.toNanos(500) &&
            api25SurfErrAttempts == 1 && api25SurfErr.posts == 0 && !api25SurfErr.running &&
            api25SurfErr.presentationError != null && api25SurfErrDone == 0)
    } finally {
        Build.VERSION.SDK_INT = 26
    }

    val q = BurinRedrawCompletions()
    check(q.snapshot() == null) // Idle frames allocate no completion ticket.
    val delivered = ArrayList<Int>()
    q.request(Runnable { delivered.add(1) })
    val first = q.snapshot()
    q.request(Runnable { delivered.add(2) })
    q.presented(first)
    check(delivered == listOf(1)) // New request needs a newer frame.
    q.presented(first)
    check(delivered == listOf(1))
    q.request(Runnable { q.request(Runnable { delivered.add(4) }); delivered.add(3) })
    q.presented(q.snapshot())
    check(delivered == listOf(1, 2, 3))
    q.presented(q.snapshot())
    check(delivered == listOf(1, 2, 3, 4))
    q.request(Runnable { delivered.add(5) })
    val stale = q.snapshot()
    q.cancel()
    q.request(Runnable { delivered.add(6) })
    q.presented(stale)
    check(delivered == listOf(1, 2, 3, 4, 5))
    q.presented(q.snapshot())
    check(delivered.last() == 6)

    // Session replacement invalidates old swaps without completing surface waiters.
    q.request(Runnable { delivered.add(7) })
    val oldSession = q.snapshot()
    q.invalidate()
    q.presented(oldSession)
    check(delivered.last() == 6)
    q.presented(q.snapshot())
    check(delivered.last() == 7)

    val failedInit = BurinGpuPresenter(Surface(), "fail", "fs")
    try {
        check(failedInit.awaitAdmission(1000) == BurinGles3Renderer.Admission.FAILED)
    } finally {
        failedInit.release()
    }
    val fastSurface = Surface()
    fastSurface.delayMs = 1
    fastSurface.release.countDown()
    val fast = BurinGpuPresenter(fastSurface, "vs", "fs")
    try {
        check(fast.awaitIdle(1000))
        repeat(1000) {
            check(fast.submitAndWait(1,1,1f,1f,ByteBuffer.allocateDirect(128),1,null,IntArray(3),1000))
        }
    } finally {
        fast.release()
    }

    val delayedSurface = Surface()
    val delayed = BurinGpuPresenter(delayedSurface, "vs", "fs")
    try {
        check(delayed.awaitIdle(1000))
        val release = Thread {
            check(delayedSurface.entered.await(1, TimeUnit.SECONDS))
            Thread.sleep(150)
            delayedSurface.release.countDown()
        }
        release.start()
        val started = System.nanoTime()
        val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(2)
        check(delayed.submitAndWait(1,1,1f,1f,ByteBuffer.allocateDirect(128),1,null,IntArray(3),50) { System.nanoTime() < deadline })
        check(delayedSurface.draws.get() == 1)
        check(System.nanoTime() - started >= TimeUnit.MILLISECONDS.toNanos(140))
        release.join()
    } finally {
        delayedSurface.release.countDown()
        delayed.release()
    }
    val stalledSurface = Surface()
    val stalled = BurinGpuPresenter(stalledSurface, "vs", "fs")
    try {
        check(stalled.awaitIdle(1000))
        val deadline = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(150)
        check(!stalled.submitAndWait(1,1,1f,1f,ByteBuffer.allocateDirect(128),1,null,IntArray(3),20) { System.nanoTime() < deadline })
        check(stalledSurface.draws.get() == 1)
        check(!stalled.awaitIdle(20))
        check(!stalled.retireWithin(20)) // CPU must not acquire the same surface yet.
    } finally {
        stalledSurface.release.countDown()
        stalled.release()
    }
    // The stall hand-off runs once, on the worker after the blocked job, or at once when that job
    // has already ended. Later frames post nothing.
    val unstallSurface = Surface()
    val unstall = BurinGpuPresenter(unstallSurface, "vs", "fs")
    try {
        check(unstall.awaitIdle(1000))
        val notices = AtomicInteger()
        val noticed = CountDownLatch(1)
        unstall.submit(1, 1, 1f, 1f, ByteBuffer.allocateDirect(128), 1, null, IntArray(3))
        check(unstallSurface.entered.await(1, TimeUnit.SECONDS))
        unstall.onUnstalled { notices.incrementAndGet(); noticed.countDown() }
        check(notices.get() == 0 && unstall.state == BurinGles3Renderer.Admission.BUSY)
        unstallSurface.release.countDown()
        check(noticed.await(1, TimeUnit.SECONDS) && unstall.awaitIdle(1000))
        check(notices.get() == 1 && unstall.completedPresents == 1L)
        unstall.submit(1, 1, 1f, 1f, ByteBuffer.allocateDirect(128), 1, null, IntArray(3))
        check(unstall.awaitIdle(1000) && unstall.completedPresents == 2L && notices.get() == 1)
        unstall.onUnstalled { notices.incrementAndGet() }
        check(notices.get() == 2)
        unstall.submit(1, 1, 1f, 1f, ByteBuffer.allocateDirect(128), 1, null, IntArray(3))
        check(unstall.awaitIdle(1000) && unstall.completedPresents == 3L && notices.get() == 2)
    } finally {
        unstallSurface.release.countDown()
        unstall.release()
    }

    val surface = Surface()
    val p = BurinGpuPresenter(surface, "vs", "fs")
    val calls = AtomicInteger()
    fun submit() = p.submit(1, 1, 1f, 1f, ByteBuffer.allocateDirect(128), 1, null, IntArray(3)) {
        calls.incrementAndGet()
    }
    try {
    ready(p)
    check(p.completedPresents == 0L)
    surface.skip = true
    submit(); ready(p)
    check(calls.get() == 0 && p.needsAttention && p.completedPresents == 0L)
    surface.skip = false
    submit()
    check(surface.entered.await(1, TimeUnit.SECONDS))
    check(calls.get() == 0 && p.completedPresents == 0L)
    val start = System.nanoTime()
    check(!p.retire())
    check(System.nanoTime() - start < TimeUnit.SECONDS.toNanos(1))
    // Note: watchdogs do not bound native driver teardown; release() waits until the
    // existing swap exits so the Surface is never accessed after surfaceDestroyed returns.
    surface.release.countDown()
    p.release()
    check(calls.get() == 1 && p.completedPresents == 1L)
    } finally {
        surface.release.countDown()
        p.release()
    }

    // A real presenter swap held >2500ms by a latch still reports success after retirement
    // (as the GPU watchdog requests), and only then reports retirement, exactly once. Nothing is
    // reported before the swap ends; the view relies on this order to resume presentation.
    val slowSurface = Surface()
    val slow = BurinGpuPresenter(slowSurface, "vs", "fs")
    val slowEvents = LinkedBlockingQueue<String>()
    slow.retired = { slowEvents.put("retired") }
    try {
        ready(slow)
        val slowStarted = System.nanoTime()
        slow.submit(1, 1, 1f, 1f, ByteBuffer.allocateDirect(128), 1, null, IntArray(3)) {
            slowEvents.put("presented")
        }
        check(slowSurface.entered.await(1, TimeUnit.SECONDS))
        Thread.sleep(2000)
        check(!slow.retire()) // Watchdog retirement cannot cancel the in-flight swap.
        Thread.sleep(600)
        check(slowEvents.isEmpty() && slow.completedPresents == 0L && !slow.retire())
        slowSurface.release.countDown()
        check(slowEvents.poll(1, TimeUnit.SECONDS) == "presented")
        check(slowEvents.poll(1, TimeUnit.SECONDS) == "retired")
        check(slow.retire() && System.nanoTime() - slowStarted >= TimeUnit.MILLISECONDS.toNanos(2500) &&
            slow.completedPresents == 1L && slowEvents.isEmpty())
    } finally {
        slowSurface.release.countDown()
        slow.release()
    }
    check(slowEvents.isEmpty())

    val failed = Surface()
    failed.fail = true
    failed.release.countDown()
    val bad = BurinGpuPresenter(failed, "vs", "fs")
    val badRetired = AtomicInteger()
    bad.retired = { badRetired.incrementAndGet() }
    try {
    ready(bad)
    bad.submit(1, 1, 1f, 1f, ByteBuffer.allocateDirect(128), 1, null, IntArray(3)) {
        calls.incrementAndGet()
    }
    ready(bad)
    check(bad.state == BurinGles3Renderer.Admission.FAILED && calls.get() == 1 && bad.completedPresents == 0L)
    } finally {
        bad.release()
    }
    check(badRetired.get() == 1) // A failed swap presents nothing; its presenter still retires once.

    // A failed image upload keeps the presenter's key, draws nothing and acknowledges nothing.
    // A fence retry uploads nothing either, so the view copies the same snapshot again.
    val imagePixels = ByteBuffer.allocateDirect(16)
    val imagePresented = AtomicInteger()
    val imageSurface = Surface()
    imageSurface.release.countDown()
    val imaged = BurinGpuPresenter(imageSurface, "vs", "fs")
    try {
        ready(imaged)
        check(imaged.uploadedImageBinding == 0 && imaged.uploadedImageGen == 0)
        imageSurface.skip = true
        imaged.submit(1, 1, 1f, 1f, ByteBuffer.allocateDirect(128), 1, null, IntArray(3),
            BurinImageAtlasUpdate(imagePixels, 2, 2, 7, 3)) { imagePresented.incrementAndGet() }
        ready(imaged)
        check(imaged.needsAttention && imageSurface.imageUploads.get() == 0 && imaged.uploadedImageGen == 0)
        imageSurface.skip = false
        imageSurface.imageFail = true
        imaged.submit(1, 1, 1f, 1f, ByteBuffer.allocateDirect(128), 1, null, IntArray(3),
            BurinImageAtlasUpdate(imagePixels, 2, 2, 7, 3)) { imagePresented.incrementAndGet() }
        ready(imaged)
        check(imaged.state == BurinGles3Renderer.Admission.FAILED && imageSurface.imageUploads.get() == 1)
        check(imaged.uploadedImageBinding == 0 && imaged.uploadedImageGen == 0)
        check(imagePresented.get() == 0 && imaged.completedPresents == 0L && imageSurface.draws.get() == 0)
    } finally {
        imaged.release()
    }
    // A replacement presenter starts at (0, 0), re-uploads, and records the key with its swap.
    val freshSurface = Surface()
    freshSurface.release.countDown()
    val fresh = BurinGpuPresenter(freshSurface, "vs", "fs")
    try {
        ready(fresh)
        check(fresh.uploadedImageBinding == 0 && fresh.uploadedImageGen == 0)
        fresh.submit(1, 1, 1f, 1f, ByteBuffer.allocateDirect(128), 1, null, IntArray(3),
            BurinImageAtlasUpdate(imagePixels, 2, 2, 7, 3)) { imagePresented.incrementAndGet() }
        ready(fresh)
        check(fresh.uploadedImageBinding == 3 && fresh.uploadedImageGen == 7)
        check(imagePresented.get() == 1 && fresh.completedPresents == 1L)
        // Unchanged frames carry no snapshot and upload nothing.
        fresh.submit(1, 1, 1f, 1f, ByteBuffer.allocateDirect(128), 1, null, IntArray(3)) {
            imagePresented.incrementAndGet()
        }
        ready(fresh)
        check(freshSurface.imageUploads.get() == 1 && imagePresented.get() == 2 && fresh.uploadedImageGen == 7)
    } finally {
        fresh.release()
    }

    // A binding requested before the view owns a session applies once to the session it creates;
    // attaching an embedder session drops it instead.
    val pendingImage = ResizeProbe().apply {
        nativeHandle = 0L
        pendingImageAtlas = 77L
    }
    check(pendingImage.ensureNativeSession(96, 64, 1f) == 10L)
    check(pendingImage.imageBindings == listOf(10L to 77L) && pendingImage.pendingImageAtlas == 0L)
    check(pendingImage.ensureNativeSession(96, 64, 1f) == 10L && pendingImage.imageBindings.size == 1)
    val droppedImage = ResizeProbe().apply {
        nativeHandle = 0L
        pendingImageAtlas = 77L
    }
    droppedImage.attachNativeSession(5L, takeOwnership = false)
    check(droppedImage.nativeHandle == 5L && droppedImage.pendingImageAtlas == 0L && droppedImage.imageBindings.isEmpty())

    // The production stale back buffer decision drawFrame makes before each frame. The query
    // stands in for eglQuerySurface and reports the size of the buffer EGL will hand out.
    class EglSize : BurinBufferCycle.SizeQuery {
        var w = 96
        var h = 64
        var fail = false
        var queries = 0
        override fun query(out: IntArray): Boolean {
            queries += 1
            if (fail) return false
            out[0] = w; out[1] = h
            return true
        }
    }
    val eglSize = EglSize()
    val cycle = BurinBufferCycle()
    // Steady size: one query for the target, none on later frames, never an extra swap.
    check(!cycle.stale(96, 64, eglSize) && eglSize.queries == 1)
    repeat(100) { check(!cycle.stale(96, 64, eglSize)) }
    check(eglSize.queries == 1)
    // A failed query decides nothing: no extra swap, and the next frame queries again.
    eglSize.fail = true
    check(!cycle.stale(48, 32, eglSize) && !cycle.stale(48, 32, eglSize) && eglSize.queries == 3)
    eglSize.fail = false
    eglSize.w = 48; eglSize.h = 32
    check(!cycle.stale(48, 32, eglSize) && eglSize.queries == 4)
    check(!cycle.stale(48, 32, eglSize) && eglSize.queries == 4)
    // A transient stale buffer cycles exactly once, then the target is settled.
    eglSize.w = 48; eglSize.h = 32
    check(cycle.stale(200, 100, eglSize) && cycle.bufferHeight == 32 && eglSize.queries == 5)
    eglSize.w = 200; eglSize.h = 100
    repeat(10) { check(!cycle.stale(200, 100, eglSize)) }
    check(eglSize.queries == 5)
    // A stale, B correctly sized, A stale again: the second A also cycles. A is 64x96, B 96x64.
    val aba = BurinBufferCycle()
    eglSize.w = 96; eglSize.h = 64 // A arrives while EGL still hands out B-sized buffers.
    val abaCallsBefore = eglSize.queries
    check(aba.stale(64, 96, eglSize) && aba.bufferHeight == 64)
    eglSize.w = 64; eglSize.h = 96 // The extra swap dequeued an A buffer.
    check(!aba.stale(64, 96, eglSize))
    eglSize.w = 96; eglSize.h = 64 // B arrives once its buffer is already B-sized.
    check(!aba.stale(96, 64, eglSize) && !aba.stale(96, 64, eglSize))
    check(aba.stale(64, 96, eglSize) && aba.bufferHeight == 64) // A arrives stale again.
    eglSize.w = 64; eglSize.h = 96
    check(!aba.stale(64, 96, eglSize))
    check(eglSize.queries == abaCallsBefore + 3)
    // A failed query at B must not hide a subsequent stale A.
    eglSize.fail = true
    check(!aba.stale(96, 64, eglSize))
    eglSize.fail = false
    eglSize.w = 96; eglSize.h = 64
    check(aba.stale(64, 96, eglSize))
    // A new EGL surface re-checks the same target.
    val callsBeforeReset = eglSize.queries
    aba.reset()
    eglSize.w = 96; eglSize.h = 64
    check(aba.stale(64, 96, eglSize) && eglSize.queries == callsBeforeReset + 1)
    // Neither settled frames nor target changes allocate.
    val threads = java.lang.management.ManagementFactory.getThreadMXBean() as com.sun.management.ThreadMXBean
    val noAlloc = BurinBufferCycle()
    repeat(20_000) { noAlloc.stale(if (it % 3 == 0) 96 else 64, 64, eglSize) }
    val allocatedBefore = threads.getThreadAllocatedBytes(Thread.currentThread().id)
    repeat(20_000) { noAlloc.stale(if (it % 3 == 0) 96 else 64, 64, eglSize) }
    check(threads.getThreadAllocatedBytes(Thread.currentThread().id) - allocatedBefore < 1024)
    // An embedder session outlives the view's use of it, so an atlas the view bound is unbound
    // before the session is replaced or the view is destroyed, ahead of any surface detach.
    val replacedBinding = ResizeProbe().apply { nativeHandle = 0L; surfaceAttached = false }
    replacedBinding.attachNativeSession(5L, takeOwnership = false)
    check(replacedBinding.setImageAtlas(77L) == 0)
    replacedBinding.imageSessions.bind(5L, 81L)
    replacedBinding.destroy()
    check(replacedBinding.imageSessions.bound(5L).first == 81L)
    // The embedder rebinding the view's own handle is not the view's bind either.
    val ownerRebind = ResizeProbe().apply { nativeHandle = 0L; surfaceAttached = false }
    ownerRebind.attachNativeSession(5L, takeOwnership = false)
    check(ownerRebind.setImageAtlas(77L) == 0)
    val ownerSerial = ownerRebind.imageSessions.bind(5L, 77L)
    ownerRebind.destroy()
    check(ownerRebind.imageSessions.bound(5L) == (77L to ownerSerial))
    // An unbind and rebind of the same handle, or a replacement and return, by the embedder too.
    val ownerCycle = ResizeProbe().apply { nativeHandle = 0L; surfaceAttached = false }
    ownerCycle.attachNativeSession(5L, takeOwnership = false)
    check(ownerCycle.setImageAtlas(77L) == 0)
    ownerCycle.imageSessions.bind(5L, 0L)
    ownerCycle.imageSessions.bind(5L, 77L)
    ownerCycle.imageSessions.bind(5L, 81L)
    val cycleSerial = ownerCycle.imageSessions.bind(5L, 77L)
    ownerCycle.attachNativeSession(6L, takeOwnership = false)
    check(ownerCycle.imageSessions.bound(5L) == (77L to cycleSerial))

    // Two borrowed views on one session bind the same handle in turn. Each holds the serial of
    // its own bind, so the first view's late release never clears the second view's bind.
    val sharedImages = ImageSessions()
    val firstView = ResizeProbe().apply { nativeHandle = 0L; ownsNativeSession = false; surfaceAttached = false; imageSessions = sharedImages }
    val secondView = ResizeProbe().apply { nativeHandle = 0L; ownsNativeSession = false; surfaceAttached = false; imageSessions = sharedImages }
    firstView.attachNativeSession(5L, takeOwnership = false)
    secondView.attachNativeSession(5L, takeOwnership = false)
    check(firstView.setImageAtlas(77L) == 0 && secondView.setImageAtlas(77L) == 0)
    check(firstView.installedImageBinding != secondView.installedImageBinding)
    check(sharedImages.bound(5L) == (77L to secondView.installedImageBinding))
    firstView.destroy()
    check(sharedImages.bound(5L) == (77L to secondView.installedImageBinding))
    check(firstView.sessionCalls.none { it == "image 5 0" })
    // The second view replaces, unbinds and rebinds; only its latest serial releases.
    check(secondView.setImageAtlas(78L) == 0 && secondView.setImageAtlas(0L) == 0)
    check(secondView.installedImageAtlas == 0L && secondView.installedImageBinding == 0L)
    check(secondView.setImageAtlas(77L) == 0 && sharedImages.bound(5L) == (77L to secondView.installedImageBinding))
    // A third view's rejected bind leaves both its state and the session unchanged.
    val thirdView = ResizeProbe().apply { nativeHandle = 0L; ownsNativeSession = false; surfaceAttached = false; imageSessions = sharedImages }
    thirdView.attachNativeSession(5L, takeOwnership = false)
    val beforeReject = sharedImages.bound(5L)
    thirdView.imageAtlasAccepted = false
    check(thirdView.setImageAtlas(77L) == -1 && thirdView.installedImageAtlas == 0L && thirdView.installedImageBinding == 0L)
    thirdView.destroy()
    check(sharedImages.bound(5L) == beforeReject)
    secondView.destroy()
    check(sharedImages.bound(5L).first == 0L && secondView.sessionCalls.last() == "detach 5")
    // The serial wraps past UINT32_MAX to 1, never 0, and still identifies the latest bind.
    val wrapped = ResizeProbe().apply { nativeHandle = 0L; ownsNativeSession = false; surfaceAttached = false }
    wrapped.imageSessions.seed(5L, 0xFFFF_FFFEL)
    wrapped.attachNativeSession(5L, takeOwnership = false)
    check(wrapped.setImageAtlas(77L) == 0 && wrapped.installedImageBinding == 0xFFFF_FFFFL)
    check(wrapped.setImageAtlas(77L) == 0 && wrapped.installedImageBinding == 1L)
    wrapped.destroy()
    check(wrapped.imageSessions.bound(5L).first == 0L)

    val borrowedImage = ResizeProbe().apply { nativeHandle = 0L; ownsNativeSession = false; surfaceAttached = false }
    check(borrowedImage.setImageAtlas(77L) == -1 && borrowedImage.pendingImageAtlas == 0L)
    borrowedImage.attachNativeSession(5L, takeOwnership = false)
    check(borrowedImage.surfaceAttached && borrowedImage.setImageAtlas(77L) == 0)
    borrowedImage.attachNativeSession(5L, takeOwnership = false) // Same session: nothing relinquished.
    check(borrowedImage.sessionCalls == listOf("image 5 77"))
    borrowedImage.attachNativeSession(6L, takeOwnership = false)
    check(borrowedImage.sessionCalls == listOf("image 5 77", "image 5 0", "detach 5"))
    check(borrowedImage.surfaceAttached && borrowedImage.setImageAtlas(78L) == 0)
    borrowedImage.destroy()
    check(borrowedImage.nativeHandle == 0L && borrowedImage.sessionCalls ==
        listOf("image 5 77", "image 5 0", "detach 5", "image 6 78", "image 6 0", "detach 6"))

    // Surface loss detaches the session but keeps its binding, so relinquishing it later still unbinds.
    val detachedImage = ResizeProbe().apply { nativeHandle = 0L; ownsNativeSession = false; surfaceAttached = false }
    detachedImage.attachNativeSession(5L, takeOwnership = false)
    check(detachedImage.setImageAtlas(77L) == 0)
    detachedImage.surfaceDestroyed(detachedImage.holder)
    check(detachedImage.sessionCalls == listOf("image 5 77", "detach 5"))
    detachedImage.attachNativeSession(0L)
    check(detachedImage.sessionRemoved && detachedImage.sessionCalls == listOf("image 5 77", "detach 5", "image 5 0"))
    val detachedDestroy = ResizeProbe().apply { nativeHandle = 0L; ownsNativeSession = false; surfaceAttached = false }
    detachedDestroy.attachNativeSession(5L, takeOwnership = false)
    check(detachedDestroy.setImageAtlas(77L) == 0)
    detachedDestroy.surfaceDestroyed(detachedDestroy.holder)
    detachedDestroy.destroy()
    check(detachedDestroy.sessionCalls == listOf("image 5 77", "detach 5", "image 5 0"))

    // Bindings the view did not install are the embedder's: reusing a session, an explicit unbind
    // through the view or a rejected bind leaves nothing for the view to unbind.
    val reusedImage = ResizeProbe().apply { nativeHandle = 0L; ownsNativeSession = false; surfaceAttached = false }
    reusedImage.attachNativeSession(5L, takeOwnership = false)
    check(reusedImage.setImageAtlas(77L) == 0)
    reusedImage.attachNativeSession(6L, takeOwnership = false)
    reusedImage.attachNativeSession(5L, takeOwnership = false)
    reusedImage.attachNativeSession(6L, takeOwnership = false)
    reusedImage.destroy()
    check(reusedImage.sessionCalls ==
        listOf("image 5 77", "image 5 0", "detach 5", "detach 6", "detach 5", "detach 6"))
    val unboundImage = ResizeProbe().apply { nativeHandle = 0L; ownsNativeSession = false; surfaceAttached = false }
    unboundImage.attachNativeSession(5L, takeOwnership = false)
    check(unboundImage.setImageAtlas(77L) == 0 && unboundImage.setImageAtlas(0L) == 0)
    unboundImage.destroy()
    check(unboundImage.sessionCalls == listOf("image 5 77", "image 5 0", "detach 5"))
    val rejectedImage = ResizeProbe().apply { nativeHandle = 0L; ownsNativeSession = false; surfaceAttached = false }
    rejectedImage.attachNativeSession(5L, takeOwnership = false)
    rejectedImage.imageAtlasAccepted = false
    check(rejectedImage.setImageAtlas(77L) == -1)
    rejectedImage.imageAtlasAccepted = true
    rejectedImage.attachNativeSession(6L, takeOwnership = false)
    check(rejectedImage.sessionCalls == listOf("image 5 77", "detach 5"))

    // A view-owned session is destroyed with its binding. Once handed back as borrowed, the binding
    // the view installed at creation is unbound before the session is relinquished.
    val ownedImage = ResizeProbe().apply { nativeHandle = 0L; surfaceAttached = false; pendingImageAtlas = 77L }
    check(ownedImage.ensureNativeSession(96, 64, 1f) == 10L)
    ownedImage.destroy()
    check(ownedImage.sessionCalls == listOf("image 10 77", "destroy 10"))
    val lentImage = ResizeProbe().apply { nativeHandle = 0L; surfaceAttached = false; pendingImageAtlas = 77L }
    check(lentImage.ensureNativeSession(96, 64, 1f) == 10L)
    lentImage.attachNativeSession(10L, takeOwnership = false)
    lentImage.attachNativeSession(0L)
    check(lentImage.sessionCalls == listOf("image 10 77", "image 10 0", "detach 10"))
    println("PASS redraw tickets, admission retry, teardown guard, session replacement and reattach, explicit repair, GPU timeout, slow swap acknowledgement, stall recovery, legacy GPU policy, CPU legacy, API 25 UI budget, nonblocking retirement")
}
