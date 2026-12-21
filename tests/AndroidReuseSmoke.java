package com.burin.ui;

import android.app.Activity;
import android.os.Bundle;
import android.os.SystemClock;
import android.text.InputType;
import android.text.method.PasswordTransformationMethod;
import android.util.Log;
import android.view.View;
import android.view.ViewGroup;
import android.view.inputmethod.BaseInputConnection;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.InputConnection;
import android.widget.Button;
import android.widget.EditText;
import android.widget.Spinner;
import android.widget.TextView;

import java.io.FileOutputStream;
import java.util.ArrayList;
import java.util.HashMap;

import static java.nio.charset.StandardCharsets.UTF_8;

/**
 * Package with tests/android_reuse/fixture.c and the Android bridge as
 * libburinui.so. Without extras it asserts widget identity. With
 * "--ez measure true" it only records timings and identity churn, so the
 * same APK also runs against an earlier BurinComponents.java.
 */
public final class AndroidReuseSmoke extends Activity {
    static { System.loadLibrary("burinui"); }

    private static native void reset(int rows);
    private static native int calls(int id);
    private static native int edits(int id);
    private static native int[] visible();

    private BurinComponents root;
    private String submitted;
    private int width = 400;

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

    private EditText editor(int key) {
        TextView caption = find(root, "Item " + key);
        if (caption == null || caption instanceof Button) return null;
        return root.findViewById(caption.getLabelFor());
    }

    private Spinner sort() {
        TextView caption = find(root, "Sort");
        if (caption == null) return null;
        return root.findViewById(caption.getLabelFor());
    }

    private HashMap<Integer, EditText> editors() {
        HashMap<Integer, EditText> result = new HashMap<>();
        for (int key : visible()) result.put(key, editor(key));
        return result;
    }

    private void settle(int dp) {
        width = dp;
        int px = Math.round(dp * getResources().getDisplayMetrics().density);
        for (int pass = 0; pass < 4; pass++) {
            root.measure(View.MeasureSpec.makeMeasureSpec(px, View.MeasureSpec.EXACTLY),
                    View.MeasureSpec.makeMeasureSpec(2000, View.MeasureSpec.EXACTLY));
            root.layout(0, 0, px, 2000);
            if (!root.getViewTreeObserver().dispatchOnPreDraw()) return;
        }
        throw new AssertionError("unstable layout");
    }

    private void click(String label) {
        TextView button = find(root, label);
        if (!(button instanceof Button) || !button.performClick()) throw new AssertionError("click " + label);
    }

    private static void fail(String stage, String what) {
        throw new AssertionError(stage + ": " + what);
    }

    private static void collect(View view, ArrayList<TextView> removes) {
        if (view instanceof Button && ((Button)view).getText().toString().startsWith("Remove "))
            removes.add((Button)view);
        if (view instanceof ViewGroup) {
            ViewGroup group = (ViewGroup)view;
            for (int i = 0; i < group.getChildCount(); i++) collect(group.getChildAt(i), removes);
        }
    }

    // Native child order is the traversal and accessibility order. It must
    // follow the model, and laid out rows must not overlap.
    private void order(String stage) {
        settle(width);
        int[] keys = visible();
        ArrayList<TextView> removes = new ArrayList<>();
        collect(root, removes);
        if (removes.size() != keys.length) fail(stage, removes.size() + " rows for " + keys.length);
        int bottom = Integer.MIN_VALUE;
        int[] at = new int[2];
        for (int i = 0; i < keys.length; i++) {
            TextView remove = removes.get(i);
            if (!("Remove " + keys[i]).contentEquals(remove.getText())) fail(stage, "order at " + i);
            remove.getLocationInWindow(at);
            if (remove.getHeight() <= 0 || at[1] < bottom) fail(stage, "bounds of row " + keys[i]);
            bottom = at[1] + remove.getHeight();
        }
    }

    private void kept(HashMap<Integer, EditText> before, String stage) {
        for (int key : visible()) {
            EditText field = before.get(key);
            if (field != null && editor(key) != field) fail(stage, "rebuilt editor " + key);
        }
    }

    private void composing(EditText field, String text, String stage) {
        if (!field.isAttachedToWindow() || !field.hasFocus() || !text.contentEquals(field.getText())
                || BaseInputConnection.getComposingSpanStart(field.getText()) != text.length() - 1
                || BaseInputConnection.getComposingSpanEnd(field.getText()) != text.length()
                || field.getSelectionStart() != text.length())
            fail(stage, "disturbed the composing editor");
    }

    private EditText replacement(EditText old, boolean masked, String stage) {
        EditText field = editor(1);
        if (field == null || field == old || !field.isAttachedToWindow() || old.isAttachedToWindow()
                || old.hasFocus() || field.hasFocus() || field.getError() != null
                || !"sample".contentEquals(field.getText()))
            fail(stage, "editor replacement");
        int variation = field.getInputType() & InputType.TYPE_MASK_VARIATION;
        if (variation != (masked ? InputType.TYPE_TEXT_VARIATION_PASSWORD : InputType.TYPE_TEXT_VARIATION_NORMAL)
                || (field.getTransformationMethod() instanceof PasswordTransformationMethod) != masked
                || field.isSaveEnabled() == masked)
            fail(stage, "editor mode");
        return field;
    }

    private void verifyModes() {
        EditText plain = editor(1);
        plain.setShowSoftInputOnFocus(false);
        if (!plain.requestFocus()) fail("mask", "focus");
        plain.setText("initial");
        InputConnection stale = plain.onCreateInputConnection(new EditorInfo());
        settle(320);
        EditText masked = replacement(plain, true, "mask changed value");
        int count = edits(101);
        stale.commitText("unused", 1);
        if (edits(101) != count || !"sample".contentEquals(masked.getText()))
            fail("mask", "stale input connection");

        click("Filter");
        click("Show all");
        if (editor(1) != masked) fail("masked", "lost retained editor");
        settle(400);
        plain = replacement(masked, false, "unmask same value");

        click("Filter");
        if (editor(1) != null) fail("hidden", "editor still mounted");
        settle(320);
        click("Show all");
        masked = replacement(plain, true, "mask hidden editor");
        click("Filter");
        settle(400);
        click("Show all");
        plain = replacement(masked, false, "unmask hidden editor");

        plain.setText("refused!");
        if (plain.getError() == null) fail("mask", "expected refusal");
        settle(320);
        masked = replacement(plain, true, "mask refused draft");
        masked.setText("refused!");
        if (masked.getError() == null) fail("unmask", "expected refusal");
        settle(400);
        plain = replacement(masked, false, "unmask refused draft");

        plain.setText("refused!");
        if (plain.getError() == null) fail("hidden mask", "expected refusal");
        settle(280);
        if (editor(1) != null || plain.isAttachedToWindow()) fail("hidden mask", "still mounted");
        settle(320);
        masked = replacement(plain, true, "mask hidden refused draft");
        count = edits(101);
        plain.setText("stale");
        if (edits(101) != count || !"sample".contentEquals(masked.getText()))
            fail("hidden mask", "stale sender reached model");
    }

    private void verify() {
        settle(400);
        order("initial");
        Spinner sort = sort();
        Button removeOne = (Button)find(root, "Remove 1");
        HashMap<Integer, EditText> before = editors();
        EditText two = editor(2);
        two.setShowSoftInputOnFocus(false);
        if (!two.requestFocus()) fail("initial", "focus");
        InputConnection ime = two.onCreateInputConnection(new EditorInfo());
        ime.commitText("ab", 1);
        ime.setComposingText("c", 1);
        composing(two, "abc", "initial");

        // A local submit inserts a row above. Every mounted control stays.
        click("Add");
        composing(two, "abc", "Add");
        kept(before, "Add");
        if (editor(5) == null || find(root, "Remove 1") != removeOne || sort() != sort)
            fail("Add", "identity");
        order("Add");

        // Hide and restore the non-editing odd rows around the composing one.
        click("Filter");
        if (editor(1) != null || editor(3) != null || editor(5) != null) fail("Filter", "odd rows");
        composing(two, "abc", "Filter");
        kept(before, "Filter");
        order("Filter");
        click("Show all");
        composing(two, "abc", "Show all");
        kept(before, "Show all");
        order("Show all");

        // Moving the focused row moves its siblings instead of detaching it.
        // A selection the spinner has not reported yet is committed first.
        sort.setSelection(1);
        click("Up 2");
        composing(two, "abc", "Up");
        kept(before, "Up");
        if (sort() != sort || sort.getSelectedItemPosition() != 1) fail("Up", "selection");
        order("Up");
        click("Move");
        composing(two, "abc", "Move");
        kept(before, "Move");
        order("Move");

        // A removed row's controls cannot reach the model.
        EditText three = editor(3);
        Button removeThree = (Button)find(root, "Remove 3");
        click("Remove 3");
        if (three.isAttachedToWindow() || removeThree.isAttachedToWindow() || editor(3) != null)
            fail("Remove", "row 3 still mounted");
        int removals = calls(203), threeEdits = edits(103);
        removeThree.performClick();
        three.setText("stale");
        if (calls(203) != removals || edits(103) != threeEdits) fail("Remove", "stale sender reached the model");
        composing(two, "abc", "Remove");
        kept(before, "Remove");
        order("Remove");

        // A model value replaces the text of a mounted editor in place.
        EditText first = editor(visible()[0]);
        first.setText("draft");
        click("Clear");
        if (editor(visible()[0]) != first || first.length() != 0) fail("Clear", "model value");
        composing(two, "abc", "Clear");

        // A control that changes role is replaced. Its old editor goes stale.
        EditText four = editor(4);
        int fourEdits = edits(104);
        click("Swap");
        if (four.isAttachedToWindow() || !(find(root, "Item 4") instanceof Button)) fail("Swap", "role change");
        four.setText("stale");
        if (edits(104) != fourEdits) fail("Swap", "stale editor reached the model");
        composing(two, "abc", "Swap");
        click("Swap");
        EditText returned = editor(4);
        if (returned == null || returned == four || returned.length() != 0) fail("Swap", "editor returned");
        order("Swap");

        // A responsive projection keeps the focused editor and its selection.
        ime.finishComposingText();
        two.setSelection(1, 2);
        before = editors();
        settle(320);
        if (find(root, "Up 2") != null) fail("narrow", "Up still visible");
        kept(before, "narrow");
        if (!two.hasFocus() || two.getSelectionStart() != 1 || two.getSelectionEnd() != 2)
            fail("narrow", "focus or selection");
        order("narrow");
        settle(400);
        if (find(root, "Up 2") == null) fail("wide", "Up missing");
        kept(before, "wide");
        order("wide");

        // An incompatible editor style is an explicit rebuild.
        Button removeTwo = (Button)find(root, "Remove 2");
        click("Restyle");
        for (int key : visible()) {
            EditText old = before.get(key), now = editor(key);
            if (old == null || now == null || now == old || old.isAttachedToWindow()
                    || !old.getText().toString().equals(now.getText().toString()))
                fail("Restyle", "editor " + key);
        }
        int stale = calls(202);
        if (removeTwo.isAttachedToWindow()) fail("Restyle", "old row still mounted");
        removeTwo.performClick();
        if (calls(202) != stale) fail("Restyle", "stale sender reached the model");
        order("Restyle");
        click("Restyle");
        order("Restyle back");

        click("Retitle");
        if (find(root, "Rows (renamed)") == null || sort() != sort) fail("Retitle", "sibling change");

        click("Save");
        if (submitted == null || !submitted.contains("item2=abc")) fail("Save", "missing edit");
        verifyReplacement();
        verifyModes();
        Log.i("BurinSmoke", "Android reuse passed " + getIntent().getStringExtra("run"));
        finish();
    }

    private void verifyReplacement() {
        EditText one = editor(1);
        EditText two = editor(2);
        String oversized = new String(new char[65]).replace('\0', 'x');
        one.setText(oversized);
        one.setSelection(3, 7);
        if (one.getError() == null) fail("draft", "oversize edit accepted");
        settle(280);
        if (editor(1) != null) fail("draft", "editor still visible");
        int saves = calls(6);
        click("Save");
        if (calls(6) != saves) fail("draft", "submitted hidden refusal");
        settle(400);
        if (editor(1) != one || !oversized.contentEquals(one.getText()) || one.getError() == null
                || one.getSelectionStart() != 3 || one.getSelectionEnd() != 7)
            fail("draft", "lost same-owner edit");

        settle(280);
        click("Replace");
        click("Save");
        if (calls(6) != saves + 1) fail("replacement", "old refusal blocked save");
        settle(400);
        EditText next = editor(1);
        if (next == null || next == one || !next.isAttachedToWindow() || one.isAttachedToWindow()
                || next.length() != 0 || next.getError() != null
                || editor(2) != two) fail("replacement", "restored stale editor");
        int writes = edits(101);
        one.setText("stale");
        if (edits(101) != writes) fail("replacement", "hidden sender reached model");

        Button remove = (Button)find(root, "Remove 1");
        next.setShowSoftInputOnFocus(false);
        if (!next.requestFocus()) fail("replacement", "focus");
        InputConnection ime = next.onCreateInputConnection(new EditorInfo());
        ime.setComposingText("x", 1);
        composing(next, "x", "replacement");
        click("Replace");
        EditText fresh = editor(1);
        if (fresh == null || fresh == next || !fresh.isAttachedToWindow()
                || next.isAttachedToWindow() || remove.isAttachedToWindow()
                || !"x".contentEquals(fresh.getText()) || fresh.hasFocus()
                || BaseInputConnection.getComposingSpanStart(fresh.getText()) >= 0
                || find(root, "Remove 1") == remove || editor(2) != two)
            fail("replacement", "reused mounted controls");
        int removals = calls(201);
        writes = edits(101);
        remove.performClick();
        next.setText("stale");
        if (calls(201) != removals || edits(101) != writes)
            fail("replacement", "stale sender reached model");
    }

    // The same operations on 48 rows. Reports host time per operation, the
    // editors a sibling change rebuilt, and whether composition survived.
    private void measure() {
        StringBuilder out = new StringBuilder();
        settle(400);
        EditText two = editor(2);
        two.setShowSoftInputOnFocus(false);
        two.requestFocus();
        InputConnection ime = two.onCreateInputConnection(new EditorInfo());
        ime.setComposingText("c", 1);
        String[] script = { "Filter", "Show all", "Add", "Move", "Retitle", "Retitle" };
        for (int round = 0; round < 5; round++) {
            for (String label : script) {
                HashMap<Integer, EditText> before = editors();
                TextView button = find(root, label);
                if (button == null) continue;
                long start = SystemClock.elapsedRealtimeNanos();
                button.performClick();
                long reconciled = SystemClock.elapsedRealtimeNanos();
                settle(400);
                long laidOut = SystemClock.elapsedRealtimeNanos();
                int rebuilt = 0;
                for (int key : visible())
                    if (before.get(key) != null && editor(key) != before.get(key)) rebuilt++;
                EditText now = editor(2);
                boolean composing = now == two && two.hasFocus()
                        && BaseInputConnection.getComposingSpanStart(two.getText()) >= 0;
                out.append(String.format(java.util.Locale.ROOT,
                        "op=%s round=%d rows=%d reconcile_us=%d layout_us=%d rebuilt=%d composing=%b%n",
                        label.replace(' ', '_'), round, visible().length,
                        (reconciled - start) / 1000, (laidOut - reconciled) / 1000, rebuilt, composing));
            }
        }
        try (FileOutputStream file = new FileOutputStream(getFilesDir() + "/reuse-measure.txt")) {
            file.write(out.toString().getBytes(UTF_8));
        } catch (java.io.IOException e) {
            throw new AssertionError(e);
        }
        Log.i("BurinSmoke", "Android reuse measured " + getIntent().getStringExtra("run"));
        finish();
    }

    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        boolean measuring = getIntent().getBooleanExtra("measure", false);
        reset(measuring ? 48 : 4);
        root = new BurinComponents(this, (kind, path, body) -> {
            if (kind != 3 || !"/save".equals(path)) throw new AssertionError(path);
            submitted = body;
        });
        setContentView(root);
        if (measuring) root.post(this::measure);
        else root.post(this::verify);
    }
}
