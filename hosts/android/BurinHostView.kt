package dev.burin.host

import android.content.Context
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
 * UTF-8 composition/commit to `burin_android_jni.c` (`libburin.a`).
 */
class BurinHostView(context: Context) : SurfaceView(context),
    SurfaceHolder.Callback,
    Choreographer.FrameCallback {

    private var lastFrameNs: Long = 0L
    private var running: Boolean = false

    private val scaleDetector = ScaleGestureDetector(
        context,
        object : ScaleGestureDetector.SimpleOnScaleGestureListener() {
            override fun onScaleBegin(detector: ScaleGestureDetector): Boolean {
                nativeOnPinch(0, detector.focusX, detector.focusY, detector.scaleFactor, 0f)
                return true
            }

            override fun onScale(detector: ScaleGestureDetector): Boolean {
                nativeOnPinch(1, detector.focusX, detector.focusY, detector.scaleFactor, 0f)
                return true
            }

            override fun onScaleEnd(detector: ScaleGestureDetector) {
                nativeOnPinch(2, detector.focusX, detector.focusY, detector.scaleFactor, 0f)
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
            val imeVisible = insets.isVisible(WindowInsets.Type.ime())
            nativeSetWindowInsets(
                sys.top / dpr,
                sys.right / dpr,
                sys.bottom / dpr,
                sys.left / dpr,
                ime.bottom / dpr,
                if (imeVisible) 1 else 0
            )
            insets
        }
    }

    override fun surfaceCreated(holder: SurfaceHolder) {
        val dpr = resources.displayMetrics.density.coerceAtLeast(1.0f)
        nativeInit((width / dpr).toInt().coerceAtLeast(1), (height / dpr).toInt().coerceAtLeast(1), dpr)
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
        nativeShutdown()
    }

    override fun doFrame(frameTimeNanos: Long) {
        if (!running) return
        val dtNs = (frameTimeNanos - lastFrameNs).coerceIn(0L, 100_000_000L)
        lastFrameNs = frameTimeNanos
        nativeStepFrame(dtNs)
        Choreographer.getInstance().postFrameCallback(this)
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
                nativeOnImeCommit(utf8)
                return super.commitText(text, newCursorPosition)
            }
        }
    }

    external fun nativeInit(width: Int, height: Int, scaleFactor: Float): Int
    external fun nativeShutdown()
    external fun nativeResize(width: Int, height: Int, scaleFactor: Float, orientation: Int): Int
    external fun nativeStepFrame(dtNs: Long): Int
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
    external fun nativeOnImeCommit(utf8: ByteArray)
}
