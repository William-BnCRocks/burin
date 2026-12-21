package com.burin.ui;

import android.app.Activity;
import android.os.Bundle;
import android.view.View;
import android.view.ViewGroup;
import android.widget.Button;
import android.widget.EditText;
import android.widget.TextView;

import java.util.ArrayList;
import java.util.Arrays;

/** Run sh tests/android_reuse/run.sh --tasks from the repository root. */
public final class AndroidSessionSmoke extends Activity {
    static { System.loadLibrary("burinui"); }

    private BurinComponents root;
    private String stage = "initial tasks";

    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        root = new BurinComponents(this, (kind, path, body) -> {
            throw new AssertionError(stage + ": unexpected effect " + kind + " for " + path);
        });
        setContentView(root);
        root.post(this::verify);
    }

    private <T extends TextView> void collect(View view, Class<T> type, String text, ArrayList<T> hits) {
        if (view.getVisibility() != View.VISIBLE) return;
        if (type.isInstance(view)) {
            T field = type.cast(view);
            if (text == null || text.contentEquals(field.getText())) hits.add(field);
        }
        if (view instanceof ViewGroup) {
            ViewGroup group = (ViewGroup)view;
            for (int i = 0; i < group.getChildCount(); i++)
                collect(group.getChildAt(i), type, text, hits);
        }
    }

    private <T extends TextView> ArrayList<T> find(Class<T> type, String text) {
        ArrayList<T> hits = new ArrayList<>();
        collect(root, type, text, hits);
        return hits;
    }

    private void edit(String before, String after) {
        ArrayList<EditText> fields = find(EditText.class, before);
        if (fields.size() != 1)
            throw new AssertionError(stage + ": expected one editor for '" + before + "', got " + fields.size());
        stage = "edit '" + after + "'";
        EditText field = fields.get(0);
        field.setText(after);
        if (field.getError() != null) throw new AssertionError(stage + ": " + field.getError());
    }

    private void click(String label) {
        click(label, 1);
    }

    // Repeated action buttons follow the same one-based task order as the editors.
    private void click(String label, int occurrence) {
        ArrayList<Button> buttons = find(Button.class, label);
        stage = label + " #" + occurrence;
        if (buttons.size() < occurrence)
            throw new AssertionError(stage + ": found " + buttons.size() + " buttons");
        Button button = buttons.get(occurrence - 1);
        if (!button.isEnabled() || !button.performClick()) throw new AssertionError(stage + ": click failed");
    }

    private void editors(String... expected) {
        ArrayList<String> actual = new ArrayList<>();
        for (EditText field : find(EditText.class, null)) actual.add(field.getText().toString());
        if (!actual.equals(Arrays.asList(expected)))
            throw new AssertionError(stage + ": expected " + Arrays.toString(expected) + ", got " + actual);
    }

    private void verify() {
        String draft = "Unfinished draft";
        String map = "Frame the map";
        String saved = "Hang the map";
        editors("", "Pick up the prints", map);
        edit("Pick up the prints", draft);
        click("Add");
        editors("", draft, map);

        edit("", "New task");
        click("Add");
        editors("", draft, map, "New task");
        edit("New task", "  Hang the map  ");
        click("Save", 3);
        editors("", draft, map, saved);
        click("Up", 3);
        editors("", draft, saved, map);

        click("Finish", 2);
        click("Open");
        editors("", draft, map);
        click("Done");
        editors("", saved);
        click("All");
        editors("", draft, saved, map);

        edit(saved, "Discard on removal");
        click("Remove", 2);
        editors("", draft, map);
        click("Restore");
        editors("", draft, map, saved);
        if (!find(Button.class, "Restore").isEmpty()) throw new AssertionError("Restore still available");

        click("Help");
        editors();
        if (find(TextView.class, "Task help").isEmpty()) throw new AssertionError("missing Task help");
        click("Back to tasks");
        editors("", draft, map, saved);
        android.util.Log.i("BurinSmoke", "Android tasks passed " + getIntent().getStringExtra("run"));
        finish();
    }
}
