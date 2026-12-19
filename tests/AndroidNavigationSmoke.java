package com.burin.ui;

import android.app.Activity;
import android.os.Bundle;
import android.view.View;
import android.view.ViewGroup;
import android.widget.Button;
import android.widget.EditText;
import android.widget.TextView;

/** Package with examples/navigation.zig as libburinui.so. */
public final class AndroidNavigationSmoke extends Activity {
    static { System.loadLibrary("burinui"); }

    private BurinComponents root;

    private TextView find(View view, String label) {
        if (view instanceof TextView && label.contentEquals(((TextView)view).getText()))
            return (TextView)view;
        if (view instanceof ViewGroup) {
            ViewGroup group = (ViewGroup)view;
            for (int i = 0; i < group.getChildCount(); i++) {
                TextView match = find(group.getChildAt(i), label);
                if (match != null) return match;
            }
        }
        return null;
    }

    private void layout() {
        // Both routes must be long enough that a stale offset cannot be clamped away.
        root.measure(View.MeasureSpec.makeMeasureSpec(640, View.MeasureSpec.EXACTLY),
                View.MeasureSpec.makeMeasureSpec(240, View.MeasureSpec.EXACTLY));
        root.layout(0, 0, 640, 240);
    }

    private void navigate(String label, String destination, int expected) {
        root.scrollTo(0, 80);
        if (root.getScrollY() != 80) throw new AssertionError("short fixture");
        TextView button = find(root, label);
        if (!(button instanceof Button) || !button.performClick()) throw new AssertionError(label);
        layout();
        if (find(root, destination) == null || root.getScrollY() != expected)
            throw new AssertionError(label + " offset " + root.getScrollY());
    }

    private EditText draft() {
        ViewGroup group = (ViewGroup)find(root, "Message").getParent();
        return (EditText)group.getChildAt(1);
    }

    // Swap the attached view and run its pre-draw hook until the tree settles.
    // A cancelled draw is a rebuild. Returns the number of rebuilds.
    private int show(BurinComponents view) {
        root = view;
        setContentView(view);
        for (int pass = 0; pass < 3; pass++) {
            layout();
            if (!view.getViewTreeObserver().dispatchOnPreDraw()) return pass;
        }
        throw new AssertionError("view did not settle");
    }

    private void check(boolean ok, String what) {
        if (!ok) throw new AssertionError(what);
    }

    // A replaced view returns at the same width with the current model: an
    // edit refreshes it in place and a navigation, even back to the page it
    // showed, remounts it.
    private void reattach() {
        BurinComponents first = root;
        BurinComponents second = new BurinComponents(this, (kind, path, body) -> {});
        View letter = find(first, "First light, final proofs");
        first.scrollTo(0, 80);
        check(show(second) == 0, "replacement rebuilt");
        draft().setText("from the other view");
        check(show(first) == 1 && find(first, "First light, final proofs") == letter
                && first.getScrollY() == 80, "refreshed in place");
        check("from the other view".contentEquals(draft().getText()), "current draft");
        check(show(first) == 0, "refresh repeated");

        EditText current = draft();
        show(second);
        navigate("Inbox", "First light, final proofs", 80);
        check(show(first) == 1 && draft() == current && first.getScrollY() == 80,
                "same-page link by another view remounted the draft");

        show(second);
        navigate("Sent", "Re: Winter issue", 0);
        first.scrollTo(0, 80);
        check(first.getScrollY() == 80, "short fixture");
        check(show(first) == 1 && find(first, "Re: Winter issue") != null
                && find(first, "First light, final proofs") == null && first.getScrollY() == 0,
                "navigation by another view");

        letter = find(first, "Re: Winter issue");
        EditText stale = draft();
        show(second);
        navigate("Inbox", "First light, final proofs", 0);
        navigate("Sent", "Re: Winter issue", 0);
        check(show(first) == 1 && find(first, "Re: Winter issue") != letter
                && draft() != stale, "return to the same page remounts");
        // Leave the shared model on Inbox, where a later run in this process starts.
        navigate("Inbox", "First light, final proofs", 0);
    }

    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        root = new BurinComponents(this, (kind, path, body) -> {});
        setContentView(root);
        root.post(() -> {
            root.setFocusableInTouchMode(true);
            root.requestFocus();
            layout();
            navigate("Sent", "Re: Winter issue", 0);
            navigate("Sent", "Re: Winter issue", 80);
            navigate("Inbox", "First light, final proofs", 0);
            reattach();
            android.util.Log.i("BurinSmoke", "Android navigation offsets passed");
            finish();
        });
    }
}
