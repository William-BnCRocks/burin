package com.burin.ui;

import android.app.Activity;
import android.os.Bundle;
import android.view.KeyEvent;
import android.view.View;
import android.view.ViewGroup;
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
 * The full pass requires the integrated identified disclosure ABI.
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

    private void toggle(EditText note, boolean open) {
        // The editor owns shortcuts. Activate the first palette result instead.
        find(root, "Commands").performClick();
        if (!root.dispatchKeyEvent(new KeyEvent(KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_ENTER)))
            throw new AssertionError("palette activation");
        settle(800);
        if ((find(root, "Expanded content") != null) != open)
            throw new AssertionError("expected details open=" + open);
        checkDraft(note);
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

        if (find(root, "Legacy disclosure ABI") == null) {
            if (find(root, "Expanded content") != null) throw new AssertionError("initially open");
            toggle(note, true);
            toggle(note, false);
            save("sort=a&note=draft&action=save");
            android.util.Log.i("BurinSmoke", "Android choice commands and disclosure passed");
        } else {
            android.util.Log.w("BurinSmoke", "Select only passed, disclosure unavailable on legacy ABI");
        }
        finish();
    }
}
