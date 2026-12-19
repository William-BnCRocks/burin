package com.burin.ui;

import android.app.Activity;
import android.os.Bundle;
import android.view.KeyEvent;
import android.view.View;
import android.view.ViewGroup;
import android.widget.EditText;
import android.widget.TextView;

/** Package with tests/android_draft_navigation.zig as libburinui.so. */
public final class AndroidDraftNavigationSmoke extends Activity {
    static { System.loadLibrary("burinui"); }

    private BurinComponents root;
    private String submitted;

    private View find(View view, String label) {
        if (label == null && view instanceof EditText) return view;
        if (label != null && view instanceof TextView && label.contentEquals(((TextView)view).getText()))
            return view;
        if (view instanceof ViewGroup) {
            ViewGroup group = (ViewGroup)view;
            for (int i = 0; i < group.getChildCount(); i++) {
                View result = find(group.getChildAt(i), label);
                if (result != null) return result;
            }
        }
        return null;
    }

    private void size(int dp) {
        int width = Math.round(dp * getResources().getDisplayMetrics().density);
        for (int pass = 0; pass < 3; pass++) {
            root.measure(View.MeasureSpec.makeMeasureSpec(width, View.MeasureSpec.EXACTLY),
                    View.MeasureSpec.makeMeasureSpec(2000, View.MeasureSpec.EXACTLY));
            root.layout(0, 0, width, 2000);
            if (!root.getViewTreeObserver().dispatchOnPreDraw()) return;
        }
        throw new AssertionError("viewport did not settle");
    }

    private void click(String label) {
        View button = find(root, label);
        if (button == null || !button.performClick()) throw new AssertionError(label);
    }

    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        root = new BurinComponents(this, (kind, path, body) -> submitted = body);
        setContentView(root);
        root.post(() -> {
            size(800);
            EditText note = (EditText)find(root, null);
            note.setText("saved");
            note.setText("a\nb");
            if (note.getError() == null) throw new AssertionError("expected refusal");
            size(400);
            if (find(root, null) != null) throw new AssertionError("note still visible");
            if (!root.dispatchKeyEvent(new KeyEvent(0, 0, KeyEvent.ACTION_DOWN,
                    KeyEvent.KEYCODE_J, 0, KeyEvent.META_CTRL_ON)))
                throw new AssertionError("Home shortcut");
            click("Save");
            if (submitted != null) throw new AssertionError("stale submit " + submitted);
            size(800);
            if (find(root, null) != note || !"a\nb".contentEquals(note.getText()) || note.getError() == null)
                throw new AssertionError("lost refused note");

            size(400);
            click("Archive");
            if (find(root, "Past entries") == null) throw new AssertionError("archive");
            click("Home");
            click("Save");
            if (!"note=saved&action=save".equals(submitted)) throw new AssertionError("submit " + submitted);
            size(800);
            EditText fresh = (EditText)find(root, null);
            if (fresh == note || !"saved".contentEquals(fresh.getText()) || fresh.getError() != null)
                throw new AssertionError("obsolete draft after navigation");
            android.util.Log.i("BurinSmoke", "Android draft navigation passed");
            finish();
        });
    }
}
