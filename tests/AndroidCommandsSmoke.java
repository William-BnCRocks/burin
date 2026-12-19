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

    private static int remaining() { return modelGet(8); }

    // Stage the elapsed time the next key or click should report. Exercise
    // the normal host dispatch and Zig timer without sleeping between events.
    private static void stageElapsed(Object commands, long ms) {
        try {
            java.lang.reflect.Field f = commands.getClass().getDeclaredField("lastTick");
            f.setAccessible(true);
            f.setLong(commands, android.os.SystemClock.uptimeMillis() - ms);
        } catch (ReflectiveOperationException e) {
            throw new AssertionError(e);
        }
    }

    private static int modelGet(int kind) {
        try {
            java.lang.reflect.Method get = BurinComponents.class.getDeclaredMethod("commandGet", int.class, int.class);
            get.setAccessible(true);
            return (Integer)get.invoke(null, kind, 0);
        } catch (ReflectiveOperationException e) {
            throw new AssertionError(e);
        }
    }

    private static void modelFocus(int id) {
        try {
            java.lang.reflect.Method event = BurinComponents.class.getDeclaredMethod("commandEvent", int.class, int.class, byte[].class);
            event.setAccessible(true);
            event.invoke(null, 9, id, null);
        } catch (ReflectiveOperationException e) {
            throw new AssertionError(e);
        }
    }

    private void announcement(boolean fresh) {
        TextView message = (TextView)((ViewGroup)panel("notice")).getChildAt(0);
        int expected = !fresh ? View.ACCESSIBILITY_LIVE_REGION_NONE
                : modelGet(12) != 0 ? View.ACCESSIBILITY_LIVE_REGION_ASSERTIVE
                : View.ACCESSIBILITY_LIVE_REGION_POLITE;
        if (message.getAccessibilityLiveRegion() != expected)
            throw new AssertionError("announcement live region " + fresh);
        if (fresh) {
            try {
                java.lang.reflect.Method text = BurinComponents.class.getDeclaredMethod("commandText", int.class, int.class);
                text.setAccessible(true);
                String expectedText = new String((byte[])text.invoke(null, 7, 0), java.nio.charset.StandardCharsets.UTF_8);
                if (!expectedText.contentEquals(message.getContentDescription()))
                    throw new AssertionError("announcement text");
            } catch (ReflectiveOperationException e) {
                throw new AssertionError(e);
            }
        }
    }

    private View panel(String name) {
        PopupWindow window = (PopupWindow)field(field(root, "commands"), name);
        return window == null ? null : window.getContentView();
    }

    private static TextView find(View view, String label) {
        if (label == null && view instanceof EditText) return (EditText)view;
        if (label != null && view instanceof TextView && !(view instanceof EditText) &&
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

    // The opener is an ordinary tree control, never an injected host button.
    private TextView opener(int id) {
        TextView button = find(root, "Commands");
        Object slot = button == null ? null : button.getTag();
        if (slot == null || !"Slot".equals(slot.getClass().getSimpleName())
                || (Integer)field(slot, "id") != id)
            throw new AssertionError("palette button " + id);
        return button;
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
            // Native focus changed without updating the old Zig opener.
            modelFocus(2);
            opener(4).performClick();
            if (panel("popup") == null || modelGet(9) != 4) throw new AssertionError("palette button");
            root.post(() -> activateSelected(KeyEvent.KEYCODE_DPAD_CENTER));

        });
    }

    private void activateSelected(int activation) {
        View overlay = panel("popup");
        RadioButton first = (RadioButton)find(overlay, "Open archive");
        first.setFocusableInTouchMode(true);
        if (!first.requestFocus()) throw new AssertionError("initial row focus");
        key(overlay, KeyEvent.KEYCODE_DPAD_DOWN, 0);
        RadioButton selected = (RadioButton)find(overlay, "Show details");
        if (!selected.isChecked() || !selected.hasFocus())
            throw new AssertionError("DPAD checked row must own native focus");
        key(overlay, activation, 0);
        overlay.dispatchKeyEvent(new KeyEvent(KeyEvent.ACTION_UP, activation));
        // Native DPAD_CENTER posts the focused button's click on key-up.
        root.postDelayed(() -> {
            View details = panel("popup");
            if (details == null || find(details, "Saved locally.") == null)
                throw new AssertionError("wrong command activated by " + activation);
            key(details, KeyEvent.KEYCODE_ESCAPE, 0);
            EditText note = (EditText)find(root, null);
            note.requestFocus();
            note.setSelection(2, 5);
            find(root, "Commands").performClick();
            if (activation == KeyEvent.KEYCODE_DPAD_CENTER)
                root.post(() -> activateSelected(KeyEvent.KEYCODE_ENTER));
            else root.post(this::search);
        }, 150);
    }

    private void search() {
        View overlay = panel("popup");
        TextView disabled = find(overlay, "Unavailable");
        if (disabled == null || disabled.isEnabled()) throw new AssertionError("disabled action");
        EditText query = (EditText)find(overlay, null);
        key(overlay, KeyEvent.KEYCODE_DPAD_DOWN, 0);
        if (!query.hasFocus() || !((RadioButton)find(overlay, "Show details")).isChecked())
            throw new AssertionError("keyboard selection");
        query.setText("Unavailable");
        key(overlay, KeyEvent.KEYCODE_DPAD_DOWN, 0);
        RadioButton only = (RadioButton)find(overlay, "Unavailable");
        if (only.isEnabled() || only.isChecked() || only.hasFocus() || !query.hasFocus())
            throw new AssertionError("disabled-only search");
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
        key(root, KeyEvent.KEYCODE_N, KeyEvent.META_CTRL_ON);
        key(root, KeyEvent.KEYCODE_N, KeyEvent.META_CTRL_ON);
        launcher.performClick();
        if (panel("popup") == null || panel("notice") == null)
            throw new AssertionError("missing predecessor session");
        replaceRoot(true);
    }

    private void replaceRoot(boolean overlap) {
        BurinComponents old = root;
        ViewGroup parent = (ViewGroup)old.getParent();
        if (!overlap) parent.removeView(old);
        root = new BurinComponents(this, (kind, path, body) -> { throw new AssertionError(path); });
        parent.addView(root);
        root.post(() -> {
            if (panel("popup") != null || panel("notice") != null || remaining() != 0)
                throw new AssertionError("inherited command session");
            if (!"my draft".contentEquals(find(root, null).getText()))
                throw new AssertionError("lost draft");
            TextView launcher = find(root, "Commands");
            launcher.setFocusableInTouchMode(true);
            launcher.requestFocus();
            if (overlap) {
                Object previous = field(old, "commands");
                if (field(previous, "popup") != null || field(previous, "notice") != null)
                    throw new AssertionError("predecessor still showing commands");
                key(root, KeyEvent.KEYCODE_N, KeyEvent.META_CTRL_ON);
                parent.removeView(old);
                if (remaining() == 0) throw new AssertionError("late detach cleared successor");
                replaceRoot(false);
            } else {
                // The focused launcher is the app's palette button, so the
                // shortcut reports it as the opener instead of stale editor 3.
                if (!opener(4).hasFocus()) throw new AssertionError("launcher focus");
                modelFocus(3);
                key(root, KeyEvent.KEYCODE_D, KeyEvent.META_CTRL_ON);
                if (modelGet(9) != 4) throw new AssertionError("shortcut kept stale model focus");
                root.post(this::details);
            }
        });
    }

    private void details() {
        View overlay = panel("popup");
        if (find(overlay, "Saved locally.") == null) throw new AssertionError("popover");
        // The example has one enabled popover action. Exercise the Android
        // selection pass with that sole row disabled, then restore the fixture.
        RadioButton action = (RadioButton)find(overlay, "Send notice");
        action.setEnabled(false);
        key(overlay, KeyEvent.KEYCODE_DPAD_DOWN, 0);
        Object commands = field(root, "commands");
        if (action.isChecked() || !((View)field(commands, "close")).hasFocus())
            throw new AssertionError("disabled popover selection or focus");
        action.setEnabled(true);
        action.performClick();
        replaceNotice();
    }

    private void replaceNotice() {
        if (find(panel("notice"), "Saved") == null) throw new AssertionError("toast");
        announcement(true);
        int lifetime = remaining();
        Object commands = field(root, "commands");
        Object first = field(commands, "sequence");
        stageElapsed(commands, 150);
        key(root, KeyEvent.KEYCODE_N, KeyEvent.META_CTRL_ON);
        if (first.equals(field(commands, "sequence")) || remaining() != lifetime)
            throw new AssertionError("new notice lifetime");
        announcement(true);
        // A PopupWindow can exist before its button is attached. Exclude
        // window attachment time from this controlled 150 + 150 ms trace.
        root.removeCallbacks((Runnable)field(commands, "tick"));
        TextView message = find(panel("notice"), "Saved");
        message.post(() -> {
            if (!message.isAttachedToWindow()) throw new AssertionError("detached notice");
            stageElapsed(commands, 150);
            message.performClick();
            if (panel("notice") == null || !first.equals(field(commands, "sequence")))
                throw new AssertionError("first notice was not restored");
            announcement(false);
            if (remaining() <= 0 || remaining() > lifetime - 300)
                throw new AssertionError("restored notice lifetime");
            // Dismissal must have armed the real timer for the restored notice.
            root.postDelayed(this::navigate, 3300);
        });
    }

    private void escapeAttachedPalette() {
        View popup = panel("popup");
        if (popup == null || !popup.isAttachedToWindow()) throw new AssertionError("detached palette");
        key(popup, KeyEvent.KEYCODE_ESCAPE, 0);
    }

    private void navigate() {
        if (panel("notice") != null) throw new AssertionError("timeout");
        key(root, KeyEvent.KEYCODE_K, KeyEvent.META_CTRL_ON);
        root.post(() -> {
            find(panel("popup"), "Open archive").performClick();
            if (panel("popup") != null || !"/archive.html".equals(field(root, "pagePath")))
                throw new AssertionError("navigation");
            opener(5).performClick();
            if (panel("popup") == null || modelGet(9) != 5)
                throw new AssertionError("second palette button");
            // PopupWindow attaches its content on the next traversal. Send
            // Escape to that same live view, as a hardware keyboard would.
            panel("popup").post(this::closeArchivePalette);
        });
    }

    private void closeArchivePalette() {
        escapeAttachedPalette();
        if (panel("popup") != null) throw new AssertionError("second palette Escape");
        key(root, KeyEvent.KEYCODE_N, KeyEvent.META_CTRL_ON);
        if (panel("notice") == null) throw new AssertionError("archive notice");
        if (modelGet(11) != 1) throw new AssertionError("archive notice did not restart IDs");
        announcement(true);
        find(root, "Inbox").performClick();
        if (panel("notice") != null || !"/".equals(field(root, "pagePath")))
            throw new AssertionError("ordinary navigation kept stale notice");
        // Navigation resets the model even if no notice was currently visible.
        find(root, "Archive").performClick();
        find(root, "Inbox").performClick();
        find(root, "Commands").setFocusableInTouchMode(true);
        find(root, "Commands").requestFocus();
        key(root, KeyEvent.KEYCODE_N, KeyEvent.META_CTRL_ON);
        if (modelGet(11) != 1) throw new AssertionError("inbox notice did not reuse ID 1");
        announcement(true);
        // Open without keyboard focus inside Burin. clearFocus() alone can
        // refocus the first child on devices with hardware keyboards.
        View outside = new View(this);
        outside.setFocusableInTouchMode(true);
        addContentView(outside, new android.view.ViewGroup.LayoutParams(1, 1));
        if (!outside.requestFocus() || root.findFocus() != null)
            throw new AssertionError("failed to move focus outside the component tree");
        TextView touched = opener(4);
        touched.performClick();
        if (panel("popup") == null || modelGet(9) != 4)
            throw new AssertionError("touch palette button");
        panel("popup").post(() -> {
            touched.setVisibility(View.INVISIBLE);
            escapeAttachedPalette();
            if (panel("popup") != null || root.findFocus() != null || !outside.hasFocus())
                throw new AssertionError("touch close focused a hidden opener or descendant");
            touched.setVisibility(View.VISIBLE);
            rejectedDraft();
        });
    }

    // An overlong draft stays visible, refused and outside the model. The
    // app's palette button still opens the palette by touch and keyboard,
    // while links and chosen commands stay blocked until the draft fits.
    private void rejectedDraft() {
        EditText note = (EditText)find(root, null);
        String draft = new String(new char[4097]).replace('\0', 'x');
        note.requestFocus();
        note.setText(draft);
        note.setSelection(2, 5);
        android.view.inputmethod.BaseInputConnection.setComposingSpans(note.getText());
        refused(note, draft);
        opener(4).performClick();
        if (panel("popup") == null || modelGet(9) != 4)
            throw new AssertionError("touch palette button with a refused draft");
        if (android.view.inputmethod.BaseInputConnection.getComposingSpanStart(note.getText()) != 0)
            throw new AssertionError("palette button finished the composition");
        refused(note, draft);
        panel("popup").post(() -> {
            escapeAttachedPalette();
            if (panel("popup") != null || !note.hasFocus()
                    || note.getSelectionStart() != 2 || note.getSelectionEnd() != 5)
                throw new AssertionError("refused editor restoration");
            refused(note, draft);
            TextView launcher = opener(4);
            launcher.setFocusableInTouchMode(true);
            if (!launcher.requestFocus()) throw new AssertionError("launcher focus");
            root.dispatchKeyEvent(new KeyEvent(KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_ENTER));
            root.dispatchKeyEvent(new KeyEvent(KeyEvent.ACTION_UP, KeyEvent.KEYCODE_ENTER));
            if (panel("popup") == null || modelGet(9) != 4)
                throw new AssertionError("keyboard palette button with a refused draft");
            refused(note, draft);
            panel("popup").post(() -> {
                find(panel("popup"), "Open archive").performClick();
                if (panel("popup") != null || !"/".equals(field(root, "pagePath")))
                    throw new AssertionError("refused draft allowed a chosen command");
                refused(note, draft);
                find(root, "Archive").performClick();
                if (!"/".equals(field(root, "pagePath")) || !note.hasFocus())
                    throw new AssertionError("refused draft allowed a link");
                refused(note, draft);
                note.setText("my draft");
                if (note.getError() != null || ((java.util.Set<?>)field(root, "rejected")).contains(note))
                    throw new AssertionError("corrected draft stayed refused");
                find(root, "Archive").performClick();
                if (!"/archive.html".equals(field(root, "pagePath")))
                    throw new AssertionError("corrected draft still blocked a link");
                android.util.Log.i("BurinSmoke", "Android commands passed");
                finish();
            });
        });
    }

    private void refused(EditText note, String draft) {
        if (!draft.contentEquals(note.getText()) || note.getError() == null
                || !((java.util.Set<?>)field(root, "rejected")).contains(note) || find(root, null) != note)
            throw new AssertionError("refused draft changed");
    }
}
