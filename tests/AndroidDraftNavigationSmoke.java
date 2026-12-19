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

    // Navigation clears passwords even when the destination is the current page.
    // Look up the mounted editor again because the cleared field may be remounted.
    private EditText pin() {
        View caption = find(root, "PIN");
        if (caption == null) throw new AssertionError("missing PIN");
        return root.findViewById(caption.getLabelFor());
    }

    private void enterPin() {
        EditText field = pin();
        field.setText("1234");
        if (field.getError() != null || field.length() != 4) throw new AssertionError("PIN edit");
    }

    private void retryWidth(boolean returnToWide) {
        size(800);
        EditText query = (EditText)find(root, null);
        query.setShowSoftInputOnFocus(false);
        if (!query.requestFocus()) throw new AssertionError("query focus");
        query.setText(new String(new char[4096]).replace('\0', 'x'));
        if (query.getError() != null) throw new AssertionError("wide edit refused");
        size(400);
        if (find(root, "Apply") != null || find(root, null) != query)
            throw new AssertionError("oversized narrow projection");
        if (returnToWide) size(800);
        query.setText("short");
        query.setSelection(1, 4);
        size(400);
        if (find(root, "Apply") == null || find(root, null) != query || query.getError() != null
                || !query.hasFocus() || query.getSelectionStart() != 1 || query.getSelectionEnd() != 4)
            throw new AssertionError("retry after shortening query, returned wide: " + returnToWide);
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
            if (note.isAttachedToWindow() || find(root, "Note") != null)
                throw new AssertionError("note still visible");
            enterPin();
            if (!root.dispatchKeyEvent(new KeyEvent(0, 0, KeyEvent.ACTION_DOWN,
                    KeyEvent.KEYCODE_J, 0, KeyEvent.META_CTRL_ON)))
                throw new AssertionError("Home shortcut");
            if (pin().length() != 0) throw new AssertionError("Home shortcut did not navigate");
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

            fresh.setText("a\nb");
            if (fresh.getError() == null) throw new AssertionError("expected refusal before alias");
            size(400);
            if (fresh.isAttachedToWindow() || find(root, "Note") != null)
                throw new AssertionError("note visible before alias");
            submitted = null;
            for (String link : new String[] { "Index", "Home" }) {
                enterPin();
                click(link);
                if (pin().length() != 0) throw new AssertionError(link + " did not navigate");
                click("Save");
                if (submitted != null) throw new AssertionError(link + " submitted " + submitted);
            }
            size(800);
            if (find(root, null) != fresh || !"a\nb".contentEquals(fresh.getText()) || fresh.getError() == null)
                throw new AssertionError("lost refused note after alias");
            fresh.setText("corrected");
            click("Save");
            if (!"note=corrected&action=save".equals(submitted))
                throw new AssertionError("corrected submit " + submitted);

            click("Archive");
            retryWidth(true);
            retryWidth(false);
            click("Home");
            android.util.Log.i("BurinSmoke", "Android draft navigation passed");
            finish();
        });
    }
}
