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
 * multi-touch `MotionEvent` pointers, `ScaleGestureDetector` pinch-zoom, pan gestures,
 * `WindowInsets` (display cutouts, gesture bars, and soft-keyboard IME insets),
 * `InputConnection` UTF-8 composition/commit/delete, and Activity/View lifecycle transitions
 * to per-view native sessions in `burin_android_jni.c` (`libburin.a`).
 */
class BurinHostView(context: Context) : SurfaceView(context),
    SurfaceHolder.Callback,
    Choreographer.FrameCallback {

    private var nativeHandle: Long = 0L
    private var ownsNativeSession: Boolean = true
    private var lastFrameNs: Long = 0L
    private var running: Boolean = false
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
    private val dstRect = Rect()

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
     */
    fun attachNativeSession(sessionHandle: Long, takeOwnership: Boolean = false) {
        val prev = nativeHandle
        if (prev != 0L && prev != sessionHandle) {
            if (ownsNativeSession) {
                nativeDestroy(prev)
            } else {
                nativeSurfaceDetach(prev)
            }
        }
        nativeHandle = sessionHandle
        ownsNativeSession = takeOwnership
    }

    /**
     * Returns the current per-view `BurinAndroidSession*` native pointer (or `0L` if not yet created).
     */
    fun getNativeSessionHandle(): Long = nativeHandle

    private fun ensureNativeSession(logicalW: Int, logicalH: Int, dpr: Float): Long {
        if (nativeHandle == 0L) {
            nativeHandle = nativeCreate(logicalW, logicalH, dpr)
            ownsNativeSession = true
        }
        return nativeHandle
    }

    override fun surfaceCreated(holder: SurfaceHolder) {
        val dpr = resources.displayMetrics.density.coerceAtLeast(1.0f)
        val logicalW = (width / dpr).toInt().coerceAtLeast(1)
        val logicalH = (height / dpr).toInt().coerceAtLeast(1)
        val handle = ensureNativeSession(logicalW, logicalH, dpr)
        if (handle == 0L) return

        if (nativeSurfaceAttach(handle, logicalW, logicalH, dpr) < 0) {
            return
        }
        fbWidth = logicalW
        fbHeight = logicalH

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
        running = true
        lastFrameNs = System.nanoTime()
        Choreographer.getInstance().postFrameCallback(this)
    }

    override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {
        val handle = nativeHandle
        if (handle == 0L) return
        val dpr = resources.displayMetrics.density.coerceAtLeast(1.0f)
        val logicalW = (width / dpr).toInt().coerceAtLeast(1)
        val logicalH = (height / dpr).toInt().coerceAtLeast(1)
        val orientation = if (width > height) 1 else 0
        if (nativeResize(handle, logicalW, logicalH, dpr, orientation) == 0) {
            fbWidth = logicalW
            fbHeight = logicalH
        }
    }

    override fun surfaceDestroyed(holder: SurfaceHolder) {
        running = false
        Choreographer.getInstance().removeFrameCallback(this)
        presentBitmap?.recycle()
        presentBitmap = null
        val handle = nativeHandle
        if (handle != 0L) {
            nativeSurfaceDetach(handle)
        }
    }

    override fun onDetachedFromWindow() {
        destroy()
        super.onDetachedFromWindow()
    }

    fun destroy() {
        running = false
        Choreographer.getInstance().removeFrameCallback(this)
        presentBitmap?.recycle()
        presentBitmap = null
        val handle = nativeHandle
        if (handle != 0L) {
            nativeHandle = 0L
            if (ownsNativeSession) {
                nativeDestroy(handle)
            } else {
                nativeSurfaceDetach(handle)
            }
        }
    }

    fun onLifecycle(lifecycleState: Int) {
        val handle = nativeHandle
        if (handle != 0L) {
            nativeOnLifecycle(handle, lifecycleState)
        }
        if (lifecycleState == LIFECYCLE_BACKGROUND || lifecycleState == LIFECYCLE_TERMINATED) {
            running = false
            Choreographer.getInstance().removeFrameCallback(this)
        } else if (lifecycleState == LIFECYCLE_FOREGROUND && !running && holder.surface?.isValid == true && handle != 0L) {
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
        if (!running || handle == 0L) return
        val dtNs = (frameTimeNanos - lastFrameNs).coerceIn(0L, 100_000_000L)
        lastFrameNs = frameTimeNanos
        val stepped = nativeStepFrame(handle, dtNs)
        if (stepped >= 0 && holder.surface?.isValid == true) {
            presentCurrentFramebuffer(handle)
        }
        Choreographer.getInstance().postFrameCallback(this)
    }

    private fun presentCurrentFramebuffer(handle: Long) {
        val needed = fbWidth.coerceAtLeast(1) * fbHeight.coerceAtLeast(1)
        if (presentPixels.size < needed) {
            presentPixels = IntArray(needed)
        }
        val copied = nativeCopyFramebufferArgb(handle, presentPixels, presentDims)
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

    external fun nativeCreate(width: Int, height: Int, scaleFactor: Float): Long
    external fun nativeDestroy(handle: Long)
    external fun nativeSurfaceAttach(handle: Long, width: Int, height: Int, scaleFactor: Float): Int
    external fun nativeSurfaceDetach(handle: Long)
    external fun nativeResize(handle: Long, width: Int, height: Int, scaleFactor: Float, orientation: Int): Int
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

    companion object {
        const val LIFECYCLE_FOREGROUND = 0
        const val LIFECYCLE_BACKGROUND = 1
        const val LIFECYCLE_LOW_MEMORY = 2
        const val LIFECYCLE_TERMINATED = 3
    }
}
