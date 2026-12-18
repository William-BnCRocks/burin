package com.burin.ui;

import android.app.Activity;
import android.util.DisplayMetrics;
import android.view.View;
import android.view.ViewGroup;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.InputConnection;
import android.widget.EditText;
import android.widget.TextView;

/** Emulator test activity. Package with examples/visibility.zig as libburinui.so. */
public final class ComponentsVisibility extends Activity {
    static { System.loadLibrary("burinui"); }

    private static final float[] DENSITIES = { 0.75f, 1f, 1.5f, 2f, 2.625f, 3.5f, 4f };
    private BurinComponents root;
    private String submitted;
    private int rebuilds;

    private static void check(boolean ok, String what) {
        if (!ok) throw new AssertionError(what);
    }

    private static View find(View view, String label) {
        if (view instanceof TextView && !(view instanceof EditText)
                && label.contentEquals(((TextView)view).getText())) return view;
        if (view instanceof ViewGroup) {
            ViewGroup group = (ViewGroup)view;
            for (int i = 0; i < group.getChildCount(); i++) {
                View hit = find(group.getChildAt(i), label);
                if (hit != null) return hit;
            }
        }
        return null;
    }

    // Editors are labelled by a caption in the same group.
    private EditText editor(String label) {
        View caption = find(root, label);
        if (caption == null) return null;
        ViewGroup group = (ViewGroup)caption.getParent();
        return (EditText)group.getChildAt(1);
    }

    private static ViewGroup tracks(EditText field) {
        return (ViewGroup)field.getParent().getParent().getParent();
    }

    // Smallest whole pixel width whose logical width reaches dp at this density.
    private static int px(int dp, float density) {
        int p = (int)(dp * density);
        while (p / density < dp) p++;
        return p;
    }

    // One measure and layout, then the pre-draw hook. A cancelled draw means
    // the tree changed, so the next pass must settle without another rebuild.
    private void size(BurinComponents view, int width) {
        int height = MeasureSpecs.exact(2000);
        for (int pass = 0; pass < 3; pass++) {
            view.measure(MeasureSpecs.exact(width), height);
            view.layout(0, 0, width, 2000);
            if (!view.getViewTreeObserver().dispatchOnPreDraw()) return;
            rebuilds++;
        }
        throw new AssertionError("viewport did not settle at " + width);
    }

    private static final class MeasureSpecs {
        static int exact(int size) {
            return View.MeasureSpec.makeMeasureSpec(size, View.MeasureSpec.EXACTLY);
        }
    }

    private void expectWide(EditText draft, String note) {
        check(find(root, "Sidebar") != null && find(root, "Inspector") != null, "wide panes");
        check(editor("Draft") == draft, "draft identity");
        check(note.contentEquals(editor("Inspector").getText()), "inspector text");
        check(tracks(draft).getChildCount() == 3, "wide tracks");
    }

    private void expectNarrow(EditText draft) {
        check(find(root, "Sidebar") == null && find(root, "Inspector") == null, "hidden panes");
        check(editor("Draft") == draft, "draft identity");
        check(tracks(draft).getChildCount() == 1, "reserved hidden track");
    }

    private void expectSelection(EditText draft, int start, int end) {
        check(draft.hasFocus() && draft.getSelectionStart() == start
                && draft.getSelectionEnd() == end, "draft focus and selection");
    }

    private void save(String body) {
        submitted = null;
        find(root, "Save").performClick();
        check(java.util.Objects.equals(body, submitted), "submission: " + submitted);
    }

    private void exercise(float density) {
        DisplayMetrics metrics = getResources().getDisplayMetrics();
        metrics.density = density;
        size(root, px(1200, density));
        EditText draft = editor("Draft");
        EditText note = editor("Inspector");
        note.setText("note");
        draft.setShowSoftInputOnFocus(false);
        draft.requestFocus();
        InputConnection input = draft.onCreateInputConnection(new EditorInfo());
        input.setSelection(0, draft.length());
        input.commitText("kept", 1);
        input.setSelection(1, 3);
        expectWide(draft, "note");

        // Exact breakpoints include the pane. One pixel less hides it.
        int before = rebuilds;
        size(root, px(900, density));
        expectWide(draft, "note");
        check(rebuilds == before, "rebuild without a visibility change");
        size(root, px(900, density) - 1);
        check(find(root, "Inspector") == null && find(root, "Sidebar") != null, "below 900");
        check(tracks(draft).getChildCount() == 2, "middle tracks");
        expectSelection(draft, 1, 3);
        size(root, px(600, density));
        check(find(root, "Sidebar") != null, "at 600");
        size(root, px(600, density) - 1);
        expectNarrow(draft);
        expectSelection(draft, 1, 3);
        save("workspace=main&draft=kept&action=save");

        for (int i = 0; i < 3; i++) {
            size(root, px(1000, density));
            expectWide(draft, "note");
            expectSelection(draft, 1, 3);
            before = rebuilds;
            size(root, px(1000, density) + 7);
            check(rebuilds == before, "redundant wide rebuild");
            size(root, px(320, density));
            expectNarrow(draft);
            expectSelection(draft, 1, 3);
        }

        // A visible refused edit survives resizing and still blocks actions.
        draft.setText("x\ny");
        check(draft.getError() != null, "refused draft");
        size(root, px(1000, density));
        check(editor("Draft") == draft && "x\ny".contentEquals(draft.getText())
                && draft.getError() != null, "refused draft kept");
        save(null);
        draft.setText("kept");
        check(draft.getError() == null, "accepted draft");

        // A hidden refused edit neither blocks nor submits, and returns intact.
        note = editor("Inspector");
        note.setText("a\nb");
        check(note.getError() != null, "refused note");
        note.requestFocus();
        size(root, px(320, density));
        check(!note.isAttachedToWindow() && root.findFocus() != note, "hidden focus");
        save("workspace=main&draft=kept&action=save");
        size(root, px(1000, density));
        check(editor("Inspector") == note && "a\nb".contentEquals(note.getText())
                && note.getError() != null, "refused note returns");
        save(null);
        note.setText("note");
        save("workspace=main&draft=kept&note=note&action=save");
        draft.requestFocus();
        draft.setSelection(1, 3);
    }

    // A superseded view must not move the shared model or rebuild itself.
    private void supersede(float density) {
        BurinComponents old = root;
        int narrow = px(320, density);
        root = mount();
        root.post(() -> {
            check(!old.isAttachedToWindow(), "old view attached");
            size(root, px(1000, density));
            ViewGroup tree = (ViewGroup)old.getChildAt(0);
            old.measure(MeasureSpecs.exact(narrow), MeasureSpecs.exact(2000));
            old.layout(0, 0, narrow, 2000);
            old.getViewTreeObserver().dispatchOnPreDraw();
            check(old.getChildAt(0) == tree, "inactive rebuild");
            save("workspace=main&draft=kept&note=note&action=save");
            size(root, narrow);
            check(find(root, "Sidebar") == null, "new owner narrow");
            android.util.Log.i("BurinVisibility", "Android viewport visibility passed");
        });
    }

    private BurinComponents mount() {
        BurinComponents view = new BurinComponents(this, (kind, path, body) -> {
            if (kind == 3 && "/".equals(path)) submitted = body;
        });
        // Exact widths: the test owns the content area.
        view.setOnApplyWindowInsetsListener((v, insets) -> insets);
        view.setFitsSystemWindows(false);
        view.setPadding(0, 0, 0, 0);
        setContentView(view);
        return view;
    }

    @Override public void onCreate(android.os.Bundle state) {
        super.onCreate(state);
        root = mount();
        // Without a bound, every pane is projected before the first measure.
        check(find(root, "Sidebar") != null && find(root, "Inspector") != null, "unbounded");
        root.post(() -> {
            float original = getResources().getDisplayMetrics().density;
            try {
                for (float density : DENSITIES) exercise(density);
            } finally {
                getResources().getDisplayMetrics().density = original;
            }
            supersede(original);
        });
    }
}
