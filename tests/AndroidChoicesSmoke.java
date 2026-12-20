package com.burin.ui;

import android.app.Activity;
import android.os.Bundle;
import android.view.View;
import android.view.ViewGroup;
import android.widget.AdapterView;
import android.widget.CheckBox;
import android.widget.EditText;
import android.widget.Spinner;
import android.widget.TextView;

/** Package with tests/components_choices.zig as libburinui.so. */
public final class AndroidChoicesSmoke extends Activity {
    static { System.loadLibrary("burinui"); }

    private BurinComponents root;
    private String submitted;
    private Runnable pending;
    private enum Stage { INITIAL, TOGGLED, SELECTED }
    private Stage stage = Stage.INITIAL;

    @Override public Object onRetainNonConfigurationInstance() {
        // The native model survives activity recreation, but the views do not.
        return stage;
    }

    @Override public void onWindowFocusChanged(boolean focused) {
        super.onWindowFocusChanged(focused);
        if (focused && pending != null) root.post(this::runPending);
    }

    private void runPending() {
        // Wait for initial focus. Android can keep a focused window across
        // recreation without sending its replacement another focus callback.
        if (pending == null || isFinishing() || isDestroyed() || isChangingConfigurations()
                || !root.isAttachedToWindow() || (stage == Stage.INITIAL && !root.hasWindowFocus())) return;
        Runnable step = pending;
        pending = null;
        step.run();
    }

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
        Object previous = getLastNonConfigurationInstance();
        if (previous instanceof Stage) stage = (Stage)previous;
        root = new BurinComponents(this, (kind, path, body) -> {
            if (kind != 3 || !"/save".equals(path)) throw new AssertionError(path);
            submitted = body;
        });
        setContentView(root);
        pending = () -> {
            settle(400);
            CheckBox flag = (CheckBox)find(root, "猫: [ ]");
            Spinner sort = (Spinner)field("Sort: α");
            Spinner empty = (Spinner)field("Empty");
            if (flag.isChecked() != (stage == Stage.INITIAL)
                    || empty.isEnabled() || empty.getCount() != 0
                    || !(stage == Stage.SELECTED ? "A: 猫" : "Last").equals(sort.getSelectedItem())
                    || !"A: 猫".equals(sort.getItemAtPosition(0)))
                throw new AssertionError("choice projection at " + stage);

            if (stage == Stage.INITIAL) {
                // A delayed first-row callback must not overwrite the authored default.
                sort.getOnItemSelectedListener().onItemSelected(sort, null, 0, 0);
                find(root, "Save").performClick();
                if (!"flag=yes&sort=z&note=&action=save".equals(submitted))
                    throw new AssertionError(submitted);
                flag.performClick();
                if (flag.isChecked()) throw new AssertionError("toggle");
                stage = Stage.TOGGLED;
                // Exercise a real remount and require the edited value to survive.
                recreate();
                return;
            }
            if (stage == Stage.SELECTED) {
                verify(sort);
                return;
            }
            // A posted runnable can overtake Spinner's deferred selection notifier.
            // Continue only after the real listener has received the valid edit.
            AdapterView.OnItemSelectedListener listener = sort.getOnItemSelectedListener();
            sort.setOnItemSelectedListener(new AdapterView.OnItemSelectedListener() {
                @Override public void onNothingSelected(AdapterView<?> parent) {
                    listener.onNothingSelected(parent);
                }

                @Override public void onItemSelected(AdapterView<?> parent, View view, int index, long id) {
                    listener.onItemSelected(parent, view, index, id);
                    if (index != 0 || sort.getSelectedItemPosition() != 0) return;
                    sort.setOnItemSelectedListener(listener);
                    stage = Stage.SELECTED;
                    pending = () -> verify(sort);
                    root.post(AndroidChoicesSmoke.this::runPending);
                }
            });
            sort.setSelection(0);
            // Reconcile while the framework notification can still be pending.
            settle(800);
            if (field("Sort: α") != sort || sort.getSelectedItemPosition() != 0
                    || find(root, "Empty") != null)
                throw new AssertionError("pending selection lost on reflow");
        };
        root.post(this::runPending);
    }

    private int scrollRange() {
        return Math.max(0, root.getChildAt(0).getHeight() + root.getPaddingTop()
                + root.getPaddingBottom() - root.getHeight());
    }

    private void reflow(View outside, int dp, int offset) {
        int range = scrollRange();
        root.scrollTo(0, offset);
        if (offset <= 0 || root.getScrollY() != offset)
            throw new AssertionError("cannot seed " + offset + " in range " + range);
        settle(dp);
        int limit = scrollRange();
        int expected = Math.min(offset, limit);
        android.util.Log.i("BurinSmoke", dp + "dp choices scroll " + offset + " -> "
                + root.getScrollY() + ", range " + range + " -> " + limit);
        if (!outside.hasFocus() || root.getScrollY() != expected)
            throw new AssertionError(dp + "dp scroll " + root.getScrollY() + " expected "
                    + expected + " from " + offset + ", range " + range + " -> " + limit
                    + ", focus " + root.findFocus());
        if ((find(root, "Empty") != null) != (dp < 600))
            throw new AssertionError("Empty visibility at " + dp + "dp");
    }

    private void verify(Spinner sort) {
        if (!sort.isAttachedToWindow() || field("Sort: α") != sort
                || sort.getSelectedItemPosition() != 0)
            throw new AssertionError("valid selection no longer mounted");
        find(root, "Save").performClick();
        if (!"sort=a%26b&note=&action=save".equals(submitted))
            throw new AssertionError("valid selection not accepted: " + submitted);

        // Exercise rejection before the next layout can consume the invalid index.
        int invalid = sort.getCount();
        sort.setSelection(invalid);
        if (sort.getSelectedItemPosition() != invalid) throw new AssertionError("invalid setup");
        sort.getOnItemSelectedListener().onItemSelected(sort, null, invalid, invalid);
        if (sort.getSelectedItemPosition() != 0) throw new AssertionError("refused selection");
        // The posted callback can follow a full-window traversal. Reapply the
        // short viewport and finish the rejected selection before scrolling.
        // Android can assign focus even without an explicit editor request.
        android.util.Log.i("BurinSmoke", "Before resetting choices viewport: height="
                + root.getHeight() + " range=" + scrollRange() + " focus=" + root.findFocus());
        View outside = new View(this);
        outside.setFocusableInTouchMode(true);
        addContentView(outside, new ViewGroup.LayoutParams(1, 1));
        if (!outside.requestFocus()) throw new AssertionError("outside focus");
        settle(400);
        if (!outside.hasFocus() || field("Sort: α") != sort
                || !"A: 猫".equals(sort.getSelectedItem()) || find(root, "Empty") == null)
            throw new AssertionError("narrow choices after rejection");
        reflow(outside, 800, 40);
        if (scrollRange() < 40) throw new AssertionError("short wide fixture");
        reflow(outside, 400, 40);

        // Removing Empty must clamp the old bottom to the new bottom.
        int bottom = scrollRange();
        reflow(outside, 800, bottom);
        if (scrollRange() >= bottom) throw new AssertionError("Empty did not shrink content");
        reflow(outside, 400, 40);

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
