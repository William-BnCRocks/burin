package com.burin.ui;

import android.app.Activity;
import android.os.Bundle;
import android.view.KeyEvent;
import android.view.View;
import android.view.ViewGroup;
import android.view.inputmethod.BaseInputConnection;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.InputConnection;
import android.widget.EditText;
import android.widget.TextView;

/** Package with tests/android_draft_navigation.zig as libburinui.so. */
public final class AndroidDraftNavigationSmoke extends Activity {
    static { System.loadLibrary("burinui"); }

    private static final String PIN = "1234";
    private BurinComponents root;
    private String submitted;
    private int effects;

    private View find(View view, String label) {
        if (label == null && view instanceof EditText) return view;
        if (label != null && view instanceof TextView && label.contentEquals(((TextView)view).getText()))
            return view;
        if (view instanceof ViewGroup) {
            ViewGroup group = (ViewGroup)view;
            for (int i = 0; i < group.getChildCount(); i++) {
                View result = find(group.getChildAt(i), label);
                if (result != null) return result;
            }
        }
        return null;
    }

    private void size(int dp) {
        int width = Math.round(dp * getResources().getDisplayMetrics().density);
        for (int pass = 0; pass < 3; pass++) {
            root.measure(View.MeasureSpec.makeMeasureSpec(width, View.MeasureSpec.EXACTLY),
                    View.MeasureSpec.makeMeasureSpec(2000, View.MeasureSpec.EXACTLY));
            root.layout(0, 0, width, 2000);
            if (!root.getViewTreeObserver().dispatchOnPreDraw()) return;
        }
        throw new AssertionError("viewport did not settle");
    }

    private void click(String label) {
        View button = find(root, label);
        if (button == null || !button.performClick()) throw new AssertionError(label);
    }

    // Navigation clears passwords even when the destination is the current page.
    // Look up the mounted editor again because the cleared field may be remounted.
    private EditText pin() {
        return editor("PIN");
    }

    private EditText editor(String label) {
        View caption = find(root, label);
        if (caption == null) throw new AssertionError("missing " + label);
        return root.findViewById(caption.getLabelFor());
    }

    private void enterPin() {
        EditText field = pin();
        field.setText(PIN);
        if (field.getError() != null || field.length() != 4) throw new AssertionError("PIN edit");
    }

    private void checkComposition(EditText note, String stage) {
        if (find(root, null) != note || !note.hasFocus() || find(root, "PIN") != null
                || BaseInputConnection.getComposingSpanStart(note.getText()) != 0
                || BaseInputConnection.getComposingSpanEnd(note.getText()) != note.length())
            throw new AssertionError(stage + " disturbed composing Note");
    }

    private void composingAlias() {
        // The hidden PIN must clear even though Index defers the width change.
        enterPin();
        size(800);
        EditText note = (EditText)find(root, null);
        note.setShowSoftInputOnFocus(false);
        if (!note.requestFocus()) throw new AssertionError("Note focus");
        InputConnection ime = note.onCreateInputConnection(new EditorInfo());
        ime.setComposingRegion(0, note.length());
        size(400);
        checkComposition(note, "resize");
        click("Index");
        checkComposition(note, "Index");
        ime.finishComposingText();
        size(400);
        if (note.isAttachedToWindow() || find(root, "Note") != null || pin().length() != 0)
            throw new AssertionError("pending resize or Index activation failed");
        size(800);
        if (find(root, null) != note || !"corrected".contentEquals(note.getText())
                || BaseInputConnection.getComposingSpanStart(note.getText()) != -1)
            throw new AssertionError("Note after composition");
        size(400);
    }

    private void retryWidth(boolean returnToWide) {
        size(800);
        EditText query = (EditText)find(root, null);
        query.setShowSoftInputOnFocus(false);
        if (!query.requestFocus()) throw new AssertionError("query focus");
        query.setText(new String(new char[4096]).replace('\0', 'x'));
        if (query.getError() != null) throw new AssertionError("wide edit refused");
        size(400);
        if (find(root, "Apply") != null || find(root, null) != query)
            throw new AssertionError("oversized narrow projection");
        if (returnToWide) size(800);
        query.setText("short");
        query.setSelection(1, 4);
        size(400);
        if (find(root, "Apply") == null || find(root, null) != query || query.getError() != null
                || !query.hasFocus() || query.getSelectionStart() != 1 || query.getSelectionEnd() != 4)
            throw new AssertionError("retry after shortening query, returned wide: " + returnToWide);
    }

    private String replaceText(String label, String value) {
        EditText editor = editor(label);
        String previous = editor.getText().toString();
        editor.setText(value);
        if (editor.getError() != null) throw new AssertionError(label + " edit refused");
        return previous;
    }

    private void checkHome(EditText field, View save, int before, String stage) {
        if (pin() != field || save == null || find(root, "Save") != save || !field.hasFocus()
                || !PIN.contentEquals(field.getText()) || field.getError() != null
                || field.getSelectionStart() != 1 || field.getSelectionEnd() != 3 || effects != before)
            throw new AssertionError(stage + " disturbed Home");
    }

    // 2048 two-byte characters and one ASCII letter: 4097 UTF-8 bytes,
    // one more than an editor value may hold.
    private static String overLimit() {
        return new String(new char[2048]).replace('\0', '\u00e9') + "x";
    }

    private void crossWidths() {
        // Both pages fit at 800. With full editors only Home fits at 400
        // and only Archive fits at 1000.
        int before = effects;
        size(800);
        String large = new String(new char[4096]).replace('\0', 'q');
        click("Archive");
        String previous = replaceText("Query", large);
        click("Home");
        // Home still fits at 1000 with its short Note. Hide a refused secure
        // draft before the transition, without visiting another page.
        size(1000);
        EditText access = editor("Access code");
        access.setText(overLimit());
        if (access.getError() == null) throw new AssertionError("expected Access code refusal");
        size(800);
        if (access.isAttachedToWindow() || find(root, "Access code") != null)
            throw new AssertionError("Access code still visible");
        String note = replaceText("Note", large.replace('q', 'n'));
        size(400);
        EditText field = pin();
        View save = find(root, "Save");
        field.setShowSoftInputOnFocus(false);
        enterPin();
        if (!field.requestFocus()) throw new AssertionError("PIN focus");
        field.setSelection(1, 3);
        click("Archive");
        checkHome(field, save, before, "refused Archive");
        size(1000);
        checkHome(field, save, before, "refused resize");

        click("Archive");
        if (find(root, "Wide archive") == null) throw new AssertionError("wide Archive missing");
        EditText query = (EditText)find(root, null);
        if (!large.contentEquals(query.getText())) throw new AssertionError("lost query");
        EditText shared = editor("Access code");
        if (shared == access || access.isAttachedToWindow() || shared.length() != 0 || shared.getError() != null)
            throw new AssertionError("Home Access code draft followed Archive");
        size(400);
        if (find(root, "Wide archive") == null || find(root, null) != query)
            throw new AssertionError("refused resize disturbed Archive");
        click("Home");
        if (pin().length() != 0 || effects != before) throw new AssertionError("return to Home");

        // Restore both edits for a later run in the same process.
        size(800);
        replaceText("Note", note);
        click("Archive");
        replaceText("Query", previous);
        click("Home");
        size(400);
    }

    private void panelDraft() {
        // The panel's Memo is one control on every page, but a draft the
        // viewport hid belongs to the page that hid it.
        click("Archive");
        EditText memo = editor("Memo");
        memo.setText("a\nb");
        if (memo.getError() == null) throw new AssertionError("expected Memo refusal");
        size(800);
        if (memo.isAttachedToWindow() || find(root, "Memo") != null)
            throw new AssertionError("Memo still visible");
        String large = new String(new char[4096]).replace('\0', 'q');
        String previous = replaceText("Query", large);
        size(400);
        if (find(root, "Memo") != null || find(root, "Apply") != null)
            throw new AssertionError("Archive accepted the narrow width");

        // A link to the same page at the measured width keeps the draft.
        replaceText("Query", "short");
        click("Archive");
        if (editor("Memo") != memo || !"a\nb".contentEquals(memo.getText()) || memo.getError() == null)
            throw new AssertionError("lost Memo draft on Archive");

        // A link to another page at the measured width shows a fresh Memo.
        size(800);
        replaceText("Query", large);
        size(400);
        if (find(root, "Memo") != null) throw new AssertionError("Archive accepted the narrow width");
        click("Home");
        EditText fresh = editor("Memo");
        if (fresh == memo || memo.isAttachedToWindow() || fresh.length() != 0 || fresh.getError() != null)
            throw new AssertionError("Archive Memo draft followed Home");

        size(800);
        click("Archive");
        replaceText("Query", previous);
        click("Home");
        size(400);
    }

    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        root = new BurinComponents(this, (kind, path, body) -> {
            effects++;
            submitted = body;
        });
        setContentView(root);
        root.post(() -> {
            size(800);
            EditText note = (EditText)find(root, null);
            note.setText("saved");
            note.setText("a\nb");
            if (note.getError() == null) throw new AssertionError("expected refusal");
            size(400);
            if (note.isAttachedToWindow() || find(root, "Note") != null)
                throw new AssertionError("note still visible");
            enterPin();
            if (!root.dispatchKeyEvent(new KeyEvent(0, 0, KeyEvent.ACTION_DOWN,
                    KeyEvent.KEYCODE_J, 0, KeyEvent.META_CTRL_ON)))
                throw new AssertionError("Home shortcut");
            if (pin().length() != 0) throw new AssertionError("Home shortcut did not navigate");
            click("Save");
            if (submitted != null) throw new AssertionError("stale submit " + submitted);
            size(800);
            if (find(root, null) != note || !"a\nb".contentEquals(note.getText()) || note.getError() == null)
                throw new AssertionError("lost refused note");

            size(400);
            click("Archive");
            if (find(root, "Past entries") == null) throw new AssertionError("archive");
            click("Home");
            click("Save");
            if (!"note=saved&action=save".equals(submitted)) throw new AssertionError("submit " + submitted);
            size(800);
            EditText fresh = (EditText)find(root, null);
            if (fresh == note || !"saved".contentEquals(fresh.getText()) || fresh.getError() != null)
                throw new AssertionError("obsolete draft after navigation");

            fresh.setText("a\nb");
            if (fresh.getError() == null) throw new AssertionError("expected refusal before alias");
            size(400);
            if (fresh.isAttachedToWindow() || find(root, "Note") != null)
                throw new AssertionError("note visible before alias");
            submitted = null;
            for (String link : new String[] { "Index", "Home" }) {
                enterPin();
                click(link);
                if (pin().length() != 0) throw new AssertionError(link + " did not navigate");
                click("Save");
                if (submitted != null) throw new AssertionError(link + " submitted " + submitted);
            }
            size(800);
            if (find(root, null) != fresh || !"a\nb".contentEquals(fresh.getText()) || fresh.getError() == null)
                throw new AssertionError("lost refused note after alias");
            fresh.setText("corrected");
            click("Save");
            if (!"note=corrected&action=save".equals(submitted))
                throw new AssertionError("corrected submit " + submitted);

            click("Archive");
            retryWidth(true);
            retryWidth(false);
            click("Home");
            crossWidths();
            panelDraft();
            composingAlias();
            android.util.Log.i("BurinSmoke", "Android draft navigation passed");
            finish();
        });
    }
}
