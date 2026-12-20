package com.burin.ui;

import android.app.Activity;
import android.os.Bundle;
import android.view.KeyEvent;
import android.view.View;
import android.view.ViewGroup;
import android.view.accessibility.AccessibilityNodeInfo;
import android.widget.AdapterView;
import android.widget.EditText;
import android.widget.Spinner;
import android.widget.TextView;

/**
 * Use the Android choices smoke project with JDK 17, Zig 0.17.1, NDK and an API 35
 * x86_64 AVD. Set MAIN to the absolute app/src/main path and ANDROID_NDK_HOME
 * to the NDK root. From the repository root on Linux run
 *
 * zig build components -j2 -Dtarget=x86_64-linux-android -Doptimize=ReleaseSmall \
 *     -Dsluice=false -Dcomponent-app=tests/components_android_choices.zig
 * mkdir -p "$MAIN/jniLibs/x86_64" "$MAIN/java/com/burin/ui"
 * "$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/linux-x86_64/bin/x86_64-linux-android30-clang" \
 *     -std=c11 -fPIC -shared -Wl,-z,defs -Iinclude hosts/android/burin_components_jni.c \
 *     zig-out/lib/libburin-components.a -lm -o "$MAIN/jniLibs/x86_64/libburinui.so"
 * cp hosts/android/BurinComponents.java tests/AndroidChoiceCommandsSmoke.java "$MAIN/java/com/burin/ui/"
 *
 * Declare com.burin.ui.AndroidChoiceCommandsSmoke as an exported activity.
 * In the smoke project run ./gradlew --max-workers=2 :app:installDebug, then
 * adb shell am start -S -W -n "$APPLICATION_ID/com.burin.ui.AndroidChoiceCommandsSmoke"
 * adb logcat -d -s BurinSmoke:I AndroidRuntime:E
 */
public final class AndroidChoiceCommandsSmoke extends Activity {
    static { System.loadLibrary("burinui"); }

    private BurinComponents root;
    private String submitted;

    private TextView find(View view, String label) {
        if (view instanceof TextView && label.contentEquals(((TextView)view).getText()))
            return (TextView)view;
        if (view instanceof ViewGroup) {
            ViewGroup group = (ViewGroup)view;
            for (int i = 0; i < group.getChildCount(); i++) {
                TextView hit = find(group.getChildAt(i), label);
                if (hit != null) return hit;
            }
        }
        return null;
    }

    private View field(String label) {
        return root.findViewById(find(root, label).getLabelFor());
    }

    private int settle(int dp) {
        int width = Math.round(dp * getResources().getDisplayMetrics().density);
        for (int pass = 0; pass < 3; pass++) {
            root.measure(View.MeasureSpec.makeMeasureSpec(width, View.MeasureSpec.EXACTLY),
                    View.MeasureSpec.makeMeasureSpec(240, View.MeasureSpec.EXACTLY));
            root.layout(0, 0, width, 240);
            if (!root.getViewTreeObserver().dispatchOnPreDraw()) return pass;
        }
        throw new AssertionError("unstable viewport at " + dp);
    }

    private void save(String expected) {
        submitted = null;
        find(root, "Save").performClick();
        if (!expected.equals(submitted)) throw new AssertionError("submitted " + submitted);
    }

    private void checkDraft(EditText note) {
        if (field("Note") != note || !note.hasFocus() || !"draft".contentEquals(note.getText())
                || note.getSelectionStart() != 1 || note.getSelectionEnd() != 3)
            throw new AssertionError("editor replaced or selection lost");
    }

    private void checkDisclosure(boolean open) {
        AccessibilityNodeInfo details = find(root, "Details").createAccessibilityNodeInfo();
        AccessibilityNodeInfo save = find(root, "Save").createAccessibilityNodeInfo();
        int expand = AccessibilityNodeInfo.ACTION_EXPAND;
        int collapse = AccessibilityNodeInfo.ACTION_COLLAPSE;
        if (!details.isCheckable() || details.isChecked() != open
                || (details.getActions() & (expand | collapse)) != (open ? collapse : expand)
                || save.isCheckable() || (save.getActions() & (expand | collapse)) != 0)
            throw new AssertionError("disclosure accessibility open=" + open);
    }

    private void toggle(EditText note, boolean open) {
        // The editor owns shortcuts. Activate the first palette result instead.
        find(root, "Commands").performClick();
        if (!root.dispatchKeyEvent(new KeyEvent(KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_ENTER)))
            throw new AssertionError("palette activation");
        settle(800);
        if ((find(root, "Expanded content") != null) != open)
            throw new AssertionError("expected details open=" + open);
        checkDisclosure(open);
        checkDraft(note);
    }

    private void checkFocusedDisclosure(TextView details, EditText note, boolean open, String draft) {
        if (find(root, "Details") != details || root.findFocus() != details
                || !details.isAttachedToWindow() || !details.hasFocus())
            throw new AssertionError("focused disclosure replaced or blurred");
        if ((find(root, "Expanded content") != null) != open)
            throw new AssertionError("keyboard disclosure open=" + open);
        checkDisclosure(open);
        if (field("Note") != note || !draft.contentEquals(note.getText()))
            throw new AssertionError("following editor replaced or edit lost");
    }

    private void pressEnter() {
        if (!root.dispatchKeyEvent(new KeyEvent(KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_ENTER))
                || !root.dispatchKeyEvent(new KeyEvent(KeyEvent.ACTION_UP, KeyEvent.KEYCODE_ENTER)))
            throw new AssertionError("disclosure Enter");
        settle(800);
    }

    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        root = new BurinComponents(this, (kind, path, body) -> {
            if (kind != 3 || !"/save".equals(path)) throw new AssertionError(path);
            submitted = body;
        });
        setContentView(root);
        root.post(this::verify);
    }

    // Hold the callback until the spinner has left the projection. At 400dp
    // B fits. At 800dp the same change must be refused before the resize.
    private void hidePendingSelection(int width, int accepted) {
        settle(width);
        Spinner old = (Spinner)field("Sort");
        AdapterView.OnItemSelectedListener delayed = old.getOnItemSelectedListener();
        old.setOnItemSelectedListener(null);
        old.setSelection(1);
        if (old.getSelectedItemPosition() != 1) throw new AssertionError("pending setup");
        settle(320);
        if (old.isAttachedToWindow() || find(root, "Sort") != null)
            throw new AssertionError("spinner still mounted");
        if (old.getSelectedItemPosition() != accepted)
            throw new AssertionError("pending choice not resolved on its original projection");
        settle(400);
        Spinner current = (Spinner)field("Sort");
        if (current == old || current.getSelectedItemPosition() != accepted)
            throw new AssertionError("pending choice lost on hide and reveal");
        // A late callback from the retired widget cannot edit the new one.
        old.setSelection(1 - accepted);
        delayed.onItemSelected(old, null, 1 - accepted, 1 - accepted);
        save("sort=" + (accepted == 1 ? "b" : "a") + "&note=collapsed&action=save");
    }

    private void verify() {
        View outside = new View(this);
        outside.setFocusableInTouchMode(true);
        addContentView(outside, new ViewGroup.LayoutParams(1, 1));
        if (!outside.requestFocus()) throw new AssertionError("outside focus");
        settle(400);
        Spinner sort = (Spinner)field("Sort");
        if (sort.getSelectedItemPosition() != 0 || find(root, "Wide") != null)
            throw new AssertionError("initial selection or viewport");
        save("sort=a&note=&action=save");
        // Save in the same dispatch, before Spinner delivers onItemSelected.
        sort.setSelection(1);
        save("sort=b&note=&action=save");
        sort.setSelection(0);
        save("sort=a&note=&action=save");
        // The shortcut must cycle from the pending B, landing back on A.
        sort.setSelection(1);
        if (!root.dispatchKeyEvent(new KeyEvent(0, 0, KeyEvent.ACTION_DOWN,
                KeyEvent.KEYCODE_J, 0, KeyEvent.META_CTRL_ON)))
            throw new AssertionError("pending Ctrl+J");
        root.dispatchKeyEvent(new KeyEvent(0, 0, KeyEvent.ACTION_UP,
                KeyEvent.KEYCODE_J, 0, KeyEvent.META_CTRL_ON));
        if (sort.getSelectedItemPosition() != 0) throw new AssertionError("command used stale row");
        save("sort=a&note=&action=save");
        root.scrollTo(0, 40);
        if (root.getScrollY() != 40) throw new AssertionError("short fixture");
        if (!root.dispatchKeyEvent(new KeyEvent(0, 0, KeyEvent.ACTION_DOWN,
                KeyEvent.KEYCODE_J, 0, KeyEvent.META_CTRL_ON)))
            throw new AssertionError("Ctrl+J");
        settle(400);
        if (!outside.hasFocus() || root.getScrollY() != 40) throw new AssertionError("command scroll");
        if (field("Sort") != sort || sort.getSelectedItemPosition() != 1)
            throw new AssertionError("command did not update spinner");
        // A delayed notification for the old row cannot undo the command.
        sort.getOnItemSelectedListener().onItemSelected(sort, null, 0, 0);
        save("sort=b&note=&action=save");

        EditText note = (EditText)field("Note");
        note.setText("draft");
        if (!note.requestFocus()) throw new AssertionError("note focus");
        note.setSelection(1, 3);
        if (settle(800) != 0 || find(root, "Wide") != null || settle(800) != 0)
            throw new AssertionError("oversized projection was not refused");
        // Deliver the current row synchronously while the refused width is mounted.
        sort.setSelection(0);
        sort.getOnItemSelectedListener().onItemSelected(sort, null, 0, 0);
        if (settle(800) != 1 || find(root, "Wide") == null || settle(800) != 0
                || field("Sort") != sort || sort.getSelectedItemPosition() != 0)
            throw new AssertionError("shorter option did not unblock exactly one reflow");
        checkDraft(note);
        save("sort=a&note=draft&action=save");

        // B cannot fit the now-mounted wide tree. Refuse this Save and restore A.
        submitted = null;
        sort.setSelection(1);
        find(root, "Save").performClick();
        if (submitted != null || sort.getSelectedItemPosition() != 0)
            throw new AssertionError("refused selection submitted or not restored");
        save("sort=a&note=draft&action=save");
        checkDisclosure(false);
        if (find(root, "Expanded content") != null) throw new AssertionError("initially open");
        // A refused pending row must also stop a command targeting another control.
        find(root, "Commands").performClick();
        sort.setSelection(1);
        if (!root.dispatchKeyEvent(new KeyEvent(KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_ENTER)))
            throw new AssertionError("palette activation with pending row");
        settle(800);
        if (sort.getSelectedItemPosition() != 0 || find(root, "Expanded content") != null)
            throw new AssertionError("refused selection allowed command");
        checkDisclosure(false);
        checkDraft(note);
        toggle(note, true);
        toggle(note, false);
        for (int action : new int[]{AccessibilityNodeInfo.ACTION_EXPAND, AccessibilityNodeInfo.ACTION_COLLAPSE}) {
            if (!find(root, "Details").performAccessibilityAction(action, null))
                throw new AssertionError("disclosure action");
            settle(800);
            boolean open = action == AccessibilityNodeInfo.ACTION_EXPAND;
            checkDisclosure(open);
            if ((find(root, "Expanded content") != null) != open)
                throw new AssertionError("accessibility toggle");
            checkDraft(note);
        }
        save("sort=a&note=draft&action=save");
        // Leave touch mode so Enter reaches the native focused button.
        TextView details = find(root, "Details");
        if (!details.requestFocusFromTouch()) throw new AssertionError("Details focus");
        checkFocusedDisclosure(details, note, false, "draft");
        pressEnter();
        checkFocusedDisclosure(details, note, true, "draft");
        note.setText("expanded");
        checkFocusedDisclosure(details, note, true, "expanded");
        pressEnter();
        checkFocusedDisclosure(details, note, false, "expanded");
        save("sort=a&note=expanded&action=save");
        if (!note.requestFocus()) throw new AssertionError("following editor focus");
        note.setText("collapsed");
        save("sort=a&note=collapsed&action=save");
        hidePendingSelection(800, 0);
        hidePendingSelection(400, 1);
        android.util.Log.i("BurinSmoke", "Android choice commands and disclosure passed");
        finish();
    }
}
