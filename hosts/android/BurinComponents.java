package com.burin.ui;

import android.content.Context;
import android.content.res.ColorStateList;
import android.graphics.Point;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.graphics.drawable.RippleDrawable;
import android.os.Build;
import android.text.Editable;
import android.text.InputType;
import android.text.TextWatcher;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.view.WindowInsets;
import android.widget.Button;
import android.widget.EditText;
import android.widget.HorizontalScrollView;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;

import java.util.ArrayDeque;
import java.util.Arrays;
import java.util.HashSet;
import java.util.HashMap;

import static android.view.ViewGroup.LayoutParams.MATCH_PARENT;
import static android.view.ViewGroup.LayoutParams.WRAP_CONTENT;
import static java.nio.charset.StandardCharsets.UTF_8;

/** One live Zig tree on the UI thread. Load the host library before construction. */
public final class BurinComponents extends ScrollView {
    public interface Effects {
        /** 2 opens path, 3 submits the URL-encoded body. Schedule network work off-thread. */
        void handle(int action, String path, String body);
    }

    private static final int END = 0, APP = 1, NAV = 2, PAGE = 3, PANEL = 4,
            COLUMN = 5, ROW = 6, CARD = 7, HEADING = 8, TITLE = 9, TEXT = 10,
            CAPTION = 11, LINK = 12, FORM = 13, TEXTAREA = 14, SUBMIT = 15;
    // Order matches the style array in burin_components_jni.c.
    private static final int FG = 0, BG = 1, BORDER = 2, SIZE = 3, WEIGHT = 4,
            PAD = 5, GAP = 6, RADIUS = 7, STROKE = 8, MIN_HEIGHT = 9, ALIGN = 10;

    private static final int SCROLL_ID = 11, ARRANGED = 12, SCROLL = 13, COLLAPSE = 14,
            VIEWPORT = 15, HEIGHT = 16, TRACKED = 17, LAYOUT_FIELDS = 11;
    private static native boolean distribute(int[] layouts, float[] sizes, float available);
    private native boolean render();
    private static native boolean password(int id);
    private static native boolean edit(int id, byte[] value);
    private static native int activate(int id);
    private static native byte[] payload(boolean body);

    private final Effects effects;
    private final ArrayDeque<Slot> parents = new ArrayDeque<>();
    private final HashSet<EditText> rejected = new HashSet<>();
    // The native ABI owns one UI-thread model. Never let a superseded Activity
    // or a removed control write into its successor, even during a rebuild.
    private static Object activeOwner;
    private final Object owner = new Object();
    private boolean rendering;

    private int viewportWidth, viewportHeight;

    @Override protected void onMeasure(int width, int height) {
        int w = Math.max(0, MeasureSpec.getSize(width) - getPaddingLeft() - getPaddingRight());
        int h = Math.max(0, MeasureSpec.getSize(height) - getPaddingTop() - getPaddingBottom());
        if (viewportWidth != w || viewportHeight != h) {
            viewportWidth = w;
            viewportHeight = h;
            // A ScrollView can pass identical UNSPECIFIED specs across IME resizes.
            invalidateMeasures(this);
        }
        super.onMeasure(width, height);
    }

    private static void invalidateMeasures(ViewGroup group) {
        for (int i = 0; i < group.getChildCount(); i++) {
            View child = group.getChildAt(i);
            child.forceLayout();
            if (child instanceof ViewGroup) invalidateMeasures((ViewGroup)child);
        }
    }

    private final HashMap<Integer, Point> offsets = new HashMap<>();

    private void rememberScroll(ViewGroup group) {
        if (group instanceof Pane) {
            int id = ((Pane)group).content.slot.style[SCROLL_ID];
            if (id != 0) offsets.put(id, new Point(group.getChildAt(0).getScrollX(),
                    group.getScrollY()));
        }
        for (int i = 0; i < group.getChildCount(); i++) {
            View child = group.getChildAt(i);
            if (child instanceof ViewGroup) rememberScroll((ViewGroup)child);
        }
    }

    private static int exact(int size) {
        return MeasureSpec.makeMeasureSpec(Math.max(0, size), MeasureSpec.EXACTLY);
    }

    // Keep the native scroll container mounted across breakpoint changes.
    // Its child can exceed the viewport even when tracks have a finite budget.
    private final class Pane extends ScrollView {
        final Tracks content;
        Point restore;

        Pane(Tracks tracks) {
            super(BurinComponents.this.getContext());
            content = tracks;
            restore = offsets.get(tracks.slot.style[SCROLL_ID]);
            setNestedScrollingEnabled(true);
            if (tracks.slot.role == ROW) {
                HorizontalScrollView across = new HorizontalScrollView(getContext());
                across.addView(tracks, WRAP_CONTENT, WRAP_CONTENT);
                addView(across, MATCH_PARENT, WRAP_CONTENT);
            } else {
                addView(tracks, MATCH_PARENT, WRAP_CONTENT);
            }
        }

        @Override protected void onMeasure(int width, int height) {
            int limit = content.limit(height);
            // HorizontalScrollView measures its child with unspecified width.
            int span = MeasureSpec.getMode(width) == MeasureSpec.UNSPECIFIED
                    ? -1 : MeasureSpec.getSize(width);
            if (content.scrollBudget != limit || content.scrollWidth != span) {
                content.scrollWidth = span;
                getChildAt(0).forceLayout();
                content.scrollBudget = limit;
                content.forceLayout();
            }
            super.onMeasure(width, limit < 0 ? height : exact(limit));
        }

        @Override protected void onLayout(boolean changed, int l, int t, int r, int b) {
            super.onLayout(changed, l, t, r, b);
            if (restore != null) {
                scrollTo(0, restore.y);
                if (getChildAt(0) instanceof HorizontalScrollView)
                    getChildAt(0).scrollTo(restore.x, 0);
                restore = null;
            }
        }
    }

    private final class Tracks extends ViewGroup {
        final Slot slot;
        int scrollBudget = -1, scrollWidth = -1;
        boolean row;
        int[] layouts = new int[0];
        float[] sizes = new float[0];

        Tracks(Slot slot) {
            super(BurinComponents.this.getContext());
            this.slot = slot;
        }

        boolean collapsed() {
            return viewportWidth < dp(slot.style[COLLAPSE]);
        }

        int limit(int spec) {
            if (MeasureSpec.getMode(spec) == MeasureSpec.EXACTLY) return MeasureSpec.getSize(spec);
            if (collapsed()) return -1;
            int[] s = slot.style;
            if (s[VIEWPORT] == 0 && s[HEIGHT] == 0) return -1;
            return resolveSize(s[VIEWPORT] != 0 ? viewportHeight : dp(s[HEIGHT]), spec);
        }

        @Override protected void onMeasure(int width, int height) {
            int[] s = slot.style;
            boolean active = !collapsed();
            row = active && slot.role == ROW;
            int n = getChildCount(), pad = getPaddingLeft() + getPaddingRight();
            int gaps = Math.max(0, n - 1) * dp(s[GAP]);
            int w = MeasureSpec.getMode(width) == MeasureSpec.UNSPECIFIED
                    ? -1 : Math.max(0, MeasureSpec.getSize(width) - pad);
            if (w < 0 && scrollWidth >= 0) w = Math.max(0, scrollWidth - pad);
            int h = s[SCROLL] != 0 ? scrollBudget : limit(height);
            int innerH = h < 0 ? -1 : Math.max(0, h - pad);
            float density = getResources().getDisplayMetrics().density;
            if (sizes.length != n) {
                layouts = new int[n * LAYOUT_FIELDS];
                sizes = new float[n];
            }
            boolean tracked = false;
            for (int i = 0; i < n; i++) {
                View child = getChildAt(i);
                int[] fields = ((Slot)child.getTag()).style;
                System.arraycopy(fields, SCROLL_ID, layouts, i * LAYOUT_FIELDS, LAYOUT_FIELDS);
                tracked |= fields[TRACKED] != 0;
                child.measure(row || w < 0 ? 0 : exact(w), 0);
                sizes[i] = (row ? child.getMeasuredWidth() : child.getMeasuredHeight()) / density;
            }
            int budget = row ? w : innerH;
            boolean solved = active && tracked && distribute(layouts, sizes,
                    budget < 0 ? -1 : Math.max(0, budget - gaps) / density);
            int main = gaps, cross = 0;
            float end = 0;
            for (int i = 0; i < n; i++) {
                View child = getChildAt(i);
                int start = Math.round(end);
                end += sizes[i] * density;
                int cell = Math.round(end) - start;
                if (row) {
                    int[] fields = ((Slot)child.getTag()).style;
                    boolean stretch = innerH >= 0 && fields[ARRANGED] != 0
                            && fields[HEIGHT] == 0 && fields[VIEWPORT] == 0;
                    child.measure(solved ? exact(cell) : 0, stretch ? exact(innerH) : 0);
                } else if (solved) {
                    child.measure(w < 0 ? 0 : exact(w), exact(cell));
                }
                main += row ? child.getMeasuredWidth() : child.getMeasuredHeight();
                cross = Math.max(cross, row ? child.getMeasuredHeight() : child.getMeasuredWidth());
            }
            int desired = Math.max(getMinimumHeight(), pad + (row ? cross : main));
            if (h >= 0) desired = s[SCROLL] != 0 ? Math.max(h, desired) : h;
            int desiredWidth = Math.max(scrollWidth, pad + (row ? main : cross));
            setMeasuredDimension(resolveSize(desiredWidth, width),
                    resolveSize(desired, height));
        }

        @Override protected void onLayout(boolean changed, int l, int t, int r, int b) {
            boolean rtl = getLayoutDirection() == LAYOUT_DIRECTION_RTL;
            int x = rtl ? r - l - getPaddingRight() : getPaddingLeft();
            int y = getPaddingTop(), gap = dp(slot.style[GAP]);
            for (int i = 0; i < getChildCount(); i++) {
                View child = getChildAt(i);
                int w = child.getMeasuredWidth(), h = child.getMeasuredHeight();
                int left = rtl ? x - w : x;
                child.layout(left, y, left + w, y + h);
                if (row) x += rtl ? -w - gap : w + gap;
                else y += h + gap;
            }
        }
    }


    @Override protected void onAttachedToWindow() {
        super.onAttachedToWindow();
        activeOwner = owner;
    }

    @Override protected void onDetachedFromWindow() {
        if (activeOwner == owner) activeOwner = null;
        super.onDetachedFromWindow();
    }

    private boolean live(View view) {
        return !rendering && activeOwner == owner && view.isAttachedToWindow();
    }

    // Each mounted child owns its render inputs. A changed ancestor (including
    // the page path or form action) replaces its whole subtree. A compatible
    // sibling keeps its native identity, selection and InputConnection.
    private static final class Slot {
        final int role, id;
        final String label, value;
        final int[] style;
        ViewGroup box;
        EditText editor;
        int next;

        Slot(int role, int id, String label, String value, int[] style) {
            this.role = role;
            this.id = id;
            this.label = label;
            this.value = role == TEXTAREA ? null : value;
            this.style = style;
        }

        boolean compatible(int[] incoming) {
            // Track and size changes only need a new measure pass.
            for (int i = 0; i <= SCROLL; i++)
                if (style[i] != incoming[i]) return false;
            return true;
        }

        boolean matches(int role, int id, String label, String value, int[] style) {
            return this.role == role && this.id == id && this.label.equals(label)
                    && compatible(style)
                    && (editor == null ? value.equals(this.value) : value.contentEquals(editor.getText()));
        }
    }

    public BurinComponents(Context context, Effects effects) {
        super(context);
        this.effects = effects;
        setFillViewport(true);
        if (Build.VERSION.SDK_INT >= 30) {
            setOnApplyWindowInsetsListener((view, insets) -> {
                android.graphics.Insets safe = insets.getInsets(WindowInsets.Type.systemBars()
                        | WindowInsets.Type.displayCutout() | WindowInsets.Type.ime());
                setPadding(safe.left, safe.top, safe.right, safe.bottom);
                return insets;
            });
        } else {
            setFitsSystemWindows(true);
        }
        rebuild();
    }

    private String pagePath;

    private void rebuild() {
        String previousPath = pagePath;
        rememberScroll(this);
        rendering = true;
        boolean ok;
        try {
            ok = render() && parents.isEmpty() && getChildCount() == 1;
        } finally {
            offsets.clear();
            rendering = false;
        }
        if (ok) {
            // The outer ScrollView survives navigation. Pane offsets are independent.
            if (!java.util.Objects.equals(previousPath, pagePath)) scrollTo(0, 0);
        } else {
            pagePath = null;
            rejected.clear();
            parents.clear();
            removeAllViews();
            TextView error = new TextView(getContext());
            error.setText("Unable to display the component tree.");
            addView(error);
        }
    }

    private void perform(int id) {
        if (!rejected.isEmpty()) {
            EditText field = rejected.iterator().next();
            field.requestFocus();
            field.setError("Could not save this edit.");
            return;
        }
        int action = activate(id);
        switch (action) {
            case 0: return;
            case 1: rebuild(); return;
            case 2: case 3:
                effects.handle(action, new String(payload(false), UTF_8),
                        action == 3 ? new String(payload(true), UTF_8) : null);
                return;
            default:
                Toast.makeText(getContext(), action == -2 ? "Complete all required fields."
                        : action == -3 ? "Capacity exceeded." : "Invalid action.",
                        Toast.LENGTH_LONG).show();
        }
    }

    private int dp(int points) {
        return Math.round(points * getResources().getDisplayMetrics().density);
    }

    private static int gravity(int align) {
        return align == 1 ? Gravity.CENTER_HORIZONTAL : align == 2 ? Gravity.END : Gravity.START;
    }

    private void style(View view, int[] s) {
        GradientDrawable shape = new GradientDrawable();
        int foreground = Integer.rotateRight(s[FG], 8);
        shape.setColor(Integer.rotateRight(s[BG], 8));
        shape.setStroke(dp(s[STROKE]), Integer.rotateRight(s[BORDER], 8));
        shape.setCornerRadius(dp(s[RADIUS]));
        view.setBackgroundTintList(null);
        if (view instanceof Button || view instanceof EditText) {
            view.setStateListAnimator(null);
            view.setElevation(0);
            int ripple = (foreground & 0xffffff) | 0x30000000;
            view.setBackground(new RippleDrawable(ColorStateList.valueOf(ripple), shape, null));
        } else {
            view.setBackground(shape);
        }
        int p = dp(s[PAD]);
        view.setPadding(p, p, p, p);
        view.setMinimumHeight(dp(s[MIN_HEIGHT]));
        if (view instanceof TextView) {
            TextView text = (TextView)view;
            text.setMinWidth(0);
            text.setMinHeight(dp(s[MIN_HEIGHT]));
            text.setTextColor(foreground);
            text.setTextSize(s[SIZE]);
            int weight = Math.max(1, Math.min(1000, s[WEIGHT]));
            text.setTypeface(Build.VERSION.SDK_INT >= 28
                    ? Typeface.create(Typeface.DEFAULT, weight, false)
                    : weight >= 600 ? Typeface.DEFAULT_BOLD : Typeface.DEFAULT);
            text.setGravity(gravity(s[ALIGN]) |
                    (view instanceof EditText ? Gravity.TOP : Gravity.CENTER_VERTICAL));
        }
    }

    private void attach(View child, Slot slot) {
        child.setTag(slot);
        Slot parent = parents.peek();
        if (parent == null) {
            addView(child, MATCH_PARENT, WRAP_CONTENT);
            return;
        }
        if (parent.box instanceof Tracks) {
            parent.box.addView(child, parent.next - 1, new ViewGroup.LayoutParams(
                    WRAP_CONTENT, WRAP_CONTENT));
            return;
        }
        boolean row = ((LinearLayout)parent.box).getOrientation() == LinearLayout.HORIZONTAL;
        LinearLayout.LayoutParams params = new LinearLayout.LayoutParams(
                row ? WRAP_CONTENT : MATCH_PARENT, WRAP_CONTENT);
        int index = parent.next - 1;
        if (index > 0) {
            int gap = dp(parent.style[GAP]);
            if (row) params.setMarginStart(gap);
            else params.topMargin = gap;
        }
        parent.box.addView(child, index, params);
    }

    // JNI supplies fresh arrays for every element. No native references escape.
    private void append(int role, int id, byte[] text, byte[] value, int[] s) {
        if (role == END) {
            Slot parent = parents.pop();
            int extra = parent.box.getChildCount() - parent.next;
            if (extra > 0) parent.box.removeViews(parent.next, extra);
            return;
        }
        Context context = getContext();
        String label = new String(text, UTF_8);
        String data = new String(value, UTF_8);
        if (role == PAGE) pagePath = data;
        Slot parent = parents.peek();
        ViewGroup container = parent == null ? this : parent.box;
        int index = parent == null ? 0 : parent.next++;
        View previous = container.getChildAt(index);
        if (previous != null) {
            if (previous.getTag() instanceof Slot) {
                Slot old = (Slot)previous.getTag();
                if (old.matches(role, id, label, data, s)) {
                    if (!Arrays.equals(old.style, s)) {
                        System.arraycopy(s, 0, old.style, 0, s.length);
                        previous.requestLayout();
                        if (old.box != null) old.box.requestLayout();
                    }
                    if (old.box != null) {
                        old.next = 0;
                        parents.push(old);
                    }
                    return;
                }
            }
            container.removeViewAt(index);
        }
        Slot slot = new Slot(role, id, label, data, s);
        switch (role) {
            case APP: case NAV: case PAGE: case PANEL: case COLUMN: case ROW: case CARD: case FORM:
                if (s[ARRANGED] != 0) {
                    Tracks tracks = new Tracks(slot);
                    slot.box = tracks;
                    style(tracks, s);
                    attach(s[SCROLL] != 0 ? new Pane(tracks) : tracks, slot);
                    parents.push(slot);
                    return;
                }
                LinearLayout box = new LinearLayout(context);
                boolean horizontal = role == ROW || role == NAV;
                box.setOrientation(horizontal ? LinearLayout.HORIZONTAL : LinearLayout.VERTICAL);
                box.setGravity(Gravity.TOP | gravity(s[ALIGN]));
                slot.box = box;
                // Extend the app background under the window insets without painting it twice.
                if (role == APP && s[RADIUS] == 0) {
                    setBackgroundColor(Integer.rotateRight(s[BG], 8));
                    s = s.clone();
                    s[BG] = 0;
                } else if (role == APP) {
                    setBackground(null);
                }
                style(box, s);
                if (role == PAGE && Build.VERSION.SDK_INT >= 28) box.setAccessibilityPaneTitle(label);
                if (horizontal) {
                    HorizontalScrollView scroll = new HorizontalScrollView(context);
                    scroll.setFillViewport(true);
                    scroll.addView(box, WRAP_CONTENT, WRAP_CONTENT);
                    attach(scroll, slot);
                } else {
                    attach(box, slot);
                }
                parents.push(slot);
                return;
            case TEXTAREA:
                EditText field = new EditText(context);
                field.setId(View.generateViewId());
                if (password(id)) {
                    field.setSingleLine(true);
                    field.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_PASSWORD);
                    field.setSaveEnabled(false);
                } else {
                    field.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_MULTI_LINE);
                }
                slot.editor = field;
                field.setText(data);
                style(field, s);
                field.addTextChangedListener(new TextWatcher() {
                    public void beforeTextChanged(CharSequence t, int start, int count, int after) {}
                    public void onTextChanged(CharSequence t, int start, int before, int count) {}
                    public void afterTextChanged(Editable t) {
                        // Forward composing text without replacing the Editable or its spans.
                        if (!live(field)) return;
                        if (edit(id, t.toString().getBytes(UTF_8))) {
                            if (rejected.remove(field)) field.setError(null);
                        } else {
                            rejected.add(field);
                            field.setError("Could not save this edit.");
                        }
                    }
                });
                if (label.isEmpty()) {
                    attach(field, slot);
                } else {
                    LinearLayout group = new LinearLayout(context);
                    group.setOrientation(LinearLayout.VERTICAL);
                    TextView caption = new TextView(context);
                    caption.setText(label);
                    caption.setLabelFor(field.getId());
                    caption.setTextColor(field.getCurrentTextColor());
                    caption.setTextSize(s[SIZE]);
                    caption.setTypeface(field.getTypeface());
                    caption.setGravity(gravity(s[ALIGN]));
                    group.addView(caption, MATCH_PARENT, WRAP_CONTENT);
                    LinearLayout.LayoutParams params = new LinearLayout.LayoutParams(
                            MATCH_PARENT, WRAP_CONTENT);
                    params.topMargin = dp(s[GAP]);
                    group.addView(field, params);
                    attach(group, slot);
                }
                return;
            case LINK: case SUBMIT:
                Button button = new Button(context);
                button.setAllCaps(false);
                button.setText(label);
                style(button, s);
                button.setOnClickListener(v -> {
                    if (live(v)) perform(id);
                });
                attach(button, slot);
                return;
            case HEADING: case TITLE: case TEXT: case CAPTION:
                TextView leaf = new TextView(context);
                leaf.setText(label);
                style(leaf, s);
                if (Build.VERSION.SDK_INT >= 28 && (role == HEADING || role == TITLE))
                    leaf.setAccessibilityHeading(true);
                attach(leaf, slot);
        }
    }
}
