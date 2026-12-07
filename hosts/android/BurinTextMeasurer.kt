package dev.burin.host

import android.graphics.Paint
import android.graphics.Typeface
import android.os.Build
import android.text.Layout
import android.text.StaticLayout
import android.text.TextPaint
import kotlin.math.ceil

/**
 * Reference Android StaticLayout.Builder text measurer for Burin Tier 1 native layout parity.
 *
 * Operates in density-independent logical points (1dp = 1pt) so Burin `LayoutArena` card heights
 * match rendered Android `TextView` heights with zero vertical clipping across 1x/2x/3x densities.
 */
object BurinTextMeasurer {
    @JvmStatic
    external fun nativeEnableStaticLayoutMeasurer(sessionHandle: Long, enabled: Boolean): Int

    @JvmStatic
    external fun nativeMeasureText(
        sessionHandle: Long,
        utf8: ByteArray?,
        maxWidthPt: Float,
        fontSizePt: Float,
        weight: Int,
        outWh: FloatArray
    ): Int

    @JvmStatic
    fun measureTextStaticLayout(
        utf8: ByteArray,
        maxWidthPt: Float,
        fontSizePt: Float,
        weight: Int,
        outWh: FloatArray
    ): Int {
        if (outWh.size < 2) return -1
        if (!fontSizePt.isFinite() || fontSizePt <= 0f) return -2
        if (!maxWidthPt.isFinite() || maxWidthPt < 0f) return -2
        if (utf8.isEmpty()) {
            outWh[0] = 0f
            outWh[1] = 0f
            return 0
        }

        val text = String(utf8, Charsets.UTF_8)
        val paint = TextPaint(Paint.ANTI_ALIAS_FLAG).apply {
            textSize = fontSizePt
            typeface = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                val cssWeight = when (weight) {
                    1 -> 500
                    2 -> 600
                    3 -> 700
                    else -> 400
                }
                Typeface.create(Typeface.DEFAULT, cssWeight, false)
            } else {
                if (weight >= 2) Typeface.DEFAULT_BOLD else Typeface.DEFAULT
            }
        }
        val targetWidth = if (maxWidthPt <= 0f) {
            ceil(Layout.getDesiredWidth(text, paint).toDouble()).toInt().coerceAtLeast(1)
        } else {
            ceil(maxWidthPt.toDouble()).toInt().coerceAtLeast(1)
        }
        val layout = StaticLayout.Builder.obtain(text, 0, text.length, paint, targetWidth)
            .setAlignment(Layout.Alignment.ALIGN_NORMAL)
            .setIncludePad(true)
            .build()

        var maxLineW = 0f
        for (i in 0 until layout.lineCount) {
            val lw = layout.getLineWidth(i)
            if (lw > maxLineW) maxLineW = lw
        }
        outWh[0] = ceil(maxLineW.toDouble()).toFloat()
        outWh[1] = ceil(layout.height.toDouble()).toFloat()
        return 0
    }
}
