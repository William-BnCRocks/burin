package com.burin.ui;

import android.app.Activity;
import android.os.Bundle;
import android.view.View;
import android.view.ViewGroup;
import android.widget.Button;
import android.widget.TextView;

/** Package with examples/navigation.zig as libburinui.so. */
public final class AndroidNavigationSmoke extends Activity {
    static { System.loadLibrary("burinui"); }

    private BurinComponents root;

    private TextView find(View view, String label) {
        if (view instanceof TextView && label.contentEquals(((TextView)view).getText()))
            return (TextView)view;
        if (view instanceof ViewGroup) {
            ViewGroup group = (ViewGroup)view;
            for (int i = 0; i < group.getChildCount(); i++) {
                TextView match = find(group.getChildAt(i), label);
                if (match != null) return match;
            }
        }
        return null;
    }

    private void layout() {
        // Both routes must be long enough that a stale offset cannot be clamped away.
        root.measure(View.MeasureSpec.makeMeasureSpec(640, View.MeasureSpec.EXACTLY),
                View.MeasureSpec.makeMeasureSpec(240, View.MeasureSpec.EXACTLY));
        root.layout(0, 0, 640, 240);
    }

    private void navigate(String label, String destination, int expected) {
        root.scrollTo(0, 80);
        if (root.getScrollY() != 80) throw new AssertionError("short fixture");
        TextView button = find(root, label);
        if (!(button instanceof Button) || !button.performClick()) throw new AssertionError(label);
        layout();
        if (find(root, destination) == null || root.getScrollY() != expected)
            throw new AssertionError(label + " offset " + root.getScrollY());
    }

    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        root = new BurinComponents(this, (kind, path, body) -> {});
        setContentView(root);
        root.post(() -> {
            root.setFocusableInTouchMode(true);
            root.requestFocus();
            layout();
            navigate("Sent", "Re: Winter issue", 0);
            navigate("Sent", "Re: Winter issue", 80);
            navigate("Inbox", "First light, final proofs", 0);
            android.util.Log.i("BurinSmoke", "Android navigation offsets passed");
            finish();
        });
    }
}
