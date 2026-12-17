import java.nio.ByteBuffer
import java.util.concurrent.*
import java.util.concurrent.atomic.AtomicInteger

// The script inserts the production presenter and ticket queue above main.
private class Surface {
    val entered = CountDownLatch(1)
    val release = CountDownLatch(1)
    var skip = false
    var fail = false
}
private class BurinGles3Renderer {
    enum class Admission { READY, BUSY, FAILED }
    lateinit var surface: Surface
    fun init(s: Surface, vs: String, fs: String): Boolean { surface = s; return true }
    fun beginFrame() = if (surface.skip) Admission.BUSY else Admission.READY
    fun uploadGlyphAtlasR8(w: Int, h: Int, bytes: ByteBuffer) = true
    fun drawFrame(w: Int, h: Int, lw: Float, lh: Float, bytes: ByteBuffer, count: Int): Boolean {
        surface.entered.countDown()
        check(surface.release.await(3, TimeUnit.SECONDS))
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
private class LegacyRenderer { var retired = false; fun retire() = retired }
private class LegacyProbe {
    var running = true
    var nativeHandle = 1L
    var redrawPending = false
    val redrawCompletions = BurinRedrawCompletions()
    var gpuRenderer: LegacyRenderer? = null
    var gpu = false
    var copy = true
    var posts = 0
    fun requestRedraw() { redrawPending = true }
    fun nativeIsGpuMode(handle: Long) = if (gpu) 1 else 0
    fun nativeStepFrame(handle: Long, dt: Long) = 1
    fun presentCurrentFramebuffer(handle: Long): Boolean { if (copy) posts++; return copy }
    // INSERT_LEGACY
}
fun main() {
    val legacy = LegacyProbe()
    val holder = LegacyHolder()
    legacy.gpuRenderer = LegacyRenderer()
    legacy.surfaceRedrawNeeded(holder)
    check(legacy.posts == 0 && legacy.redrawPending)
    legacy.gpuRenderer = null
    legacy.gpu = true
    legacy.surfaceRedrawNeeded(holder)
    check(legacy.posts == 0 && legacy.redrawPending)
    legacy.gpu = false
    holder.surface.isValid = false
    legacy.surfaceRedrawNeeded(holder)
    check(legacy.posts == 0 && legacy.redrawPending)
    holder.surface.isValid = true
    legacy.copy = false
    legacy.surfaceRedrawNeeded(holder)
    check(legacy.posts == 0 && legacy.redrawPending)
    legacy.copy = true
    legacy.surfaceRedrawNeeded(holder)
    check(legacy.posts == 1 && !legacy.redrawPending)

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

    val surface = Surface()
    val p = BurinGpuPresenter(surface, "vs", "fs")
    ready(p)
    val calls = AtomicInteger()
    fun submit() = p.submit(1, 1, 1f, 1f, ByteBuffer.allocateDirect(128), 1, null, IntArray(3)) {
        calls.incrementAndGet()
    }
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

    val failed = Surface()
    failed.fail = true
    failed.release.countDown()
    val bad = BurinGpuPresenter(failed, "vs", "fs")
    ready(bad)
    bad.submit(1, 1, 1f, 1f, ByteBuffer.allocateDirect(128), 1, null, IntArray(3)) {
        calls.incrementAndGet()
    }
    ready(bad)
    check(bad.state == BurinGles3Renderer.Admission.FAILED && calls.get() == 1)
    bad.release()
    println("PASS redraw tickets, reentry, cancellation, stale surfaces, blocked swap, fence retry, failed swap, nonblocking retirement")
}
