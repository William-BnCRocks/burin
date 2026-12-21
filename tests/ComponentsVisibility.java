package com.burin.ui;

import android.app.Activity;
import android.graphics.Typeface;
import android.util.DisplayMetrics;
import android.view.KeyEvent;
import android.view.View;
import android.view.ViewGroup;
import android.view.ViewTreeObserver;
import android.view.inputmethod.BaseInputConnection;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.InputConnection;
import android.widget.CheckBox;
import android.widget.EditText;
import android.widget.TextView;

/** Emulator test activity. Package with examples/visibility.zig as libburinui.so. */
public final class ComponentsVisibility extends Activity {
    static { System.loadLibrary("burinui"); }

    private static final float[] DENSITIES = { 0.75f, 1f, 1.5f, 2f, 2.625f, 3.5f, 4f };
    private static final String SAVED = "workspace=main&draft=kept&note=note&action=save";
    private static final String CHECKED = "workspace=main&compact=yes&draft=kept&note=note&action=save";
    private BurinComponents root;
    private String submitted;
    private int rebuilds;
    // The native model outlives an activity in the same process. These record
    // the last width it took, from this test or finally from the window; zero
    // means it is still unbounded.
    private static int retainedPixels;
    private static float retainedDensity;
    private static boolean running;

    private static void check(boolean ok, String what) {
        if (!ok) throw new AssertionError(what);
    }

    private CheckBox compactChoice(boolean checked) {
        View field = find(root, "Compact");
        if (field == null) return null;
        check(field instanceof CheckBox, "compact checkbox");
        CheckBox box = (CheckBox)field;
        return box.isChecked() == checked ? box : null;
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
        retainedPixels = width;
        retainedDensity = getResources().getDisplayMetrics().density;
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

    private boolean toggleShortcut() {
        return root.dispatchKeyEvent(new KeyEvent(0, 0, KeyEvent.ACTION_DOWN,
                KeyEvent.KEYCODE_J, 0, KeyEvent.META_CTRL_ON));
    }

    private void exercise(float density) {
        DisplayMetrics metrics = getResources().getDisplayMetrics();
        metrics.density = density;
        size(root, px(1200, density));
        // Without an authored maximum the app content spans the padded width.
        View app = root.getChildAt(0);
        check(app.getWidth() == root.getWidth() - root.getPaddingLeft() - root.getPaddingRight()
                && app.getPaddingLeft() == app.getPaddingTop()
                && app.getPaddingRight() == app.getPaddingBottom(), "unlimited app width");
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
        Typeface original = draft.getTypeface();
        Typeface originalNote = note.getTypeface();
        root.registerFont("source sans 3", Typeface.MONOSPACE);
        check(!original.equals(draft.getTypeface()) && !originalNote.equals(note.getTypeface()),
                "registered font on both editors");
        check(draft.getTypeface().equals(((TextView)find(root, "Draft")).getTypeface()),
                "registered caption");
        expectSelection(draft, 1, 3);
        size(root, px(900, density) - 1);
        check(!original.equals(draft.getTypeface()), "mounted font retained");
        root.registerFont("Source Sans 3", null);
        check(original.equals(draft.getTypeface()), "mounted font restored");
        check(find(root, "Inspector") == null && find(root, "Sidebar") != null, "below 900");
        check(tracks(draft).getChildCount() == 2, "middle tracks");
        expectSelection(draft, 1, 3);
        size(root, px(600, density));
        check(find(root, "Sidebar") != null, "at 600");
        View compact = compactChoice(false);
        check(compact != null, "compact unchecked");
        compact.setFocusableInTouchMode(true);
        check(compact.requestFocus() && toggleShortcut(), "focus and toggle");
        check(compactChoice(true) == compact && compact.hasFocus(), "choice focus");
        View saveButton = find(root, "Save");
        saveButton.setFocusableInTouchMode(true);
        check(saveButton.requestFocus(), "focus save");
        size(root, px(600, density) - 1);
        check(find(root, "Save") == saveButton && saveButton.hasFocus(), "retained save focus");
        check(!compact.isAttachedToWindow(), "compact detached");
        toggleShortcut();
        save(CHECKED);
        size(root, px(700, density));
        View returning = compactChoice(true);
        check(returning != null && returning != compact, "compact returns checked");
        compact.performClick();
        save(CHECKED);
        returning.performClick();
        draft.requestFocus();
        draft.setSelection(1, 3);
        // At 0.75x the first whole pixel at 599dp also reaches 600dp.
        size(root, px(600, density) - 1);
        expectNarrow(draft);
        expectSelection(draft, 1, 3);
        save(SAVED);

        for (int i = 0; i < 3; i++) {
            size(root, px(1000, density));
            expectWide(draft, "note");
            check(editor("Inspector") == note && originalNote.equals(note.getTypeface())
                    && originalNote.equals(((TextView)find(root, "Inspector")).getTypeface()),
                    "restored editor and caption font");
            expectSelection(draft, 1, 3);
            before = rebuilds;
            size(root, px(1000, density) + 7);
            check(rebuilds == before, "redundant wide rebuild");
            size(root, px(320, density));
            expectNarrow(draft);
            expectSelection(draft, 1, 3);
        }

        // Replay a mix of crossings and same-band resizes with one focused editor.
        int seed = 17;
        int band = 0;
        for (int step = 0; step < 24; step++) {
            seed = seed * 1664525 + 1013904223;
            int width = 500 + (seed >>> 1) % 500;
            int pixels = px(width, density);
            float logical = pixels / density;
            int next = logical < 600 ? 0 : logical < 900 ? 1 : 2;
            before = rebuilds;
            size(root, pixels);
            check(rebuilds == before + (next == band ? 0 : 1), "projection at " + width);
            check(editor("Draft") == draft && tracks(draft).getChildCount() == next + 1,
                    "retained tracks at " + width);
            check((compactChoice(false) != null) == (next == 1) && compactChoice(true) == null,
                    "compact visibility at " + width);
            expectSelection(draft, 1, 3);
            band = next;
        }
        size(root, px(320, density));

        // A visible refused edit survives resizing and still blocks actions.
        draft.setText("x\ny");
        check(draft.getError() != null, "refused draft");
        size(root, px(1000, density));
        check(editor("Draft") == draft && "x\ny".contentEquals(draft.getText())
                && draft.getError() != null, "refused draft kept");
        save(null);
        draft.setText("kept");
        check(draft.getError() == null, "accepted draft");

        // Composition keeps its editor mounted. The narrower width applies once
        // composition ends, here without a text change.
        note = editor("Inspector");
        note.setShowSoftInputOnFocus(false);
        check(note.requestFocus(), "focus composing inspector");
        InputConnection ime = note.onCreateInputConnection(new EditorInfo());
        ime.setComposingRegion(0, note.length());
        check(BaseInputConnection.getComposingSpanStart(note.getText()) == 0, "composition");
        before = rebuilds;
        size(root, px(800, density));
        check(rebuilds == before && editor("Inspector") == note && note.hasFocus()
                && BaseInputConnection.getComposingSpanStart(note.getText()) == 0, "deferred while composing");
        ime.finishComposingText();
        check("note".contentEquals(note.getText()), "composition ended without a change");
        size(root, px(800, density));
        check(rebuilds == before + 1 && find(root, "Inspector") == null, "pending width after composition");
        size(root, px(1000, density));
        check(editor("Inspector") == note && "note".contentEquals(note.getText()), "inspector returns");

        // A hidden refusal blocks its form's submission instead of sending the
        // last saved value. Unrelated actions still work.
        note.setText("a\nb");
        check(note.getError() != null, "refused note");
        check(note.requestFocus(), "focus inspector");
        size(root, px(320, density));
        check(!note.isAttachedToWindow() && root.findFocus() != note, "hidden focus");
        save(null);
        size(root, px(700, density));
        compactChoice(false).performClick();
        check(compactChoice(true) != null, "choice with a hidden refusal");
        compactChoice(true).performClick();
        check(compactChoice(false) != null, "choice restored");
        save(null);
        check(find(root, "Sidebar").performClick(), "same-page link");
        save(null);
        size(root, px(1000, density));
        check(editor("Inspector") == note && "a\nb".contentEquals(note.getText())
                && note.getError() != null, "refused note returns");
        save(null);
        note.setText("note");
        save(SAVED);
        draft.requestFocus();
        draft.setSelection(1, 3);
    }

    // A superseded view must not move the shared model or rebuild itself.
    private void supersede(float density) {
        BurinComponents old = root;
        View staleSave = find(old, "Save");
        EditText staleDraft = editor("Draft");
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
            submitted = null;
            staleDraft.setText("stale");
            staleSave.performClick();
            check(submitted == null, "retired submit");
            save(SAVED);
            size(root, narrow);
            check(find(root, "Sidebar") == null, "new owner narrow");
            // A returning owner requests its width once. Its wide tree differs
            // from the narrow model, so it rebuilds from the width the model keeps.
            root = old;
            setContentView(old);
            int returned = rebuilds;
            size(old, px(800, density));
            check(rebuilds == returned + 1 && find(old, "Sidebar") != null
                    && find(old, "Inspector") == null && "kept".contentEquals(editor("Draft").getText()),
                    "returning owner");
            android.util.Log.i("BurinVisibility", "Android viewport visibility passed");
            settle(() -> {
                running = false;
                recreate();
            });
        });
    }

    private static float modelWidth() {
        try {
            java.lang.reflect.Method width = BurinComponents.class.getDeclaredMethod("acceptedViewport");
            width.setAccessible(true);
            return (Float)width.invoke(null);
        } catch (ReflectiveOperationException e) {
            throw new AssertionError(e);
        }
    }

    // Return the content area to the window. Its own pre-draw then sets the
    // width the model keeps after this activity: the host's listener was added
    // when the view attached, so it has applied that width when this one runs.
    // Every later pre-draw updates the record until the activity goes.
    private void settle(Runnable next) {
        BurinComponents owner = root;
        owner.getViewTreeObserver().addOnPreDrawListener(new ViewTreeObserver.OnPreDrawListener() {
            private boolean scheduled;

            @Override public boolean onPreDraw() {
                int pixels = owner.getMeasuredWidth() - owner.getPaddingLeft() - owner.getPaddingRight();
                float density = getResources().getDisplayMetrics().density;
                if (pixels <= 0 || !owner.isAttachedToWindow()) return true;
                float model = modelWidth();
                check(model == pixels / density, "window width " + pixels + " px at density "
                        + density + " but model at " + model);
                retainedPixels = pixels;
                retainedDensity = density;
                if (!scheduled) {
                    scheduled = true;
                    owner.post(next);
                }
                return true;
            }
        });
        owner.requestLayout();
    }

    // A recreated activity keeps the native model. Its first projection, before
    // any measure, uses the width the model retained, with the saved edits.
    private void expectRetained(float logical) {
        float model = modelWidth();
        check(model == logical, "retained model width " + model + ", expected " + logical);
        boolean sidebar = find(root, "Sidebar") != null;
        boolean inspector = find(root, "Inspector") != null;
        boolean clear = compactChoice(false) != null;
        boolean checked = compactChoice(true) != null;
        check(sidebar == (logical >= 600), "sidebar " + sidebar + " at " + logical);
        check(inspector == (logical >= 900), "inspector " + inspector + " at " + logical);
        check(clear == (logical >= 600 && logical < 900) && !checked,
                "compact clear " + clear + " checked " + checked + " at " + logical);
        EditText draft = editor("Draft");
        check(draft != null && "kept".contentEquals(draft.getText()),
                "retained draft " + (draft == null ? "missing" : "\"" + draft.getText() + "\""));
    }

    private void recreated() {
        float density = getResources().getDisplayMetrics().density;
        boolean same = density == retainedDensity;
        float logical = retainedPixels / retainedDensity;
        size(root, retainedPixels);
        check(!same || rebuilds == 0, "rebuild on return");
        if (same) expectRetained(logical);
        EditText draft = editor("Draft");
        draft.setShowSoftInputOnFocus(false);
        draft.requestFocus();
        draft.setSelection(1, 3);
        size(root, px(1000, density));
        expectWide(draft, "note");
        expectSelection(draft, 1, 3);
        save(SAVED);
        android.util.Log.i("BurinVisibility", "Android viewport visibility passed after recreation");
        // A later recreation in this process finds the width the window set.
        settle(() -> {
            running = false;
            finish();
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
        // Recreation mid-run would leave edits and toggles in an unknown state.
        check(!running || retainedPixels == 0, "recreated during a run");
        running = true;
        root = mount();
        if (retainedPixels != 0) {
            expectRetained(retainedPixels / retainedDensity);
            root.post(this::recreated);
            return;
        }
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
