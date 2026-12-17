package org.burin.refresh;

import android.app.Activity;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.Paint;
import android.os.Bundle;
import android.view.Choreographer;
import android.view.SurfaceHolder;
import android.view.SurfaceView;
import android.view.WindowManager;
import android.widget.FrameLayout;
import android.widget.TextView;
import java.io.BufferedWriter;
import java.io.File;
import java.io.FileWriter;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import org.json.JSONArray;
import org.json.JSONObject;

/** Benchmark-only activity. One UI thread owns both the Wasm session and the draw buffer. */
public final class Refresh extends Activity implements SurfaceHolder.Callback, Choreographer.FrameCallback {
    static { System.loadLibrary("refresh"); }
    static native int open(int scene, int width, int height, boolean live);
    static native int stage();
    static native int exchange();
    static native int step(int tick);
    static native ByteBuffer records();
    static native String label();
    static native String metric();
    static native int generation();
    static native int calls();
    static native int finishRun();
    static native double transferMs();

    private final Paint paint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private SurfaceHolder holder;
    private TextView title;
    private ByteBuffer data;
    private int run, tick, width, height, mode;
    private long previous;
    private String lastLabel;
    private boolean active, hardware, staged;
    private JSONArray samples;
    private BufferedWriter output;

    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        FrameLayout root = new FrameLayout(this);
        SurfaceView surface = new SurfaceView(this);
        mode = getIntent().getIntExtra("mode", 0);
        int w = getIntent().getIntExtra("width", 640);
        int h = getIntent().getIntExtra("height", 360);
        staged = getIntent().getBooleanExtra("staged", false);
        if (w <= 0 || h <= 0 || w > 3840 || h > 2160) throw new IllegalArgumentException("resolution");
        surface.getHolder().setFixedSize(w, h);
        root.addView(surface, new FrameLayout.LayoutParams(-1, -1));
        title = new TextView(this);
        title.setTextColor(Color.WHITE);
        title.setBackgroundColor(0xd0101923);
        title.setPadding(12, 8, 12, 8);
        root.addView(title, new FrameLayout.LayoutParams(-1, -2));
        setContentView(root);
        try {
            output = new BufferedWriter(new FileWriter(new File(getFilesDir(), "refresh-" + mode + ".jsonl")));
        } catch (IOException e) { throw new IllegalStateException(e); }
        surface.getHolder().addCallback(this);
    }

    @Override public void surfaceCreated(SurfaceHolder surface) { holder = surface; }
    @Override public void surfaceChanged(SurfaceHolder surface, int format, int w, int h) {
        if (active) {
            if (w != width || h != height) throw new IllegalStateException("surface resized");
            return;
        }
        if (w != getIntent().getIntExtra("width", 640) || h != getIntent().getIntExtra("height", 360))
            throw new IllegalStateException("requested surface was not allocated");
        width = w;
        height = h;
        if (run == 0) begin();
    }
    @Override public void surfaceDestroyed(SurfaceHolder surface) {
        Choreographer.getInstance().removeFrameCallback(this);
        if (active) finishRun();
        active = false;
        try { output.close(); } catch (IOException e) { throw new IllegalStateException(e); }
    }

    private int mode() { return mode; }
    private boolean live() { return run % 2 != 0; }

    private void begin() {
        int status = open(run / 2, width, height, live());
        if (status != 0) throw new IllegalStateException("open " + status);
        active = true;
        data = records().order(ByteOrder.nativeOrder());
        tick = 0;
        previous = 0;
        samples = new JSONArray();
        title.setVisibility(mode() == 2 ? TextView.GONE : TextView.VISIBLE);
        Choreographer.getInstance().postFrameCallback(this);
    }

    private int channel(int offset) { return Math.round(data.getFloat(offset) * 255); }

    private void draw(Canvas canvas, int count, String text) {
        hardware = canvas.isHardwareAccelerated();
        if (hardware != (mode() != 0)) throw new IllegalStateException("unexpected Canvas");
        paint.setStrokeCap(Paint.Cap.ROUND);
        for (int i = 0; i < count; ++i) {
            int p = i * 128;
            float x = data.getFloat(p), y = data.getFloat(p+4);
            float w = data.getFloat(p+8), h = data.getFloat(p+12);
            paint.setARGB(channel(p+44), channel(p+32), channel(p+36), channel(p+40));
            int kind = data.getInt(p+112);
            if (kind == 0) {
                float r = data.getFloat(p+16);
                canvas.drawRoundRect(x, y, x+w, y+h, r, r, paint);
            } else if (kind == 4) {
                paint.setStrokeWidth(data.getFloat(p+96));
                canvas.drawLine(x, y, w, h, paint);
            } else throw new IllegalStateException("unhandled primitive");
        }
        if (mode() == 2) {
            paint.setTextSize(30);
            paint.setColor(Color.WHITE);
            canvas.drawText(text, 12, 40, paint);
        } else title.setText(text);
    }

    @Override public void doFrame(long frameTime) {
        if (!active) return;
        try {
            long start = System.nanoTime();
            boolean prefetch = staged && live() && tick % 64 == 0;
            if (prefetch && stage() != 0) throw new IllegalStateException("staging failed");
            long launched = prefetch ? System.nanoTime() - start : 0;
            boolean offer = live() && tick % 64 == 32;
            if (offer) {
                int result = exchange();
                if (result != 0) throw new IllegalStateException("exchange " + result + " at tick " + tick);
            }
            long ready = System.nanoTime();
            int count = step(tick);
            int expected = live() ? 1 + (tick + 32) / 64 : 1;
            if (count < 501 || count > 4096 || generation() != expected || calls() != tick + 1)
                throw new IllegalStateException("session state at " + tick);
            String name = label();
            if (offer && name.equals(lastLabel)) throw new IllegalStateException("unchanged label");
            lastLabel = name;
            String text = name + "   " + metric();
            long prepared = System.nanoTime();
            Canvas canvas = mode() == 0 ? holder.lockCanvas() : holder.lockHardwareCanvas();
            if (canvas == null) throw new IllegalStateException("surface lost");
            try { draw(canvas, count, text); }
            finally { holder.unlockCanvasAndPost(canvas); }
            long posted = System.nanoTime();
            samples.put(new JSONArray().put(tick).put(expected).put(count)
                .put(previous == 0 ? 0 : frameTime - previous).put(start - frameTime)
                .put(offer ? ready - start : 0).put(prepared - ready).put(posted - prepared)
                .put(posted - frameTime).put(offer ? name : "").put(launched)
                .put(offer ? transferMs() : 0.0));
            previous = frameTime;
            if (++tick < 256) {
                Choreographer.getInstance().postFrameCallback(this);
                return;
            }
            active = false;
            if (finishRun() != 0) throw new IllegalStateException("delivery did not finish");
            output.write(new JSONObject().put("scene", run / 2).put("mode", mode()).put("live", live())
                .put("delivery", live() ? (staged ? "staged" : "blocking") : "control")
                .put("viewportWidth", getWindow().getDecorView().getWidth())
                .put("viewportHeight", getWindow().getDecorView().getHeight())
                .put("width", width).put("height", height).put("hardwareCanvas", hardware)
                .put("samples", samples).toString());
            output.newLine();
            output.flush();
            if (++run < 4) begin();
            else output.close();
        } catch (Exception e) { throw new IllegalStateException(e); }
    }
}
