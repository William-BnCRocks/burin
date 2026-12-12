package com.burin.ui;

import android.app.Activity;
import android.graphics.drawable.GradientDrawable;
import android.graphics.drawable.RippleDrawable;
import android.view.View;
import android.view.ViewGroup;
import android.widget.Button;
import android.widget.EditText;

/** Emulator test activity. Package with the Postmark JNI library as libburinui.so. */
public final class ComponentSmoke extends Activity {
    static { System.loadLibrary("burinui"); }
    private boolean sent;

    private static View find(View view, String label) {
        if (label == null && view instanceof EditText) return view;
        if (view instanceof Button && ((Button)view).getText().toString().equals(label)) return view;
        if (view instanceof ViewGroup) {
            ViewGroup group = (ViewGroup)view;
            for (int i = 0; i < group.getChildCount(); i++) {
                View hit = find(group.getChildAt(i), label);
                if (hit != null) return hit;
            }
        }
        return null;
    }

    @Override public void onCreate(android.os.Bundle state) {
        super.onCreate(state);
        BurinComponents root = new BurinComponents(this, (kind, path, body) -> {
            sent = kind == 3 && "/messages".equals(path) && "body=Blue+%26+gold&intent=send".equals(body);
        });
        setContentView(root);
        root.post(() -> {
            EditText field = (EditText)find(root, null);
            field.setText("Blue & gold");
            find(root, "Sent").performClick();
            EditText after = (EditText)find(root, null);
            if (field == after || !"Blue & gold".equals(after.getText().toString()))
                throw new AssertionError("navigation");
            View send = find(root, "Send");
            RippleDrawable ripple = (RippleDrawable)send.getBackground();
            GradientDrawable shape = (GradientDrawable)ripple.getDrawable(0);
            if (shape.getColor().getDefaultColor() != 0xff143f3f ||
                    shape.getCornerRadius() != Math.round(14 * getResources().getDisplayMetrics().density))
                throw new AssertionError("stamp style");
            send.performClick();
            if (!sent) throw new AssertionError("submission");
            android.util.Log.i("BurinSmoke", "Android palette, navigation and submission passed");
        });
    }
}
