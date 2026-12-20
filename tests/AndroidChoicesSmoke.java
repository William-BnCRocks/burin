package com.burin.ui;

import android.app.Activity;
import android.os.Bundle;
import android.view.View;
import android.view.ViewGroup;
import android.widget.CheckBox;
import android.widget.EditText;
import android.widget.Spinner;
import android.widget.TextView;

/** Package with tests/components_choices.zig as libburinui.so. */
public final class AndroidChoicesSmoke extends Activity {
    static { System.loadLibrary("burinui"); }

    private BurinComponents root;
    private String submitted;

    private TextView find(View view, String label) {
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

    private View field(String label) {
        TextView caption = find(root, label);
        return root.findViewById(caption.getLabelFor());
    }

    private void settle(int dp) {
        int width = Math.round(dp * getResources().getDisplayMetrics().density);
        for (int pass = 0; pass < 4; pass++) {
            root.measure(View.MeasureSpec.makeMeasureSpec(width, View.MeasureSpec.EXACTLY),
                    View.MeasureSpec.makeMeasureSpec(240, View.MeasureSpec.EXACTLY));
            root.layout(0, 0, width, 240);
            if (!root.getViewTreeObserver().dispatchOnPreDraw()) return;
        }
        throw new AssertionError("unstable layout");
    }

    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        root = new BurinComponents(this, (kind, path, body) -> {
            if (kind != 3 || !"/save".equals(path)) throw new AssertionError(path);
            submitted = body;
        });
        setContentView(root);
        root.post(() -> {
            settle(400);
            CheckBox flag = (CheckBox)find(root, "猫: [ ]");
            Spinner sort = (Spinner)field("Sort: α");
            Spinner empty = (Spinner)field("Empty");
            if (!flag.isChecked() || empty.isEnabled() || empty.getCount() != 0
                    || !"Last".equals(sort.getSelectedItem())
                    || !"A: 猫".equals(sort.getItemAtPosition(0)))
                throw new AssertionError("choice projection");

            // A delayed first-row callback must not overwrite the authored default.
            sort.getOnItemSelectedListener().onItemSelected(sort, null, 0, 0);
            find(root, "Save").performClick();
            if (!"flag=yes&sort=z&note=&action=save".equals(submitted))
                throw new AssertionError(submitted);
            flag.performClick();
            if (flag.isChecked()) throw new AssertionError("toggle");
            sort.setSelection(0);
            settle(400);
            root.post(() -> verify(sort));
        });
    }

    private void verify(Spinner sort) {
        // Exercise rejection before the next layout can consume the invalid index.
        int invalid = sort.getCount();
        sort.setSelection(invalid);
        sort.getOnItemSelectedListener().onItemSelected(sort, null, invalid, invalid);
        if (sort.getSelectedItemPosition() != 0) throw new AssertionError("refused selection");
        // Check the offset before focusing an editor. Android can scroll a
        // focused text field into view as its position changes.
        root.scrollTo(0, 40);
        settle(800);
        if (root.getScrollY() != 40 || find(root, "Empty") != null)
            throw new AssertionError("scroll after widening");
        settle(400);
        if (root.getScrollY() != 40 || find(root, "Empty") == null)
            throw new AssertionError("scroll after narrowing");
        EditText note = (EditText)field("Note");
        note.setText("draft");
        note.requestFocus();
        note.setSelection(2);
        settle(400);
        settle(800);
        if (find(root, "Empty") != null || field("Note") != note || !note.hasFocus()
                || note.getSelectionStart() != 2 || !"draft".contentEquals(note.getText())
                || field("Sort: α") != sort || !"A: 猫".equals(sort.getSelectedItem()))
            throw new AssertionError("reflow");
        sort.getOnItemSelectedListener().onItemSelected(sort, null, 1, 1);
        find(root, "Save").performClick();
        if (!"sort=a%26b&note=draft&action=save".equals(submitted))
            throw new AssertionError(submitted);
        find(root, "Next").performClick();
        sort.setSelection(1);
        sort.getOnItemSelectedListener().onItemSelected(sort, null, 1, 1);
        if (sort.isAttachedToWindow() || find(root, "Save") != null)
            throw new AssertionError("stale choice");
        android.util.Log.i("BurinSmoke", "Android choices passed");
        finish();
    }
}
