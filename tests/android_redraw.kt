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
    var delayMs = 0L
}
private class BurinGles3Renderer {
    enum class Admission { READY, BUSY, FAILED }
    lateinit var surface: Surface
    fun init(s: Surface, vs: String, fs: String): Boolean { surface = s; return vs != "fail" }
    fun beginFrame(timeoutNs: Long = 0L) = if (surface.skip) Admission.BUSY else Admission.READY
    fun uploadGlyphAtlasR8(w: Int, h: Int, bytes: ByteBuffer) = true
    fun drawFrame(w: Int, h: Int, lw: Float, lh: Float, bytes: ByteBuffer, count: Int): Boolean {
        surface.draws.incrementAndGet()
        surface.entered.countDown()
        check(surface.release.await(3, TimeUnit.SECONDS))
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
private class LegacySurface { var isValid = true }
private class LegacyRenderer {
    var retired = true
    var retiring = false
    var idle = true
    var readyAt = 0L
    var releaseAt = 0L
    fun release() { retired = true }
    fun retire() = retired
    fun retireWithin(ms: Long): Boolean {
        if (!retired) {
            Thread.sleep(ms)
            retired = System.nanoTime() >= releaseAt
        }
        return retired
    }
    var failed = false
    val needsAttention get() = failed
    val state get() = if (failed) BurinGles3Renderer.Admission.FAILED else BurinGles3Renderer.Admission.READY
    fun awaitAdmission(ms: Long): BurinGles3Renderer.Admission {
        if (!idle) {
            Thread.sleep(ms)
            idle = System.nanoTime() >= readyAt
        }
        return if (failed) BurinGles3Renderer.Admission.FAILED else
            if (idle) BurinGles3Renderer.Admission.READY else BurinGles3Renderer.Admission.BUSY
    }
}
private class Metrics { val density = 1f }
private class Resources { val displayMetrics = Metrics() }
private object Choreographer {
    var callbacks = 0
    fun getInstance() = this
    fun postFrameCallback(callback: Any) { callbacks++ }
    fun removeFrameCallback(callback: Any) {}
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
    var failPost = false
    var canvas = Canvas()
    fun lockCanvas(): Canvas? { if (failLock) throw IllegalArgumentException("lost"); return canvas }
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
    fun nativeCopyFramebufferArgb(handle: Long, pixels: IntArray, dims: IntArray): Int {
        dims[0] = w; dims[1] = h
        return if (pixels.size < w*h) -2 else w*h
    }
    // INSERT_POST
}
private class ResizeProbe {
    var cpuFallbackPending = false
    var asyncFailureStartedNs = 0L
    val pixelPaint = Paint()
    var presentBitmap: Bitmap? = null
    var detached = 0
    fun nativeSurfaceDetach(handle: Long) { detached++ }
    var lifecycleTerminated = false
    val holder = LegacyHolder()
    var lifecycleActive = true
    var surfaceAttached = true
    val LIFECYCLE_BACKGROUND = 2
    val LIFECYCLE_TERMINATED = 3
    val LIFECYCLE_FOREGROUND = 1
    fun nativeOnLifecycle(handle: Long, state: Int) {}

    var redrawPending = false
    var nativeHandle = 1L
    val resources = Resources()
    var surfacePxWidth = 96
    var surfacePxHeight = 64
    var fbWidth = 96
    var fbHeight = 64
    var presentationError: String? = null
    var running = true
    var lastFrameNs = 0L
    var accepted = true
    var redrawn = false
    var gpuRenderer: LegacyRenderer? = null
    val redrawCompletions = BurinRedrawCompletions()
    fun requestRedraw() { redrawn = true }
    fun nativeResize(handle: Long, w: Int, h: Int, scale: Float, orientation: Int) = if (accepted) 0 else -1
    fun nativeSetGpuMode(handle: Long, gpu: Boolean) = if (accepted) 0 else -1
    fun failPresentation(message: String) {
        presentationError = message
        running = false
        redrawCompletions.cancel()
    }
    // INSERT_RESIZE
}
private object AccessibilityEvent { const val TYPE_WINDOW_CONTENT_CHANGED = 2048 }
private class FrameProbe {
    fun requestRedraw() { redrawPending = true }
    val holder = LegacyHolder()
    var running = true
    var lifecycleActive = true
    var lifecycleTerminated = false
    var surfaceAttached = true
    var presentationError: String? = null
    var nativeHandle = 1L
    var lastFrameNs = 0L
    var redrawPending = true
    var cpuFallbackPending = false
    var asyncFailureStartedNs = 0L
    val redrawCompletions = BurinRedrawCompletions()
    var lastA11yGen = 0L
    var lastA11yContentHash = 0L
    var a11yBindingGen = 0L
    var gpu = false
    var gpuOnEveryFrame: Boolean? = null
    var gpuRenderer: LegacyRenderer? = null
    var steps = 0
    var stepResult = 1
    var failedInit = false
    var created = 0
    var fallbacks = 0
    var copy = true
    var failures = 0
    var posts = 0
    fun nativeStepFrame(handle: Long, dt: Long): Int {
        steps++
        gpuOnEveryFrame?.let { gpu = it }
        return stepResult
    }
    fun nativeTakeDamage(handle: Long, requested: Boolean) = requested
    fun nativeA11yGetGeneration(handle: Long) = 0L
    fun nativeA11yGetContentHash(handle: Long) = 0L
    fun retireA11yVirtualBindings(generation: Long) {}
    fun sendAccessibilityEvent(kind: Int) {}
    fun nativeIsGpuMode(handle: Long) = if (gpu) 1 else 0
    fun nativeSetGpuMode(handle: Long, enabled: Boolean): Int { gpu = enabled; fallbacks++; return 0 }
    fun initGpuRenderer(handle: Long, surface: LegacySurface): Boolean {
        created++
        if (failedInit) return false
        gpuRenderer = LegacyRenderer()
        return true
    }
    fun presentGpuInstanced(handle: Long, renderer: LegacyRenderer): Boolean { redrawPending = false; return true }
    fun presentCurrentFramebuffer(handle: Long): Boolean {
        check(!gpu)
        if (failures > 0) { failures--; return false }
        if (copy) posts++
        return copy
    }
    // INSERT_FRAME
}
private class LegacyProbe {
    var cpuFallbackPending = false
    var asyncFailureStartedNs = 0L
    var lifecycleActive = true
    var surfaceAttached = true
    var copyReadyAt = 0L
    var created = 0
    var fallbacks = 0
    var running = true
    var nativeHandle = 1L
    var redrawPending = false
    val redrawCompletions = BurinRedrawCompletions()
    var gpuRenderer: LegacyRenderer? = null
    var gpu = false
    var copy = true
    var posts = 0
    var failures = 0
    fun requestRedraw() { redrawPending = true }
    fun nativeIsGpuMode(handle: Long) = if (gpu) 1 else 0
    var steps = 0
    var modeOnFirstStep: Boolean? = null
    var modeOnEveryStep: Boolean? = null
    var failInit = false
    fun nativeStepFrame(handle: Long, dt: Long): Int {
        steps++
        val selection = modeOnEveryStep ?: if (steps == 1) modeOnFirstStep else null
        if (selection != null) gpu = selection
        return 1
    }
    fun presentCurrentFramebuffer(handle: Long): Boolean {
        check(!gpu)
        if (System.nanoTime() < copyReadyAt) return false
        if (failures > 0) { failures--; return false }
        if (copy) posts++
        return copy
    }
    var error: String? = null
    var deferred = false
    fun deferLegacyPresentation(message: String) { deferred = true; redrawPending = true }
    var swap = true
    fun failPresentation(message: String) { error = message; running = false; redrawCompletions.cancel() }
    fun initGpuRenderer(handle: Long, surface: LegacySurface): Boolean { created++; gpuRenderer = LegacyRenderer().apply { failed = failInit }; return true }
    fun fallbackToCpu(handle: Long): Boolean { fallbacks++; gpu = false; gpuRenderer?.retired = true; return true }
    fun presentGpuInstanced(handle: Long, renderer: LegacyRenderer, synchronous: Boolean, keepWaiting: () -> Boolean): Boolean {
        check(synchronous && gpu)
        if (swap) posts++
        return swap
    }
    // INSERT_LEGACY
}
fun main() {
    val post = PostProbe()
    post.holder.failLock = true
    check(!post.presentCurrentFramebuffer(1))
    post.holder.failLock = false
    post.holder.failPost = true
    check(!post.presentCurrentFramebuffer(1))
    post.holder.failPost = false
    check(post.presentCurrentFramebuffer(1) && post.holder.canvas.clamped)
    post.w = 48; post.h = 32
    check(post.presentCurrentFramebuffer(1) && post.holder.canvas.fitted)

    val resize = ResizeProbe()
    val resizeHolder = LegacyHolder()
    var canceled = 0
    resize.redrawCompletions.request(Runnable { canceled++ })
    resize.accepted = false
    resize.surfaceChanged(resizeHolder, 0, 100000, 100000)
    check(!resize.running && canceled == 1 && resize.surfacePxWidth == 96 && resize.fbWidth == 96)
    resize.onLifecycle(resize.LIFECYCLE_FOREGROUND)
    check(!resize.running) // A resize failure survives a foreground transition.
    resize.onLifecycle(resize.LIFECYCLE_BACKGROUND)
    resize.accepted = true
    resize.surfaceChanged(resizeHolder, 0, 48, 32)
    check(!resize.running && resize.presentationError == null) // Resizing cannot unpause.
    resize.onLifecycle(resize.LIFECYCLE_FOREGROUND)
    check(resize.running && resize.presentationError == null && resize.fbWidth == 48 && resize.redrawn)
    resize.surfaceAttached = false
    resize.running = false
    resize.surfaceChanged(resizeHolder, 0, 24, 16)
    resize.onLifecycle(resize.LIFECYCLE_FOREGROUND)
    check(!resize.running && resize.fbWidth == 48) // Failed attach needs a new surface.
    resize.surfaceAttached = true
    resize.accepted = false
    check(!resize.fallbackToCpu(1) && !resize.running)
    resize.accepted = true
    check(resize.fallbackToCpu(1))

    check(burinClampFrame(1079, 1900, 1080, 1900, 1.625f))
    check(burinClampFrame(100, 100, 102, 101, 2.625f))
    check(!burinClampFrame(48, 32, 96, 64, 1f))
    check(!burinClampFrame(96, 64, 48, 32, 1f))

    val lifecycle = ResizeProbe()
    var lifecycleFinished = 0
    lifecycle.surfaceRedrawNeededAsync(lifecycle.holder, Runnable { lifecycleFinished++ })
    val inFlight = lifecycle.redrawCompletions.snapshot()
    lifecycle.asyncFailureStartedNs = System.nanoTime() - TimeUnit.SECONDS.toNanos(3)
    lifecycle.onLifecycle(lifecycle.LIFECYCLE_BACKGROUND)
    check(lifecycle.asyncFailureStartedNs == 0L)
    check(lifecycleFinished == 0 && !lifecycle.running)
    lifecycle.surfaceRedrawNeededAsync(lifecycle.holder, Runnable { lifecycleFinished++ })
    check(lifecycleFinished == 0) // New requests also wait through background.
    lifecycle.redrawCompletions.presented(inFlight)
    check(lifecycleFinished == 1) // Only the old, successfully posted frame can complete.
    lifecycle.onLifecycle(lifecycle.LIFECYCLE_FOREGROUND)
    check(lifecycle.running && lifecycle.redrawn && lifecycleFinished == 1)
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
    check(lifecycleFinished == 5 && lifecycle.detached == 1 && !lifecycle.surfaceAttached)
    lifecycle.surfaceRedrawNeededAsync(lifecycle.holder, Runnable { lifecycleFinished++ })
    check(lifecycleFinished == 6) // No surface can hold a new waiter.
    lifecycle.surfaceAttached = true
    lifecycle.presentationError = "failed session"
    lifecycle.surfaceRedrawNeededAsync(lifecycle.holder, Runnable { lifecycleFinished++ })
    check(lifecycleFinished == 7)
    lifecycle.presentationError = null
    lifecycle.nativeHandle = 0
    lifecycle.surfaceRedrawNeededAsync(lifecycle.holder, Runnable { lifecycleFinished++ })
    check(lifecycleFinished == 8)

    val negativeFrame = FrameProbe()
    var negativeDone = 0
    negativeFrame.redrawCompletions.request(Runnable { negativeDone++ })
    negativeFrame.stepResult = -1
    negativeFrame.doFrame(1L)
    negativeFrame.doFrame(2L)
    check(!negativeFrame.running && negativeDone == 1 && negativeFrame.steps == 1)
    negativeFrame.surfaceRedrawNeededAsync(negativeFrame.holder, Runnable { negativeDone++ })
    check(negativeDone == 2)
    val invalidSurface = FrameProbe()
    var invalidDone = 0
    invalidSurface.redrawCompletions.request(Runnable { invalidDone++ })
    invalidSurface.holder.surface.isValid = false
    invalidSurface.doFrame(1L)
    invalidSurface.doFrame(2L)
    check(invalidDone == 1 && invalidSurface.steps == 0 && !invalidSurface.running)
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
    check(!repeatGpu.running && repeatGpu.created == 1 && repeatDone == 1 && repeatGpu.posts == 0)
    val transientPost = FrameProbe()
    var transientDone = 0
    transientPost.redrawCompletions.request(Runnable { transientDone++ })
    transientPost.failures = 1
    transientPost.doFrame(1L)
    check(transientDone == 0 && transientPost.running && transientPost.asyncFailureStartedNs != 0L)
    transientPost.doFrame(2L)
    check(transientDone == 1 && transientPost.posts == 1 && transientPost.asyncFailureStartedNs == 0L)
    val persistentPost = FrameProbe()
    var persistentDone = 0
    persistentPost.redrawCompletions.request(Runnable { persistentDone++ })
    persistentPost.copy = false
    persistentPost.doFrame(1L)
    persistentPost.asyncFailureStartedNs = System.nanoTime() - TimeUnit.SECONDS.toNanos(3)
    persistentPost.doFrame(2L)
    persistentPost.doFrame(3L)
    check(persistentDone == 1 && !persistentPost.running && persistentPost.steps == 2)
    val switchedRenderer = FrameProbe()
    switchedRenderer.failures = 1
    switchedRenderer.doFrame(1L)
    check(switchedRenderer.asyncFailureStartedNs != 0L)
    switchedRenderer.gpuOnEveryFrame = true
    switchedRenderer.doFrame(2L)
    check(switchedRenderer.running && switchedRenderer.asyncFailureStartedNs == 0L)

    val recoveredCpu = FrameProbe()
    var recoveredDone = 0
    recoveredCpu.redrawCompletions.request(Runnable { recoveredDone++ })
    recoveredCpu.gpu = true
    recoveredCpu.failedInit = true
    recoveredCpu.doFrame(1L)
    recoveredCpu.doFrame(2L)
    check(recoveredCpu.posts == 1 && recoveredDone == 1 && !recoveredCpu.cpuFallbackPending && recoveredCpu.running)

    val holder = LegacyHolder()
    val cpuDelay = LegacyProbe()
    cpuDelay.copyReadyAt = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(150)
    cpuDelay.redrawCompletions.request(Runnable { check(cpuDelay.posts == 1) })
    cpuDelay.surfaceRedrawNeeded(holder)
    check(cpuDelay.posts == 1 && cpuDelay.error == null && cpuDelay.steps == 1)
    val admission = LegacyProbe()
    admission.gpu = true
    admission.gpuRenderer = LegacyRenderer().apply { idle = false; readyAt = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(150) }
    admission.surfaceRedrawNeeded(holder)
    check(admission.posts == 1 && admission.error == null && admission.gpu)
    val replacement = LegacyProbe()
    replacement.gpu = true
    replacement.gpuRenderer = LegacyRenderer().apply {
        retiring = true; retired = false
        releaseAt = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(150)
    }
    replacement.surfaceRedrawNeeded(holder)
    check(replacement.posts == 1 && replacement.gpu && replacement.created == 1 && replacement.fallbacks == 0)
    val retirement = LegacyProbe()
    retirement.gpuRenderer = LegacyRenderer().apply {
        retired = false; releaseAt = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(150)
    }
    retirement.surfaceRedrawNeeded(holder)
    check(retirement.posts == 1 && retirement.error == null)
    val failureCase = LegacyProbe()
    failureCase.gpu = true
    failureCase.gpuRenderer = LegacyRenderer().apply { failed = true }
    failureCase.failures = 2
    failureCase.surfaceRedrawNeeded(holder)
    check(failureCase.posts == 1 && !failureCase.gpu && failureCase.fallbacks == 1 && failureCase.steps == 2)
    val watchdog = LegacyProbe()
    watchdog.copy = false
    val watchdogStart = System.nanoTime()
    watchdog.surfaceRedrawNeeded(holder)
    check(watchdog.posts == 0 && watchdog.error?.contains("watchdog") == true)
    check(System.nanoTime() - watchdogStart >= TimeUnit.MILLISECONDS.toNanos(1900))
    val interrupted = LegacyProbe()
    Thread.currentThread().interrupt()
    interrupted.surfaceRedrawNeeded(holder)
    check(interrupted.error?.contains("interrupted") == true && Thread.interrupted())

    val cpuToGpu = LegacyProbe()
    cpuToGpu.modeOnFirstStep = true
    cpuToGpu.surfaceRedrawNeeded(holder)
    check(cpuToGpu.gpu && cpuToGpu.posts == 1 && cpuToGpu.created == 1 && cpuToGpu.steps == 1)
    val gpuToCpu = LegacyProbe()
    gpuToCpu.gpu = true
    gpuToCpu.gpuRenderer = LegacyRenderer()
    gpuToCpu.modeOnFirstStep = false
    gpuToCpu.surfaceRedrawNeeded(holder)
    check(!gpuToCpu.gpu && gpuToCpu.posts == 1 && gpuToCpu.created == 0 && gpuToCpu.steps == 1)
    val switchedFailure = LegacyProbe()
    switchedFailure.modeOnFirstStep = true
    switchedFailure.failInit = true
    switchedFailure.surfaceRedrawNeeded(holder)
    check(switchedFailure.posts == 1 && !switchedFailure.gpu && switchedFailure.steps == 2 && switchedFailure.fallbacks == 1)
    val insistGpu = LegacyProbe()
    insistGpu.modeOnEveryStep = true
    insistGpu.failInit = true
    insistGpu.surfaceRedrawNeeded(holder)
    check(insistGpu.posts == 0 && insistGpu.error?.contains("selected GPU again") == true && insistGpu.steps == 2)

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

    val surface = Surface()
    val p = BurinGpuPresenter(surface, "vs", "fs")
    val calls = AtomicInteger()
    fun submit() = p.submit(1, 1, 1f, 1f, ByteBuffer.allocateDirect(128), 1, null, IntArray(3)) {
        calls.incrementAndGet()
    }
    try {
    ready(p)
    surface.skip = true
    submit(); ready(p)
    check(calls.get() == 0 && p.needsAttention)
    surface.skip = false
    submit()
    check(surface.entered.await(1, TimeUnit.SECONDS))
    check(calls.get() == 0)
    val start = System.nanoTime()
    check(!p.retire())
    check(System.nanoTime() - start < TimeUnit.SECONDS.toNanos(1))
    surface.release.countDown()
    p.release()
    check(calls.get() == 1)
    } finally {
        surface.release.countDown()
        p.release()
    }

    val failed = Surface()
    failed.fail = true
    failed.release.countDown()
    val bad = BurinGpuPresenter(failed, "vs", "fs")
    try {
    ready(bad)
    bad.submit(1, 1, 1f, 1f, ByteBuffer.allocateDirect(128), 1, null, IntArray(3)) {
        calls.incrementAndGet()
    }
    ready(bad)
    check(bad.state == BurinGles3Renderer.Admission.FAILED && calls.get() == 1)
    } finally {
        bad.release()
    }
    println("PASS redraw tickets, reentry, cancellation, stale surfaces, blocked swap, fence retry, failed swap, nonblocking retirement")
}
