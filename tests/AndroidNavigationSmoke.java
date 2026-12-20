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
        layout(640);
    }

    private void layout(int width) {
        root.measure(View.MeasureSpec.makeMeasureSpec(width, View.MeasureSpec.EXACTLY),
                View.MeasureSpec.makeMeasureSpec(240, View.MeasureSpec.EXACTLY));
        root.layout(0, 0, width, 240);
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

    // Run the pre-draw hook until the tree settles at this width. A cancelled
    // draw is a rebuild. Returns the number of rebuilds.
    private int settle(int width) {
        for (int pass = 0; pass < 3; pass++) {
            layout(width);
            if (!root.getViewTreeObserver().dispatchOnPreDraw()) return pass;
        }
        throw new AssertionError("view did not settle at " + width);
    }

    // Swap the attached view and settle it at the navigation width.
    private int show(BurinComponents view) {
        root = view;
        setContentView(view);
        return settle(640);
    }

    private void check(boolean ok, String what) {
        if (!ok) throw new AssertionError(what);
    }

    // Children of the app box at their expected inset and width.
    private void expectContent(int left, int width, String what) {
        ViewGroup app = (ViewGroup)root.getChildAt(0);
        check(app.getLeft() == root.getPaddingLeft()
                && app.getRight() == root.getWidth() - root.getPaddingRight(), "full app box");
        check(app.getChildCount() > 0, "app content");
        for (int i = 0; i < app.getChildCount(); i++) {
            View child = app.getChildAt(i);
            check(child.getLeft() == left && child.getWidth() == width,
                    what + " " + i + " at " + child.getLeft() + "+" + child.getWidth());
        }
    }

    // Follow a link and settle without changing the width.
    private void follow(String label, String destination, String previous, int width) {
        TextView button = find(root, label);
        check(button instanceof Button && button.performClick(), label);
        settle(width);
        check(find(root, destination) != null && find(root, previous) == null, label + " route");
    }

    private void expectCapped(int pad, int limit) {
        int inner = root.getWidth() - root.getPaddingLeft() - root.getPaddingRight() - 2 * pad;
        check(inner > limit, "wide fixture");
        expectContent(pad + (inner - limit) / 2, limit, "capped child");
    }

    // The authored 1120dp limit centres the app content inside its padding.
    // The app box itself, and so its background, keeps the full width.
    private void capped() {
        float density = getResources().getDisplayMetrics().density;
        int pad = Math.round(20 * density), limit = Math.round(1120 * density);
        int wide = Math.round(1600 * density);
        settle(wide);
        check(find(root, "First light, final proofs") != null, "wide Inbox");
        expectCapped(pad, limit);
        // Each page a link projects at the wide width keeps the limit.
        follow("Sent", "Re: Winter issue", "First light, final proofs", wide);
        expectCapped(pad, limit);
        follow("Inbox", "First light, final proofs", "Re: Winter issue", wide);
        expectCapped(pad, limit);
        // Narrower than the limit, the content keeps the padded width.
        settle(640);
        int inner = root.getWidth() - root.getPaddingLeft() - root.getPaddingRight() - 2 * pad;
        check(inner < limit, "narrow fixture");
        expectContent(pad, inner, "uncapped child");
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
            capped();
            android.util.Log.i("BurinSmoke", "Android navigation offsets passed");
            finish();
        });
    }
}
