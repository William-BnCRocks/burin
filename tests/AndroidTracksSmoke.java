package com.burin.ui;

import android.app.Activity;
import android.os.Bundle;
import android.view.View;
import android.view.ViewGroup;
import android.widget.ScrollView;
import java.util.ArrayList;

/** Package with examples/tracks.zig as libburinui.so. Run on the Activity thread. */
public final class AndroidTracksSmoke extends Activity {
    static { System.loadLibrary("burinui"); }

    private final ArrayList<ScrollView> panes = new ArrayList<>();
    private BurinComponents root;

    private void collect(ViewGroup group) {
        if (group instanceof ScrollView && group != root) panes.add((ScrollView)group);
        for (int i = 0; i < group.getChildCount(); i++) {
            View child = group.getChildAt(i);
            if (child instanceof ViewGroup) collect((ViewGroup)child);
        }
    }

    private int dp(int units) {
        return Math.round(units * getResources().getDisplayMetrics().density);
    }

    private void layout(int width, int height) {
        root.measure(View.MeasureSpec.makeMeasureSpec(dp(width), View.MeasureSpec.EXACTLY),
                View.MeasureSpec.makeMeasureSpec(dp(height), View.MeasureSpec.EXACTLY));
        root.layout(0, 0, dp(width), dp(height));
    }

    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        root = new BurinComponents(this, (kind, path, body) -> {});
        layout(1100, 480);
        collect(root);
        if (panes.size() != 3) throw new AssertionError("pane count");
        ScrollView rail = panes.get(0), queue = panes.get(1), detail = panes.get(2);
        if (rail.getWidth() != dp(180) || queue.getHeight() != dp(480)
                || Math.abs(detail.getWidth() - 2 * queue.getWidth()) > 2)
            throw new AssertionError("fixed, weighted or viewport track");
        queue.scrollTo(0, dp(60));
        detail.scrollTo(0, dp(120));
        if (queue.getScrollY() != dp(60) || detail.getScrollY() != dp(120)
                || root.getScrollY() != 0) throw new AssertionError("independent offsets");
        try {
            java.lang.reflect.Method rebuild = BurinComponents.class.getDeclaredMethod("rebuild");
            rebuild.setAccessible(true);
            rebuild.invoke(root);
        } catch (ReflectiveOperationException e) {
            throw new AssertionError(e);
        }
        panes.clear();
        collect(root);
        layout(1100, 320);
        if (panes.get(1) != queue || panes.get(2) != detail || detail.getScrollY() != dp(120)
                || queue.getHeight() != dp(320) || queue.getScrollY() != dp(60))
            throw new AssertionError("viewport resize");
        layout(699, 480);
        if (queue.getTop() < rail.getBottom() || detail.getTop() < queue.getBottom()
                || queue.canScrollVertically(1) || !root.canScrollVertically(1))
            throw new AssertionError("natural vertical flow");
        layout(700, 480);
        if (queue.getTop() != rail.getTop() || !queue.canScrollVertically(1))
            throw new AssertionError("breakpoint");
        android.util.Log.i("BurinSmoke", "Android tracks passed");
        finish();
    }
}
