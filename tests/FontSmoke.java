package com.burin.ui;

import android.app.Activity;
import android.graphics.Typeface;
import android.os.Bundle;
import android.view.View;
import android.view.ViewGroup;
import android.widget.TextView;
import java.util.Map;

/** Package with the tests/components_fonts.zig JNI library on API 30+. */
public final class FontSmoke extends Activity {
    static { System.loadLibrary("burinui"); }

    private static TextView find(View view, String label) {
        if (view instanceof TextView && label.contentEquals(((TextView)view).getText()))
            return (TextView)view;
        if (view instanceof ViewGroup) {
            ViewGroup group = (ViewGroup)view;
            for (int i = 0; i < group.getChildCount(); i++) {
                TextView found = find(group.getChildAt(i), label);
                if (found != null) return found;
            }
        }
        return null;
    }

    private static void expect(View root, String label, Typeface family) {
        TextView view = find(root, label);
        if (view == null || !Typeface.create(family, 400, false).equals(view.getTypeface()))
            throw new AssertionError("Unexpected font for " + label);
    }

    // A view registered while another owns the model applies its fonts when attached, including
    // a mapping that equals the owner's or its own, and never restyles the owner.
    private void inactiveView(BurinComponents owner) {
        owner.registerFont("DejaVu Sans Mono", Typeface.SERIF);
        BurinComponents other = new BurinComponents(this, (kind, path, body) -> {},
                Map.of("DejaVu Sans Mono", Typeface.MONOSPACE));
        other.registerFont("DejaVu Sans Mono", Typeface.SERIF);
        other.registerFont("dejavu sans mono", Typeface.SERIF);
        other.registerFont("DejaVu Serif", Typeface.MONOSPACE);
        expect(owner, "Body", Typeface.SERIF);
        expect(owner, "Override", Typeface.SERIF);
        setContentView(other);
        other.post(() -> {
            expect(other, "Body", Typeface.SERIF);
            expect(other, "Override", Typeface.MONOSPACE);
            owner.registerFont("DejaVu Sans Mono", Typeface.MONOSPACE);
            expect(other, "Body", Typeface.SERIF);
            android.util.Log.i("BurinFonts", "PASS");
            finish();
        });
    }

    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        BurinComponents root = new BurinComponents(this, (kind, path, body) -> {},
                Map.of("DejaVu Sans Mono", Typeface.MONOSPACE, "DejaVu Serif", Typeface.SERIF));
        setContentView(root);
        root.post(() -> {
            expect(root, "Body", Typeface.MONOSPACE);
            expect(root, "Override", Typeface.SERIF);
            root.registerFont("dejavu sans mono", Typeface.SERIF);
            expect(root, "Body", Typeface.SERIF);
            root.registerFont("DejaVu Sans Mono", null);
            expect(root, "Body", Typeface.DEFAULT);
            expect(root, "Override", Typeface.SERIF);
            inactiveView(root);
        });
    }
}
