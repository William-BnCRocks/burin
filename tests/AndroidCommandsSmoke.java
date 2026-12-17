package com.burin.ui;

import android.app.Activity;
import android.os.Bundle;
import android.view.KeyEvent;
import android.view.View;
import android.view.ViewGroup;
import android.widget.EditText;
import android.widget.PopupWindow;
import android.widget.RadioButton;
import android.widget.TextView;

/** Run on the activity thread with examples/commands.zig linked into libburinui.so. */
public final class AndroidCommandsSmoke extends Activity {
    static { System.loadLibrary("burinui"); }

    private BurinComponents root;

    private static Object field(Object owner, String name) {
        try {
            java.lang.reflect.Field f = owner.getClass().getDeclaredField(name);
            f.setAccessible(true);
            return f.get(owner);
        } catch (ReflectiveOperationException e) {
            throw new AssertionError(e);
        }
    }

    private View panel(String name) {
        PopupWindow window = (PopupWindow)field(field(root, "commands"), name);
        return window == null ? null : window.getContentView();
    }

    private static TextView find(View view, String label) {
        if (label == null && view instanceof EditText) return (EditText)view;
        if (label != null && view instanceof TextView &&
                ((TextView)view).getText().toString().startsWith(label)) return (TextView)view;
        if (view instanceof ViewGroup) {
            ViewGroup group = (ViewGroup)view;
            for (int i = 0; i < group.getChildCount(); i++) {
                TextView match = find(group.getChildAt(i), label);
                if (match != null) return match;
            }
        }
        return null;
    }

    private static void key(View target, int code, int modifiers) {
        KeyEvent down = new KeyEvent(0, 0, KeyEvent.ACTION_DOWN, code, 0, modifiers);
        if (!target.dispatchKeyEvent(down)) throw new AssertionError("unhandled key " + code);
    }

    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        root = new BurinComponents(this, (kind, path, body) -> { throw new AssertionError(path); });
        setContentView(root);
        root.post(() -> {
            KeyEvent repeat = new KeyEvent(0, 0, KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_K, 1,
                    KeyEvent.META_CTRL_ON);
            root.dispatchKeyEvent(repeat);
            if (panel("popup") != null) throw new AssertionError("repeat");
            EditText note = (EditText)find(root, null);
            note.requestFocus();
            note.setText("my draft");
            note.setSelection(2, 5);
            root.dispatchKeyEvent(new KeyEvent(0, 0, KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_K, 0,
                    KeyEvent.META_CTRL_ON));
            if (panel("popup") != null) throw new AssertionError("editable shortcut");
            find(root, "Commands").performClick();
            root.post(this::search);
        });
    }

    private void search() {
        View overlay = panel("popup");
        TextView disabled = find(overlay, "Unavailable");
        if (disabled == null || disabled.isEnabled()) throw new AssertionError("disabled action");
        EditText query = (EditText)find(overlay, null);
        key(overlay, KeyEvent.KEYCODE_DPAD_DOWN, 0);
        if (!((RadioButton)find(overlay, "Show details")).isChecked())
            throw new AssertionError("keyboard selection");
        query.setText("世界");
        if (find(overlay, "Show details") != null) throw new AssertionError("UTF-8 filter");
        query.setText("archive");
        if (find(overlay, "Open archive") == null || find(overlay, "Show details") != null
                || find(overlay, null) != query) throw new AssertionError("live search");
        query.append(new String(new char[100]).replace('\0', '界'));
        if (!"archive".contentEquals(query.getText())) throw new AssertionError("UTF-8 limit");
        key(overlay, KeyEvent.KEYCODE_ESCAPE, 0);
        if (panel("popup") != null) throw new AssertionError("Escape");
        EditText note = (EditText)find(root, null);
        if (!note.hasFocus() || note.getSelectionStart() != 2 || note.getSelectionEnd() != 5)
            throw new AssertionError("editor restoration");
        TextView launcher = find(root, "Commands");
        launcher.setFocusableInTouchMode(true);
        launcher.requestFocus();
        key(root, KeyEvent.KEYCODE_D, KeyEvent.META_CTRL_ON);
        root.post(this::details);
    }

    private void details() {
        View overlay = panel("popup");
        if (find(overlay, "Saved locally.") == null) throw new AssertionError("popover");
        find(overlay, "Send notice").performClick();
        root.post(() -> {
            if (find(panel("notice"), "Saved") == null) throw new AssertionError("toast");
            root.postDelayed(() -> {
                if (panel("notice") != null) throw new AssertionError("timeout");
                key(root, KeyEvent.KEYCODE_K, KeyEvent.META_CTRL_ON);
                root.post(() -> {
                    find(panel("popup"), "Open archive").performClick();
                    if (panel("popup") != null || !"/archive.html".equals(field(root, "pagePath")))
                        throw new AssertionError("navigation");
                    android.util.Log.i("BurinSmoke", "Android commands passed");
                    finish();
                });
            }, 3300);
        });
    }
}
