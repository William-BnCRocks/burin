package com.burin.ui;

import android.app.Activity;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.graphics.drawable.RippleDrawable;
import android.view.View;
import android.view.ViewGroup;
import android.view.accessibility.AccessibilityNodeInfo;
import android.view.inputmethod.BaseInputConnection;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.InputConnection;
import android.widget.EditText;
import android.widget.TextView;

import java.lang.reflect.Method;
import java.util.Arrays;

import static java.nio.charset.StandardCharsets.UTF_8;

/** Emulator test activity. Package with the Postmark JNI library as libburinui.so. */
public final class ComponentSmoke extends Activity {
    static { System.loadLibrary("burinui"); }
    private String submitted;
    private BurinComponents root;
    private EditText priorEditor;

    private static View find(View view, String label) {
        if (label == null && view instanceof EditText) return view;
        if (view instanceof TextView && ((TextView)view).getText().toString().equals(label)) return view;
        if (view instanceof ViewGroup) {
            ViewGroup group = (ViewGroup)view;
            for (int i = 0; i < group.getChildCount(); i++) {
                View hit = find(group.getChildAt(i), label);
                if (hit != null) return hit;
            }
        }
        return null;
    }

    private EditText editor() { return (EditText)find(root, null); }

    private void expectSubmission(String encoded) {
        submitted = null;
        find(root, "Send").performClick();
        if (!("body=" + encoded + "&intent=send").equals(submitted))
            throw new AssertionError("submission: " + submitted);
    }

    private void navigate() {
        EditText field = editor();
        field.setShowSoftInputOnFocus(false);
        field.requestFocus();
        InputConnection input = field.onCreateInputConnection(new EditorInfo());
        input.setSelection(0, field.length());
        input.commitText("Blue & ", 1);
        input.setComposingText("green", 1);
        AccessibilityNodeInfo before = field.createAccessibilityNodeInfo();
        find(root, "Sent").performClick();
        if (find(root, "Re: Winter issue") == null || find(root, "December dispatch") != null)
            throw new AssertionError("page content");
        if (field != editor() || !field.hasFocus() || field.getSelectionStart() != 12 ||
                field.getSelectionEnd() != 12 || !before.equals(field.createAccessibilityNodeInfo()) ||
                BaseInputConnection.getComposingSpanStart(field.getText()) != 7 ||
                BaseInputConnection.getComposingSpanEnd(field.getText()) != 12)
            throw new AssertionError("navigation interrupted the editor");
        input.commitText("gold", 1);
        if (!"Blue & gold".contentEquals(field.getText())) throw new AssertionError("IME commit");
        View send = find(root, "Send");
        RippleDrawable ripple = (RippleDrawable)send.getBackground();
        GradientDrawable shape = (GradientDrawable)ripple.getDrawable(0);
        if (shape.getColor().getDefaultColor() != 0xff143f3f ||
                shape.getCornerRadius() != Math.round(14 * getResources().getDisplayMetrics().density))
            throw new AssertionError("stamp style");
        expectSubmission("Blue+%26+gold");
        rejectedEditSurvivesFonts(field);

        // Simulate an independent model edit via the real JNI binding. Postmark's body id is 4.
        try {
            Method edit = BurinComponents.class.getDeclaredMethod("edit", int.class, byte[].class);
            edit.setAccessible(true);
            if (!(boolean)edit.invoke(null, 4, "changed".getBytes(UTF_8)))
                throw new AssertionError("model edit");
        } catch (ReflectiveOperationException e) {
            throw new AssertionError(e);
        }
        find(root, "Inbox").performClick();
        if (editor() == field || !"changed".contentEquals(editor().getText()))
            throw new AssertionError("stale model value");
        field.setText("late");
        expectSubmission("changed");
        priorEditor = editor();
        recreate();
    }

    // A 4097-byte value exceeds the model's limit. Registering a font must not replace the
    // rejected editor, and correcting it must unblock submission.
    private void rejectedEditSurvivesFonts(EditText field) {
        char[] chars = new char[4097];
        Arrays.fill(chars, 'x');
        String oversized = new String(chars);
        field.setText(oversized);
        field.setSelection(10, 20);
        if (field.getError() == null) throw new AssertionError("oversized edit accepted");
        root.registerFont("serif", Typeface.SERIF);
        root.registerFont("serif", Typeface.SERIF);
        if (field != editor() || !field.isAttachedToWindow() || !oversized.contentEquals(field.getText()) ||
                field.getSelectionStart() != 10 || field.getSelectionEnd() != 20 || field.getError() == null)
            throw new AssertionError("font registration replaced the rejected editor");
        submitted = null;
        find(root, "Send").performClick();
        if (submitted != null) throw new AssertionError("rejected edit submitted");
        field.setText("Blue & gold");
        if (field.getError() != null) throw new AssertionError("corrected edit still rejected");
        root.registerFont("serif", null);
        if (field != editor()) throw new AssertionError("font removal replaced the editor");
        expectSubmission("Blue+%26+gold");
    }

    @Override public Object onRetainNonConfigurationInstance() { return priorEditor; }

    @Override public void onCreate(android.os.Bundle state) {
        super.onCreate(state);
        EditText detached = (EditText)getLastNonConfigurationInstance();
        if (state != null && detached == null) throw new AssertionError("missing prior Activity");
        root = new BurinComponents(this, (kind, path, body) -> {
            if (kind == 3 && "/messages".equals(path)) submitted = body;
        });
        setContentView(root);
        root.post(() -> {
            if (detached == null) {
                navigate();
                return;
            }
            if (detached.isAttachedToWindow()) throw new AssertionError("old Activity still attached");
            detached.setText("late");
            expectSubmission("changed");
            android.util.Log.i("BurinSmoke", "Android palette, navigation and submission passed");
        });
    }
}
