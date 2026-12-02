package dev.burin.host

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Rect
import android.view.Choreographer
import android.view.MotionEvent
import android.view.ScaleGestureDetector
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.view.WindowInsets
import android.view.inputmethod.BaseInputConnection
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputConnection

/**
 * Thin Kotlin/JNI Android host view binding `SurfaceView` + `Choreographer` frame ticks,
 * multi-touch `MotionEvent` pointers, `ScaleGestureDetector` pinch-zoom, `WindowInsets`
 * (display cutouts, gesture bars, and soft-keyboard IME insets), and `InputConnection`
 * UTF-8 composition/commit/delete to `burin_android_jni.c` (`libburin.a`).
 */
class BurinHostView(context: Context) : SurfaceView(context),
    SurfaceHolder.Callback,
    Choreographer.FrameCallback {

    private var lastFrameNs: Long = 0L
    private var running: Boolean = false
    private var cumulativePinchScale: Float = 1.0f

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
    private val dstRect = Rect()

    private val scaleDetector = ScaleGestureDetector(
        context,
        object : ScaleGestureDetector.SimpleOnScaleGestureListener() {
            override fun onScaleBegin(detector: ScaleGestureDetector): Boolean {
                val dpr = resources.displayMetrics.density.coerceAtLeast(1.0f)
                cumulativePinchScale = 1.0f
                nativeOnPinch(0, detector.focusX / dpr, detector.focusY / dpr, cumulativePinchScale, 0f)
                return true
            }

            override fun onScale(detector: ScaleGestureDetector): Boolean {
                val dpr = resources.displayMetrics.density.coerceAtLeast(1.0f)
                val step = detector.scaleFactor
                if (step.isFinite() && step > 0f) {
                    cumulativePinchScale *= step
                }
                nativeOnPinch(1, detector.focusX / dpr, detector.focusY / dpr, cumulativePinchScale, 0f)
                return true
            }

            override fun onScaleEnd(detector: ScaleGestureDetector) {
                val dpr = resources.displayMetrics.density.coerceAtLeast(1.0f)
                nativeOnPinch(2, detector.focusX / dpr, detector.focusY / dpr, cumulativePinchScale, 0f)
            }
        }
    )

    init {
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

            nativeSetWindowInsets(
                cachedSafeTop,
                cachedSafeRight,
                cachedSafeBottom,
                cachedSafeLeft,
                cachedImeBottom,
                cachedImeVisible
            )
            insets
        }
    }

    override fun surfaceCreated(holder: SurfaceHolder) {
        val dpr = resources.displayMetrics.density.coerceAtLeast(1.0f)
        val logicalW = (width / dpr).toInt().coerceAtLeast(1)
        val logicalH = (height / dpr).toInt().coerceAtLeast(1)
        nativeInit(logicalW, logicalH, dpr)
        if (hasCachedInsets) {
            nativeSetWindowInsets(
                cachedSafeTop,
                cachedSafeRight,
                cachedSafeBottom,
                cachedSafeLeft,
                cachedImeBottom,
                cachedImeVisible
            )
        }
        running = true
        lastFrameNs = System.nanoTime()
        Choreographer.getInstance().postFrameCallback(this)
    }

    override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {
        val dpr = resources.displayMetrics.density.coerceAtLeast(1.0f)
        val orientation = if (width > height) 1 else 0
        nativeResize((width / dpr).toInt().coerceAtLeast(1), (height / dpr).toInt().coerceAtLeast(1), dpr, orientation)
    }

    override fun surfaceDestroyed(holder: SurfaceHolder) {
        running = false
        Choreographer.getInstance().removeFrameCallback(this)
        presentBitmap?.recycle()
        presentBitmap = null
        nativeShutdown()
    }

    override fun doFrame(frameTimeNanos: Long) {
        if (!running) return
        val dtNs = (frameTimeNanos - lastFrameNs).coerceIn(0L, 100_000_000L)
        lastFrameNs = frameTimeNanos
        val stepped = nativeStepFrame(dtNs)
        if (stepped >= 0 && holder.surface?.isValid == true) {
            presentCurrentFramebuffer()
        }
        Choreographer.getInstance().postFrameCallback(this)
    }

    private fun presentCurrentFramebuffer() {
        val dpr = resources.displayMetrics.density.coerceAtLeast(1.0f)
        val logicalW = (width / dpr).toInt().coerceAtLeast(1)
        val logicalH = (height / dpr).toInt().coerceAtLeast(1)
        val needed = logicalW * logicalH
        if (presentPixels.size < needed) {
            presentPixels = IntArray(needed)
        }
        val copied = nativeCopyFramebufferArgb(presentPixels, presentDims)
        if (copied <= 0) return
        val fw = presentDims[0]
        val fh = presentDims[1]
        if (fw <= 0 || fh <= 0) return

        var bmp = presentBitmap
        if (bmp == null || bmp.width != fw || bmp.height != fh) {
            bmp?.recycle()
            bmp = Bitmap.createBitmap(fw, fh, Bitmap.Config.ARGB_8888)
            presentBitmap = bmp
        }
        bmp.setPixels(presentPixels, 0, fw, 0, 0, fw, fh)
        val canvas = holder.lockCanvas() ?: return
        try {
            dstRect.set(0, 0, canvas.width, canvas.height)
            canvas.drawBitmap(bmp, null, dstRect, null)
        } finally {
            holder.unlockCanvasAndPost(canvas)
        }
    }

    override fun onTouchEvent(event: MotionEvent): Boolean {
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

    override fun onCreateInputConnection(outAttrs: EditorInfo): InputConnection {
        outAttrs.inputType = EditorInfo.TYPE_CLASS_TEXT
        outAttrs.imeOptions = EditorInfo.IME_FLAG_NO_EXTRACT_UI
        return object : BaseInputConnection(this, true) {
            override fun setComposingText(text: CharSequence, newCursorPosition: Int): Boolean {
                val utf8 = text.toString().toByteArray(Charsets.UTF_8)
                nativeOnImePreedit(utf8, utf8.size)
                return super.setComposingText(text, newCursorPosition)
            }

            override fun commitText(text: CharSequence, newCursorPosition: Int): Boolean {
                val utf8 = text.toString().toByteArray(Charsets.UTF_8)
                if (utf8.isNotEmpty() && nativeOnImeCommit(utf8) < 0) {
                    return false
                }
                return super.commitText(text, newCursorPosition)
            }

            override fun deleteSurroundingText(beforeLength: Int, afterLength: Int): Boolean {
                nativeOnImeDelete(beforeLength, afterLength, 0)
                return super.deleteSurroundingText(beforeLength, afterLength)
            }

            override fun deleteSurroundingTextInCodePoints(beforeLength: Int, afterLength: Int): Boolean {
                nativeOnImeDelete(beforeLength, afterLength, 1)
                return super.deleteSurroundingTextInCodePoints(beforeLength, afterLength)
            }
        }
    }

    external fun nativeInit(width: Int, height: Int, scaleFactor: Float): Int
    external fun nativeShutdown()
    external fun nativeResize(width: Int, height: Int, scaleFactor: Float, orientation: Int): Int
    external fun nativeStepFrame(dtNs: Long): Int
    external fun nativeCopyFramebufferArgb(outPixels: IntArray, outDims: IntArray): Int
    external fun nativeOnTouch(
        touchId: Int,
        phase: Int,
        isPrimary: Int,
        logicalX: Float,
        logicalY: Float,
        pressure: Float,
        radiusPx: Float
    ): Int
    external fun nativeOnPinch(phase: Int, focalX: Float, focalY: Float, scale: Float, velocity: Float): Int
    external fun nativeSetWindowInsets(
        safeTop: Float,
        safeRight: Float,
        safeBottom: Float,
        safeLeft: Float,
        imeBottom: Float,
        imeVisible: Int
    )
    external fun nativeOnImePreedit(utf8: ByteArray, cursorByteOffset: Int)
    external fun nativeOnImeCommit(utf8: ByteArray): Int
    external fun nativeOnImeDelete(beforeCount: Int, afterCount: Int, isCodePoints: Int)
}
