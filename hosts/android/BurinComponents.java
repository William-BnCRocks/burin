package com.burin.ui;

import android.content.Context;
import android.content.res.ColorStateList;
import android.graphics.Point;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.graphics.drawable.RippleDrawable;
import android.os.Build;
import android.os.Bundle;
import android.os.SystemClock;
import android.text.Editable;
import android.text.InputType;
import android.text.InputFilter;
import android.text.NoCopySpan;
import android.text.SpanWatcher;
import android.text.Spannable;
import android.text.Spanned;
import android.text.TextWatcher;
import android.view.Gravity;
import android.view.KeyEvent;
import android.view.WindowManager;
import android.view.accessibility.AccessibilityEvent;
import android.view.accessibility.AccessibilityNodeInfo;
import android.view.inputmethod.BaseInputConnection;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.InputMethodManager;
import android.view.View;
import android.view.ViewGroup;
import android.view.ViewTreeObserver;
import android.view.WindowInsets;
import android.widget.AdapterView;
import android.widget.ArrayAdapter;
import android.widget.Button;
import android.widget.CheckBox;
import android.widget.Spinner;
import android.widget.EditText;
import android.widget.HorizontalScrollView;
import android.widget.LinearLayout;
import android.widget.PopupWindow;
import android.widget.RadioButton;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;

import java.lang.ref.WeakReference;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.HashMap;
import java.util.HashSet;
import java.util.Locale;
import java.util.Map;
import java.util.Objects;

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
    private static final int CHOICE = 22, STATE = 23, OPTIONS = 24;
    private static final int CHECKBOX = 1, SELECT = 2;
    private static native byte[] optionLabel(int id, int index);
    private static native boolean selectOption(int id, int index);
    private static native boolean distribute(int[] layouts, float[] sizes, float available);
    private native boolean render();
    private static native long recordOwner(int id);
    private static native boolean password(int id);
    private static native boolean edit(int id, byte[] value);
    private static native boolean submitsEditor(int submitId, int editorId);
    private static native int activate(int id);
    private static native int activateAtWidth(int id, float width);
    private static native byte[] payload(boolean body);
    private static native int viewport(float width);
    private static native float acceptedViewport();
    private static native int maxWidth();

    private final Effects effects;
    private final ArrayDeque<Slot> parents = new ArrayDeque<>();
    private final HashSet<EditText> rejected = new HashSet<>();
    private final HashMap<String, Typeface> fonts = new HashMap<>();
    // The native ABI owns one UI-thread model. Never let a superseded Activity
    // or a removed control write into its successor, even during a rebuild.
    private static WeakReference<BurinComponents> activeOwner = new WeakReference<>(null);
    private boolean rendering;

    private int viewportWidth, viewportHeight;
    // The authored app content limit in dp, or zero for the full width.
    private int maxContentWidth;
    // Logical widths in dp. The model value is process-wide like the model;
    // the rendered value is the bound this view's tree was projected with.
    private static float modelWidth = Float.NaN;
    private float renderedWidth = Float.NaN;
    // A width the model refused because its projection overflowed. It is
    // retried after an accepted edit or rebuild, not on every frame.
    private static float refusedWidth = Float.NaN;
    // Edits and navigations by any view advance the model. A view whose tree
    // is older refreshes before its next draw; one behind a navigation remounts.
    private static int generation, navigations;
    private int renderedGeneration, renderedNavigations;
    // A width that arrived while the focused editor was composing. The
    // projection stays until composition ends, with or without a text change.
    private boolean viewportPending;
    private final SpanWatcher composition = new Composition();

    private final class Composition implements SpanWatcher, NoCopySpan {
        public void onSpanAdded(Spannable text, Object what, int start, int end) {}
        public void onSpanChanged(Spannable text, Object what, int s, int e, int st, int en) {}
        public void onSpanRemoved(Spannable text, Object what, int start, int end) {
            if (viewportPending) invalidate();
        }
    }

    private void watchComposition(Editable text) {
        if (text.getSpanStart(composition) < 0)
            text.setSpan(composition, 0, text.length(), Spanned.SPAN_INCLUSIVE_INCLUSIVE);
    }

    private boolean composing() {
        View focus = findFocus();
        return focus instanceof EditText
                && BaseInputConnection.getComposingSpanStart(((EditText)focus).getText()) >= 0;
    }

    private boolean resizing;
    // Editors outside the viewport, by ID, with their Editable and selection.
    private final HashMap<Integer, Slot> retained = new HashMap<>();
    // The outgoing tracks may briefly give a surviving field zero width.
    // Android clears its focus during layout, before the pre-draw projection.
    private View collapsedFocus;
    private View restoreFocus;
    // Measure only records the size. The tree changes before the next draw.
    private final ViewTreeObserver.OnPreDrawListener fit = () -> !fitViewport();

    @Override protected void onMeasure(int width, int height) {
        int w = Math.max(0, MeasureSpec.getSize(width) - getPaddingLeft() - getPaddingRight());
        int h = Math.max(0, MeasureSpec.getSize(height) - getPaddingTop() - getPaddingBottom());
        if (viewportWidth != w || viewportHeight != h) {
            viewportWidth = w;
            viewportHeight = h;
            // A ScrollView can pass identical UNSPECIFIED specs across IME resizes.
            invalidateMeasures(this);
        }
        centerApp();
        super.onMeasure(width, height);
    }

    // The app box keeps the full width, background and breakpoints. Only its
    // horizontal padding grows so the content stays within the authored limit.
    private void centerApp() {
        Object tag = getChildCount() == 1 ? getChildAt(0).getTag() : null;
        if (!(tag instanceof Slot) || ((Slot)tag).role != APP) return;
        Slot app = (Slot)tag;
        int pad = dp(app.style[PAD]);
        int extra = maxContentWidth == 0 ? 0
                : Math.max(0, viewportWidth - 2 * pad - dp(maxContentWidth));
        int left = pad + extra / 2, right = pad + extra - extra / 2;
        ViewGroup box = app.box;
        if (box.getPaddingLeft() != left || box.getPaddingRight() != right)
            box.setPadding(left, box.getPaddingTop(), right, box.getPaddingBottom());
    }

    @Override protected void onLayout(boolean changed, int l, int t, int r, int b) {
        View before = changed && live(this) ? findFocus() : null;
        super.onLayout(changed, l, t, r, b);
        if (before != null && before.getWidth() == 0 && !before.hasFocus())
            collapsedFocus = before;
        View restore = restoreFocus;
        restoreFocus = null;
        if (restore != null && live(restore) && mounted(restore) && restore.getWidth() > 0
                && getRootView().findFocus() == null)
            restore.requestFocus();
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
            int padY = getPaddingTop() + getPaddingBottom();
            int gaps = Math.max(0, n - 1) * dp(s[GAP]);
            int w = MeasureSpec.getMode(width) == MeasureSpec.UNSPECIFIED
                    ? -1 : Math.max(0, MeasureSpec.getSize(width) - pad);
            if (w < 0 && scrollWidth >= 0) w = Math.max(0, scrollWidth - pad);
            int h = s[SCROLL] != 0 ? scrollBudget : limit(height);
            int innerH = h < 0 ? -1 : Math.max(0, h - padY);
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
            int desired = Math.max(getMinimumHeight(), padY + (row ? cross : main));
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
        BurinComponents previous = activeOwner.get();
        if (previous != null && previous != this) previous.retire();
        activeOwner = new WeakReference<>(this);
        getViewTreeObserver().addOnPreDrawListener(fit);
        if (commands != null) post(commands::refresh);
    }

    @Override protected void onDetachedFromWindow() {
        getViewTreeObserver().removeOnPreDrawListener(fit);
        retire();
        super.onDetachedFromWindow();
    }

    private void retire() {
        if (activeOwner.get() != this) return;
        activeOwner.clear();
        collapsedFocus = restoreFocus = null;
        if (commands != null) commands.detach();
    }

    private boolean live(View view) {
        return !rendering && activeOwner.get() == this && view.isAttachedToWindow();
    }

    // Each mounted child owns its render inputs. A changed ancestor (including
    // the page path or form action) replaces its whole subtree. A compatible
    // sibling keeps its native identity, selection and InputConnection.
    private static final class Slot {
        final int role, id;
        final long owner;
        String label, value, fontFamily;
        Typeface registeredFont;
        final int[] style;
        ViewGroup box;
        View view;
        EditText editor;
        Spinner spinner;
        String[] options;
        final boolean masked;
        boolean refused;
        // The control ID, or the first one inside a container. Zero when absent.
        int key;
        int next;

        Slot(Element r, String fontFamily, Typeface registeredFont) {
            role = r.role;
            id = r.id;
            owner = r.owner;
            masked = r.masked;
            label = r.label;
            value = role == TEXTAREA ? null : r.value;
            style = r.style;
            this.fontFamily = fontFamily;
            this.registeredFont = registeredFont;
        }

        boolean currentOwner() {
            return id == 0 || owner == recordOwner(id);
        }

        boolean compatible(Element r) {
            return masked == r.masked && sameStyle(r.style);
        }

        boolean sameStyle(int[] incoming) {
            // Track and size changes only need a new measure pass.
            for (int i = 0; i <= SCROLL; i++)
                if (style[i] != incoming[i]) return false;
            return true;
        }

        // A font change is presentation only. Keep the native input connection
        // and apply the current registration even after the editor was hidden.
        void updateFont(String family, Typeface registered) {
            if (Objects.equals(fontFamily, family) && Objects.equals(registeredFont, registered)) return;
            fontFamily = family;
            registeredFont = registered;
            if (editor != null) {
                applyTypeface(editor, family, registered, style[WEIGHT]);
                if (view != editor)
                    applyTypeface((TextView)((ViewGroup)view).getChildAt(0),
                            family, registered, style[WEIGHT]);
            } else if (spinner != null) {
                TextView caption = (TextView)((ViewGroup)view).getChildAt(0);
                applyTypeface(caption, family, registered, style[WEIGHT]);
                View selected = spinner.getSelectedView();
                if (selected instanceof TextView)
                    ((TextView)selected).setTypeface(caption.getTypeface());
            } else if (view instanceof TextView) {
                applyTypeface((TextView)view, family, registered, style[WEIGHT]);
            }
        }
    }

    // One projected element. The whole projection is copied and checked before
    // any view changes, so a malformed tree never leaves a partial mount.
    private static final class Element {
        final int role, id;
        final long owner;
        final boolean masked;
        final String label, value, family;
        final int[] style;
        final String[] options;
        int parent = -1, key;

        Element(int role, int id, String label, String value, int[] style,
                String family, String[] options) {
            this.role = role;
            this.id = id;
            owner = id == 0 ? 0 : recordOwner(id);
            masked = role == TEXTAREA && password(id);
            this.label = label;
            this.value = value;
            this.style = style;
            this.family = family;
            this.options = options;
        }
    }

    private final ArrayList<Element> records = new ArrayList<>();
    // (parent record, key) to the sibling record holding it. Key zero marks
    // a parent with a repeated key, whose children match by position only.
    private final HashMap<Long, Integer> keys = new HashMap<>();
    private int current;
    private boolean malformed;
    // The focus resize() restores. Reordering never detaches its subtree.
    private View anchor;

    public BurinComponents(Context context, Effects effects) {
        this(context, effects, null);
    }

    /** Optional caller-owned Typefaces keyed by native family name, with native fallback. */
    public BurinComponents(Context context, Effects effects, Map<String, Typeface> fonts) {
        super(context);
        this.effects = effects;
        commands = commandGet(0, 0) == 0 ? null : new Commands();
        if (fonts != null) {
            for (Map.Entry<String, Typeface> entry : fonts.entrySet()) {
                String key = familyKey(entry.getKey());
                if (key != null && entry.getValue() != null) {
                    this.fonts.put(key, entry.getValue());
                }
            }
        }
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

    private static native int commandEvent(int kind, int arg, byte[] text);
    private static native int commandGet(int kind, int index);
    private static native byte[] commandText(int kind, int index);

    private final Commands commands;

    private void enter(Slot slot) {
        slot.next = 0;
        parents.push(slot);
    }

    @Override public boolean dispatchKeyEvent(KeyEvent event) {
        return (commands != null && commands.key(event, findFocus())) || super.dispatchKeyEvent(event);
    }

    @Override public boolean dispatchKeyShortcutEvent(KeyEvent event) {
        return (commands != null && commands.key(event, findFocus())) || super.dispatchKeyShortcutEvent(event);
    }

    // The Zig model owns filtering, enabled state, routing, shortcuts and timeouts.
    // Keep Android's input connection alive as results change under the query.
    private final class Commands {
        private static final int QUERY = 2, CHOOSE = 3, DISMISS = 4,
                KEY = 5, TICK = 6, DISMISS_NOTICE = 7;
        private Button close;
        private View previousFocus;
        private PopupWindow popup, notice;
        private LinearLayout results;
        private EditText search;
        private int mode, sequence, announcedSequence;
        private long lastTick = SystemClock.uptimeMillis();
        private final Runnable tick = () -> {
            if (!live(BurinComponents.this) || notice == null) return;
            advanceNotices();
            updateNotice();
        };

        private void advanceNotices() {
            long now = SystemClock.uptimeMillis();
            int elapsed = (int)Math.min(0xffffffffL, now - lastTick);
            lastTick = now;
            if (commandGet(5, 0) != 0) commandEvent(TICK, elapsed, null);
        }

        private String text(int kind, int index) {
            return new String(commandText(kind, index), UTF_8);
        }

        private View control(View view, int id) {
            Object tag = view.getTag();
            if (tag instanceof Slot && ((Slot)tag).id == id) {
                Slot slot = (Slot)tag;
                if (slot.spinner != null) return slot.spinner;
                return slot.editor != null ? slot.editor : view;
            }
            if (view instanceof ViewGroup) {
                ViewGroup group = (ViewGroup)view;
                for (int i = 0; i < group.getChildCount(); i++) {
                    View hit = control(group.getChildAt(i), id);
                    if (hit != null) return hit;
                }
            }
            return null;
        }

        private int nativeFocusId(View view) {
            while (view != null && view != BurinComponents.this) {
                Object tag = view.getTag();
                if (tag instanceof Slot && ((Slot)tag).id != 0) return ((Slot)tag).id;
                view = view.getParent() instanceof View ? (View)view.getParent() : null;
            }
            return 0;
        }

        // Apps place any number of openers in the tree, or none. Without a
        // visible opener, use the focused control or the mounted view.
        private View opener() {
            int id = commandGet(9, 0);
            View view = id == 0 ? null : control(BurinComponents.this, id);
            if (canRestore(view)) return view;
            view = findFocus();
            if (view != null) return view;
            return getChildCount() == 1 ? getChildAt(0) : BurinComponents.this;
        }

        private boolean canRestore(View view) {
            return view != null && view.isAttachedToWindow() && view.isShown()
                    && view.isEnabled() && view.isFocusable();
        }

        private boolean send(int kind, int arg, byte[] data) {
            if (!live(BurinComponents.this)) return false;
            if (kind == CHOOSE || kind == KEY || kind == DISMISS_NOTICE) {
                advanceNotices();
                if (sequence != commandGet(5, 0)) updateNotice();
                if (kind == DISMISS_NOTICE && arg != sequence) return false;
            }
            if (kind == KEY && mode == 0) commandEvent(9, nativeFocusId(findFocus()), null);
            int effect = commandEvent(kind, arg, data);
            if (effect == 0) return false;
            if (effect == 2) {
                int id = commandGet(10, 0);
                View target = id == 0 ? null : control(BurinComponents.this, id);
                if (target != null) perform(target);
            }
            if (live(BurinComponents.this)) {
                if (kind == DISMISS_NOTICE) updateNotice();
                else if (kind == KEY && mode != 0 && ((arg & 255) == 38 || (arg & 255) == 40))
                    updateSelection();
                else {
                    // A popover can open another popover with a new anchor.
                    if (mode == 2 && commandGet(1, 0) == 2) closePopup();
                    refresh();
                }
            }
            return true;
        }

        boolean key(KeyEvent event, View focus) {
            if (event.getAction() != KeyEvent.ACTION_DOWN || event.getRepeatCount() != 0
                    || (event.getFlags() & KeyEvent.FLAG_SOFT_KEYBOARD) != 0) return false;
            boolean editing = focus instanceof EditText;
            if (editing && BaseInputConnection.getComposingSpanStart(((EditText)focus).getText()) >= 0)
                return false;
            int code = event.getKeyCode();
            int key;
            if (code >= KeyEvent.KEYCODE_A && code <= KeyEvent.KEYCODE_Z)
                key = 'a' + code - KeyEvent.KEYCODE_A;
            else if (code >= KeyEvent.KEYCODE_0 && code <= KeyEvent.KEYCODE_9)
                key = '0' + code - KeyEvent.KEYCODE_0;
            else switch (code) {
                case KeyEvent.KEYCODE_ENTER: case KeyEvent.KEYCODE_NUMPAD_ENTER: key = 13; break;
                case KeyEvent.KEYCODE_ESCAPE: key = 27; break;
                case KeyEvent.KEYCODE_DPAD_UP: key = 38; break;
                case KeyEvent.KEYCODE_DPAD_DOWN: key = 40; break;
                default: return false;
            }
            if (key == 13 && focus instanceof Button && !(focus instanceof RadioButton))
                return false;
            if (event.isShiftPressed()) key |= 256;
            if (event.isCtrlPressed()) key |= 512;
            if (event.isAltPressed()) key |= 1024;
            if (event.isMetaPressed()) key |= 2048;
            if (editing) key |= 4096;
            return send(KEY, key, null);
        }

        private LinearLayout panel() {
            LinearLayout box = new LinearLayout(getContext()) {
                @Override public boolean dispatchKeyEvent(KeyEvent event) {
                    return (live(this) && key(event, findFocus())) || super.dispatchKeyEvent(event);
                }
                @Override public boolean dispatchKeyShortcutEvent(KeyEvent event) {
                    return (live(this) && key(event, findFocus())) || super.dispatchKeyShortcutEvent(event);
                }
            };
            box.setOrientation(LinearLayout.VERTICAL);
            android.content.res.TypedArray theme = getContext().obtainStyledAttributes(
                    new int[] { android.R.attr.colorBackground });
            box.setBackgroundColor(theme.getColor(0, 0));
            theme.recycle();
            return box;
        }

        private void closePopup() {
            if (popup != null) {
                popup.setOnDismissListener(null);
                popup.dismiss();
                popup = null;
            }
            close = null;
            results = null;
            search = null;
        }

        void detach() {
            closePopup();
            mode = 0;
            previousFocus = null;
            clearNotice();
            // Retire only transient state. Dismissing one notice can reveal another.
            if (commandGet(1, 0) != 0) commandEvent(DISMISS, 0, null);
            while (commandGet(5, 0) != 0) {
                if (commandEvent(DISMISS_NOTICE, 0, null) == 0) break;
            }
        }

        void refresh() {
            if (!live(BurinComponents.this)) return;
            int next = commandGet(1, 0);
            if (next != mode || (next != 0 && popup == null)) {
                if (mode == 0) previousFocus = findFocus();
                closePopup();
                mode = next;
                if (next != 0) {
                    openPopup();
                } else {
                    // Touch opens leave no native focus. Never let a container
                    // pass focus to an arbitrary descendant such as an editor.
                    View target = canRestore(previousFocus) ? previousFocus : opener();
                    if (canRestore(target)) target.requestFocus();
                    previousFocus = null;
                }
            }
            if (results != null) updateResults();
            updateNotice();
        }

        private void openPopup() {
            LinearLayout box = panel();
            String title = text(1, 0);
            TextView heading = new TextView(getContext());
            heading.setText(title);
            if (Build.VERSION.SDK_INT >= 28) heading.setAccessibilityHeading(true);
            box.addView(heading, MATCH_PARENT, WRAP_CONTENT);
            if (mode == 1) {
                search = new EditText(getContext());
                search.setSingleLine(true);
                search.setHint(title);
                search.setImeOptions(EditorInfo.IME_ACTION_SEARCH);
                // Keep the visible query within the reducer's UTF-8 byte limit.
                search.setFilters(new InputFilter[] { (src, start, end, dst, from, to) -> {
                    if (end - start <= 256) {
                        String next = dst.subSequence(0, from).toString()
                                + src.subSequence(start, end) + dst.subSequence(to, dst.length());
                        if (next.indexOf(0) < 0 && next.getBytes(UTF_8).length <= 256) return null;
                    }
                    return dst.subSequence(from, to);
                } });
                search.setText(text(6, 0));
                search.setSelection(search.length());
                search.setOnEditorActionListener((v, action, event) ->
                        action == EditorInfo.IME_ACTION_SEARCH && live(v) && send(KEY, 13, null));
                search.addTextChangedListener(new TextWatcher() {
                    public void beforeTextChanged(CharSequence t, int start, int count, int after) {}
                    public void onTextChanged(CharSequence t, int start, int before, int count) {}
                    public void afterTextChanged(Editable t) {
                        if (search != null && search.getText() == t && live(search))
                            send(QUERY, 0, t.toString().getBytes(UTF_8));
                    }
                });
                box.addView(search, MATCH_PARENT, WRAP_CONTENT);
            }
            results = new LinearLayout(getContext());
            results.setOrientation(LinearLayout.VERTICAL);
            ScrollView scroll = new ScrollView(getContext());
            scroll.addView(results, MATCH_PARENT, WRAP_CONTENT);
            box.addView(scroll, new LinearLayout.LayoutParams(MATCH_PARENT, WRAP_CONTENT, 1));
            close = new Button(getContext());
            close.setText(android.R.string.cancel);
            close.setOnClickListener(v -> { if (live(v)) send(DISMISS, 0, null); });
            box.addView(close, MATCH_PARENT, WRAP_CONTENT);
            popup = new PopupWindow(box, MATCH_PARENT, WRAP_CONTENT, true);
            popup.setOutsideTouchable(true);
            popup.setInputMethodMode(PopupWindow.INPUT_METHOD_NEEDED);
            popup.setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE);
            popup.setOnDismissListener(() -> {
                popup = null;
                send(DISMISS, 0, null);
            });
            if (Build.VERSION.SDK_INT >= 28) box.setAccessibilityPaneTitle(title);
            if (mode == 1) {
                popup.showAtLocation(BurinComponents.this, Gravity.CENTER, 0, 0);
                EditText query = search;
                query.requestFocus();
                query.post(() -> {
                    if (query == search && live(query) && query.isInTouchMode())
                        getContext().getSystemService(InputMethodManager.class)
                                .showSoftInput(query, InputMethodManager.SHOW_IMPLICIT);
                });
            } else {
                int id = commandGet(7, 0);
                View anchor = id == 0 ? null : control(BurinComponents.this, id);
                popup.showAsDropDown(anchor != null && anchor.isShown() ? anchor : opener());
            }
        }

        private void updateResults() {
            results.removeAllViews();
            if (mode == 2) {
                TextView body = new TextView(getContext());
                body.setText(text(5, 0));
                results.addView(body, MATCH_PARENT, WRAP_CONTENT);
            }
            int count = commandGet(2, 0);
            for (int i = 0; i < count; i++) {
                final int index = i;
                RadioButton item = new RadioButton(getContext());
                String shortcut = text(3, i);
                item.setText(text(2, i) + (shortcut.isEmpty() ? "" : "   " + shortcut));
                item.setEnabled(commandGet(4, i) != 0);
                item.setOnFocusChangeListener((v, focused) -> {
                    // Native Tab traversal and the model's Enter target must agree.
                    if (focused && live(v) && v.getParent() == results
                            && commandGet(3, 0) != index && commandEvent(8, index, null) != 0)
                        updateSelection();
                });
                item.setOnClickListener(v -> {
                    if (live(v) && v.getParent() == results) send(CHOOSE, index, null);
                });
                results.addView(item, MATCH_PARENT, WRAP_CONTENT);
            }
            updateSelection();
        }

        private void updateSelection() {
            int selected = commandGet(3, 0);
            int offset = mode == 2 ? 1 : 0;
            boolean hasEnabled = false;
            View checked = null;
            for (int i = offset; i < results.getChildCount(); i++) {
                RadioButton item = (RadioButton)results.getChildAt(i);
                hasEnabled |= item.isEnabled();
                item.setChecked(item.isEnabled() && i - offset == selected);
                if (!item.isChecked()) continue;
                checked = item;
                item.post(() -> {
                    if (live(item) && item.isChecked()) item.requestRectangleOnScreen(
                            new android.graphics.Rect(0, 0, item.getWidth(), item.getHeight()), true);
                });
            }
            // Center clicks the focused button, while Enter uses Zig's selection.
            // Follow arrows within the rows without taking focus from search.
            if (checked != null && results.findFocus() instanceof RadioButton && !checked.hasFocus())
                checked.requestFocusFromTouch();
            if (mode == 2 && !hasEnabled) {
                close.setFocusableInTouchMode(true);
                close.requestFocus();
            }
        }

        private void clearNotice() {
            removeCallbacks(tick);
            if (notice != null) notice.dismiss();
            notice = null;
            sequence = 0;
        }

        private void updateNotice() {
            int announcement = commandGet(11, 0);
            if (announcement == 0) announcedSequence = 0;
            int current = commandGet(5, 0);
            if (current == sequence) {
                if (current != 0) scheduleTick();
                return;
            }
            clearNotice();
            if (current == 0) return;
            sequence = current;
            LinearLayout box = panel();
            Button message = new Button(getContext());
            message.setAllCaps(false);
            boolean fresh = announcement != 0 && announcement != announcedSequence;
            message.setAccessibilityLiveRegion(!fresh ? ACCESSIBILITY_LIVE_REGION_NONE
                    : commandGet(12, 0) != 0
                    ? ACCESSIBILITY_LIVE_REGION_ASSERTIVE : ACCESSIBILITY_LIVE_REGION_POLITE);
            if (fresh) {
                announcedSequence = announcement;
                message.setContentDescription(text(7, 0));
            }
            message.setText(text(4, 0));
            message.setOnClickListener(v -> { if (live(v)) send(DISMISS_NOTICE, current, null); });
            box.addView(message, MATCH_PARENT, WRAP_CONTENT);
            notice = new PopupWindow(box, MATCH_PARENT, WRAP_CONTENT, false);
            notice.showAtLocation(BurinComponents.this, Gravity.BOTTOM, 0, 0);
            scheduleTick();
        }

        private void scheduleTick() {
            removeCallbacks(tick);
            long deadline = lastTick + Integer.toUnsignedLong(commandGet(8, 0));
            postDelayed(tick, Math.max(1L, deadline - SystemClock.uptimeMillis()));
        }
    }

    /** Register a caller-owned Typeface for a family name, or pass null to restore native fallback. */
    public void registerFont(String family, Typeface typeface) {
        String key = familyKey(family);
        if (key == null) return;
        if (typeface == null) fonts.remove(key);
        else fonts.put(key, typeface);
        // Restyle mounted text in place without the shared model, so an inactive view is current
        // when attached and editors keep their text, selection and rejected state. A render in
        // progress may already hold stale faces; it restyles once it finishes.
        if (rendering) fontsPending = true;
        else restyleFonts();
    }

    private boolean fontsPending;

    private void restyleFonts() {
        fontsPending = false;
        ArrayDeque<View> pending = new ArrayDeque<>();
        pending.push(this);
        while (!pending.isEmpty()) {
            View view = pending.pop();
            if (view.getTag() instanceof Slot) {
                Slot slot = (Slot)view.getTag();
                slot.updateFont(slot.fontFamily, registeredFont(slot.fontFamily));
            }
            if (view instanceof ViewGroup) {
                ViewGroup group = (ViewGroup)view;
                for (int i = 0; i < group.getChildCount(); i++) pending.push(group.getChildAt(i));
            }
        }
    }

    private String pagePath;

    private void rebuild() {
        String previousPath = pagePath;
        rememberScroll(this);
        rendering = true;
        boolean ok;
        try {
            records.clear();
            malformed = false;
            ok = render() && !malformed && preflight();
            if (ok) {
                for (current = 0; current < records.size(); current++) place(records.get(current));
                ok = parents.isEmpty() && getChildCount() == 1;
            }
            maxContentWidth = maxWidth();
        } finally {
            records.clear();
            keys.clear();
            offsets.clear();
            rendering = false;
        }
        if (fontsPending) restyleFonts();
        // A failed projection is not retried on every frame.
        renderedWidth = modelWidth;
        refusedWidth = Float.NaN;
        renderedGeneration = generation;
        renderedNavigations = navigations;
        if (ok) {
            // The outer ScrollView survives navigation. Pane offsets are independent.
            if (!java.util.Objects.equals(previousPath, pagePath)) scrollTo(0, 0);
        } else {
            pagePath = null;
            rejected.clear();
            retained.clear();
            parents.clear();
            removeAllViews();
            TextView error = new TextView(getContext());
            error.setText("Unable to display the component tree.");
            addView(error);
        }
    }

    // Zero means unchanged or refused, so read back the width the model kept.
    private static int setViewport(float width) {
        int changed = viewport(width);
        readViewport();
        return changed;
    }

    private static void readViewport() {
        float accepted = acceptedViewport();
        modelWidth = accepted > 0 ? accepted : Float.NaN;
    }

    private float logicalWidth() {
        float density = getResources().getDisplayMetrics().density;
        float width = density > 0 ? viewportWidth / density : 0;
        return width > 0 && !Float.isInfinite(width) ? width : 0;
    }

    // This view's tree already shows the change, so only other views go stale.
    private void advance(boolean navigation) {
        if (renderedGeneration == generation) renderedGeneration++;
        generation++;
        // An accepted edit can free projection space without rebuilding this view.
        refusedWidth = Float.NaN;
        if (navigation) renderedNavigations = ++navigations;
    }

    private static boolean same(float a, float b) {
        return a == b || Float.isNaN(a) && Float.isNaN(b);
    }

    // Runs before each draw of the active owner. Only a visibility change
    // rebuilds, so ordinary resizes and IME insets keep the mounted tree.
    private boolean fitViewport() {
        View before = collapsedFocus;
        collapsedFocus = null;
        float width = logicalWidth();
        if (!live(this) || width == 0) return false;
        boolean current = renderedGeneration == generation;
        if (current && width == renderedWidth && width == modelWidth) return false;
        if (current && width == refusedWidth && same(renderedWidth, modelWidth)) return false;
        viewportPending = composing();
        if (viewportPending) return false;
        if (renderedNavigations != navigations) {
            // No control, draft or password of the page this view showed survives.
            if (findFocus() instanceof EditText)
                getContext().getSystemService(InputMethodManager.class)
                        .hideSoftInputFromWindow(getWindowToken(), 0);
            rejected.clear();
            retained.clear();
            removeAllViews();
            pagePath = null;
            before = null;
        }
        // Request this view's width once. A tree projected at another width,
        // including another owner's or before any bound, cannot use the result
        // and rebuilds from the width the model keeps.
        boolean stale = !current || !same(renderedWidth, modelWidth);
        // Layout can hide a spinner before Android delivers onItemSelected.
        // Resolve its edit against the mounted projection. On refusal the old
        // row has been restored, so let layout settle before trying again.
        if (!stale && !commitSelections(this)) return true;
        boolean changed = setViewport(width) != 0;
        if (width != modelWidth) {
            // The model kept its previous width, focus and projection.
            if (stale) resize(before);
            refusedWidth = width;
            return stale;
        }
        if (!changed && !stale) {
            renderedWidth = width;
            return false;
        }
        resize(before);
        return true;
    }

    private boolean mounted(View view) {
        return inside(view, this);
    }

    private static boolean inside(View view, View ancestor) {
        while (view != null && view != ancestor)
            view = view.getParent() instanceof View ? (View)view.getParent() : null;
        return view != null;
    }

    private void harvest(View view) {
        Object tag = view.getTag();
        if (tag instanceof Slot && ((Slot)tag).editor != null) {
            Slot slot = (Slot)tag;
            slot.refused = rejected.contains(slot.editor);
            retained.put(slot.id, slot);
        } else if (view instanceof ViewGroup) {
            ViewGroup group = (ViewGroup)view;
            for (int i = 0; i < group.getChildCount(); i++) harvest(group.getChildAt(i));
        }
    }

    // Hidden editors leave without reserving space and return with their
    // text, selection and refused edit. Hidden refusals block their own form submission.
    private void resize(View before) {
        View focus = findFocus();
        if (before != null && mounted(before) && getRootView().findFocus() == null)
            focus = before;
        EditText focused = focus instanceof EditText ? (EditText)focus : null;
        int start = focused == null ? -1 : focused.getSelectionStart();
        int end = focused == null ? -1 : focused.getSelectionEnd();
        harvest(this);
        resizing = true;
        anchor = focus;
        try {
            rebuild();
        } finally {
            resizing = false;
            anchor = null;
        }
        java.util.Iterator<Slot> it = retained.values().iterator();
        while (it.hasNext()) {
            Slot slot = it.next();
            if (mounted(slot.editor) || !slot.currentOwner()) it.remove();
        }
        java.util.Iterator<EditText> fields = rejected.iterator();
        while (fields.hasNext()) if (!mounted(fields.next())) fields.remove();
        if (focused != null && !mounted(focused)) {
            getContext().getSystemService(InputMethodManager.class)
                    .hideSoftInputFromWindow(getWindowToken(), 0);
        } else if (focus != null && mounted(focus) && !focus.hasFocus()) {
            if (focus.getWidth() == 0) restoreFocus = focus;
            else focus.requestFocus();
        }
        if (focused != null && mounted(focused)) {
            int length = focused.length();
            if (start >= 0 && end >= 0) focused.setSelection(Math.min(start, length), Math.min(end, length));
        }
        if (commands != null) commands.refresh();
    }

    private static final View.AccessibilityDelegate DISCLOSURE = new View.AccessibilityDelegate() {
        @Override public void onInitializeAccessibilityNodeInfo(View host, AccessibilityNodeInfo info) {
            super.onInitializeAccessibilityNodeInfo(host, info);
            boolean open = ((Slot)host.getTag()).style[STATE] == 1;
            info.setCheckable(true);
            info.setChecked(open);
            info.addAction(open ? AccessibilityNodeInfo.ACTION_COLLAPSE : AccessibilityNodeInfo.ACTION_EXPAND);
        }

        @Override public boolean performAccessibilityAction(View host, int action, Bundle args) {
            if (action != AccessibilityNodeInfo.ACTION_EXPAND && action != AccessibilityNodeInfo.ACTION_COLLAPSE)
                return super.performAccessibilityAction(host, action, args);
            boolean open = ((Slot)host.getTag()).style[STATE] == 1;
            return host.isEnabled() && open == (action == AccessibilityNodeInfo.ACTION_COLLAPSE)
                    && host.performClick();
        }
    };

    private void perform(View target) {
        if (!live(target) || !mounted(target) || renderedGeneration != generation) return;
        // A select's caption and spinner share the slot on their container.
        View owner = target instanceof Spinner ? (View)target.getParent() : target;
        if (!(owner.getTag() instanceof Slot)) return;
        Slot slot = (Slot)owner.getTag();
        if (!slot.currentOwner() || slot.view != owner || (slot.role != LINK && slot.role != SUBMIT)) return;
        if (target != slot.spinner && !(target instanceof Button)) return;
        // A refused draft blocks every ordinary operation. The app's palette
        // button may still open the palette, leaving the draft untouched.
        if (!rejected.isEmpty() && commandGet(16, slot.id) == 0) {
            EditText field = rejected.iterator().next();
            field.requestFocus();
            field.setError("Could not save this edit.");
            return;
        }
        // A refused draft the viewport hid still belongs to its form. Never
        // submit the last saved value in its place. Other actions proceed.
        if (slot.role == SUBMIT && hiddenRefusal(slot.id)) {
            Toast.makeText(getContext(), "A hidden field could not be saved.",
                    Toast.LENGTH_LONG).show();
            return;
        }
        // Spinner can expose its next position before notifying its listener.
        // Both clicks and command targets must see that edit before activation.
        if (!commitSelections(this)) return;
        // The mounted page may have refused the width that fits the destination.
        // Keep the mounted width while the IME is composing, just as fitViewport does.
        float width = slot.role == LINK && !composing() ? logicalWidth() : 0;
        int action = width > 0 ? activateAtWidth(slot.id, width) : activate(slot.id);
        switch (action) {
            case 0: return;
            case 1:
                // A link may resolve to the page already mounted.
                String previousPath = pagePath;
                if (width > 0) readViewport();
                boolean resized = width > 0 && !same(renderedWidth, modelWidth);
                // A non-choice submit returning a tree change toggles a disclosure.
                // Its children can shift surviving editors in either direction.
                boolean reconcile = resized || (slot.role == SUBMIT && slot.style[CHOICE] == 0);
                if (reconcile) resize(null);
                else rebuild();
                boolean navigation = slot.role == LINK && !Objects.equals(previousPath, pagePath);
                advance(navigation);
                if (!reconcile && commands != null) commands.refresh();
                return;
            case 4:
                // A palette button opened the command UI without changing the tree.
                if (commands != null) commands.refresh();
                return;
            case 2: case 3:
                effects.handle(action, new String(payload(false), UTF_8),
                        action == 3 ? new String(payload(true), UTF_8) : null);
                return;
            default:
                Toast.makeText(getContext(), action == -2 ? "Complete all required fields."
                        : action == -3 ? "The content is too large." : "Invalid action.",
                        Toast.LENGTH_LONG).show();
        }
    }

    private boolean hiddenRefusal(int submitId) {
        for (Slot slot : retained.values())
            if (slot.refused && !mounted(slot.editor) && slot.currentOwner()
                    && submitsEditor(submitId, slot.id)) return true;
        return false;
    }

    private int dp(int points) {
        return Math.round(points * getResources().getDisplayMetrics().density);
    }

    private static int gravity(int align) {
        return align == 1 ? Gravity.CENTER_HORIZONTAL : align == 2 ? Gravity.END : Gravity.START;
    }

    private static boolean isTextRole(int role) {
        switch (role) {
            case HEADING: case TITLE: case TEXT: case CAPTION:
            case LINK: case SUBMIT: case TEXTAREA:
                return true;
            default:
                return false;
        }
    }

    private static String normalizeFamily(String family) {
        if (family == null) return null;
        int start = 0, end = family.length();
        while (start < end && (family.charAt(start) <= 0x20 || family.charAt(start) == 0x7f)) start++;
        while (end > start && (family.charAt(end - 1) <= 0x20 || family.charAt(end - 1) == 0x7f)) end--;
        if (start == end) return null;
        for (int i = start; i < end; i++) {
            char c = family.charAt(i);
            if (c < 0x20 || c == 0x7f) return null;
        }
        return family.substring(start, end);
    }

    private static String familyKey(String family) {
        String normalized = normalizeFamily(family);
        return normalized == null ? null : normalized.toLowerCase(Locale.ROOT);
    }

    private Typeface registeredFont(String family) {
        if (family == null || fonts.isEmpty()) return null;
        return fonts.get(family.toLowerCase(Locale.ROOT));
    }

    private static Typeface baseTypeface(String family, Typeface registered) {
        if (registered != null) return registered;
        if (family == null) return Typeface.DEFAULT;
        Typeface nativeFace = Typeface.create(family, Typeface.NORMAL);
        if (nativeFace == null || nativeFace.equals(Typeface.DEFAULT)) {
            String lower = family.toLowerCase(Locale.ROOT);
            if (!lower.equals(family)) {
                Typeface lowerFace = Typeface.create(lower, Typeface.NORMAL);
                if (lowerFace != null) nativeFace = lowerFace;
            }
        }
        return nativeFace != null ? nativeFace : Typeface.DEFAULT;
    }

    private static void applyTypeface(TextView text, String family, Typeface registered, int rawWeight) {
        int weight = Math.max(1, Math.min(1000, rawWeight));
        Typeface base = baseTypeface(family, registered);
        if (Build.VERSION.SDK_INT >= 28) {
            text.setTypeface(Typeface.create(base, weight, base != null && base.isItalic()));
        } else if (base == null || base.equals(Typeface.DEFAULT)) {
            text.setTypeface(weight >= 600 ? Typeface.DEFAULT_BOLD : Typeface.DEFAULT);
        } else {
            int faceStyle = (weight >= 600 ? Typeface.BOLD : Typeface.NORMAL)
                    | (base.isItalic() ? Typeface.ITALIC : Typeface.NORMAL);
            text.setTypeface(base, faceStyle);
        }
    }

    private void style(View view, int[] s, String fontFamily, Typeface registeredFont) {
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
            applyTypeface(text, fontFamily, registeredFont, s[WEIGHT]);
            text.setGravity(gravity(s[ALIGN]) |
                    (view instanceof EditText ? Gravity.TOP : Gravity.CENTER_VERTICAL));
        }
    }

    private void attach(View child, Slot slot) {
        child.setTag(slot);
        slot.view = child;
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

    // A disclosure projects its open state as both STATE and value. Neither
    // is identity, and an ordinary submit must never inherit its delegate.
    private static boolean disclosure(int role, int id, int[] s) {
        return role == SUBMIT && id != 0 && s[CHOICE] == 0 && s[STATE] >= 0;
    }

    // A refused edit stays in its editor until the user changes it. Any other
    // editor takes a new model value in place unless the IME is composing.
    private boolean same(Slot old, Element r) {
        int role = r.role, id = r.id;
        if (old.role != role || old.id != id || old.owner != r.owner) return false;
        int[] s = r.style;
        String label = r.label, value = r.value;
        if (disclosure(role, id, s)) return disclosure(old.role, old.id, old.style);
        return old.compatible(r)
                && old.style[CHOICE] == s[CHOICE] && old.style[OPTIONS] == s[OPTIONS]
                && Arrays.equals(old.options, r.options)
                && (role != SUBMIT || s[CHOICE] != 0 || old.style[STATE] == s[STATE])
                && (old.label.equals(label) || (role == SUBMIT && id != 0 && s[CHOICE] == 0))
                && (old.editor == null ? value.equals(old.value)
                        : rejected.contains(old.editor) || value.contentEquals(old.editor.getText())
                                || BaseInputConnection.getComposingSpanStart(old.editor.getText()) < 0);
    }

    private void reuse(Slot old, Element r, String family, Typeface registered) {
        String label = r.label, value = r.value;
        int[] s = r.style;
        old.key = r.key;
        View view = old.view;
        EditText editor = old.editor;
        if (editor != null && !rejected.contains(editor) && !value.contentEquals(editor.getText())) {
            // Rendering keeps the watcher from echoing the model's own value.
            int start = editor.getSelectionStart(), end = editor.getSelectionEnd();
            editor.setText(value);
            int length = editor.length();
            if (start >= 0 && end >= 0) editor.setSelection(Math.min(start, length), Math.min(end, length));
        }
        boolean summary = disclosure(old.role, old.id, s);
        boolean toggled = summary && old.style[STATE] != s[STATE];
        if (summary) old.value = value;
        if (summary && !old.sameStyle(s)) {
            old.fontFamily = family;
            old.registeredFont = registered;
            style(view, s, family, registered);
        } else {
            old.updateFont(family, registered);
        }
        if (!old.label.equals(label)) {
            old.label = label;
            ((Button)view).setText(label);
        }
        // Spinner reports the next position before Android delivers onItemSelected.
        // Reprojecting the same current choice must not cancel that pending edit.
        int position = old.spinner == null ? -1 : old.spinner.getSelectedItemPosition();
        boolean pendingSelection = position >= 0 && position < old.spinner.getCount()
                && position != s[STATE] && old.style[STATE] == s[STATE]
                && renderedGeneration == generation;
        if (!Arrays.equals(old.style, s)) {
            System.arraycopy(s, 0, old.style, 0, s.length);
            view.requestLayout();
            if (old.box != null) old.box.requestLayout();
        }
        if (toggled) view.sendAccessibilityEvent(AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED);
        if (old.spinner != null && !pendingSelection) restoreSelection(old);
        if (view instanceof CheckBox) ((CheckBox)view).setChecked(s[STATE] != 0);
        if (old.box != null) enter(old);
    }

    private static void restoreSelection(Slot slot) {
        int selected = slot.style[STATE];
        if (slot.spinner.getSelectedItemPosition() != selected)
            slot.spinner.setSelection(selected);
    }

    private boolean commitSelection(Slot slot) {
        int index = slot.spinner.getSelectedItemPosition();
        if (index == slot.style[STATE]) return true;
        if (!slot.currentOwner() || !selectOption(slot.id, index)) {
            restoreSelection(slot);
            return false;
        }
        slot.style[STATE] = index;
        boolean retry = !Float.isNaN(refusedWidth);
        advance(false);
        // A shorter label can now fit the previously refused projection.
        if (retry) invalidate();
        return true;
    }

    private boolean commitSelections(ViewGroup parent) {
        for (int i = 0; i < parent.getChildCount(); i++) {
            Object tag = parent.getChildAt(i).getTag();
            if (!(tag instanceof Slot)) continue;
            Slot child = (Slot)tag;
            if (child.spinner != null && !commitSelection(child)) return false;
            if (child.box != null && !commitSelections(child.box)) return false;
        }
        return true;
    }

    private void attachSelect(Slot slot) {
        Context context = getContext();
        int[] s = slot.style;
        String[] labels = slot.options;
        LinearLayout group = new LinearLayout(context);
        group.setOrientation(LinearLayout.VERTICAL);
        style(group, s, null, null);
        TextView caption = new TextView(context);
        caption.setText(slot.label);
        caption.setTextSize(s[SIZE]);
        caption.setTextColor(Integer.rotateRight(s[FG], 8));
        caption.setGravity(gravity(s[ALIGN]));
        applyTypeface(caption, slot.fontFamily, slot.registeredFont, s[WEIGHT]);
        Spinner spinner = new Spinner(context);
        slot.spinner = spinner;
        spinner.setId(View.generateViewId());
        spinner.setSaveEnabled(false);
        caption.setLabelFor(spinner.getId());
        group.addView(caption, MATCH_PARENT, WRAP_CONTENT);
        LinearLayout.LayoutParams params = new LinearLayout.LayoutParams(MATCH_PARENT, WRAP_CONTENT);
        params.topMargin = dp(s[GAP]);
        group.addView(spinner, params);
        ArrayAdapter<String> adapter = new ArrayAdapter<String>(context,
                android.R.layout.simple_spinner_item, labels) {
            @Override public View getView(int position, View convertView, ViewGroup parent) {
                TextView text = (TextView)super.getView(position, convertView, parent);
                text.setTextColor(caption.getCurrentTextColor());
                text.setTextSize(s[SIZE]);
                text.setTypeface(caption.getTypeface());
                return text;
            }
        };
        adapter.setDropDownViewResource(android.R.layout.simple_spinner_dropdown_item);
        spinner.setAdapter(adapter);
        spinner.setEnabled(labels.length != 0);
        restoreSelection(slot);
        spinner.setOnItemSelectedListener(new AdapterView.OnItemSelectedListener() {
            @Override public void onNothingSelected(AdapterView<?> parent) {}

            @Override public void onItemSelected(AdapterView<?> parent, View view, int index, long itemId) {
                // Layout can deliver initial or superseded selections after render returns.
                if (index == s[STATE] || index != spinner.getSelectedItemPosition()
                        || !live(spinner) || !mounted(spinner) || renderedGeneration != generation) return;
                commitSelection(slot);
            }
        });
        attach(group, slot);
    }

    // JNI supplies fresh arrays for every element. No native references escape.
    // Copy option labels while the projection is current. Adapters outlive it.
    private void append(int role, int id, byte[] text, byte[] value, int[] s, byte[] fontFamily) {
        String family = isTextRole(role) && fontFamily != null && fontFamily.length > 0
                ? normalizeFamily(new String(fontFamily, UTF_8)) : null;
        String[] options = null;
        if ((role == LINK || role == SUBMIT) && s[CHOICE] == SELECT) {
            options = new String[Math.max(0, s[OPTIONS])];
            for (int i = 0; i < options.length; i++) {
                byte[] label = optionLabel(id, i);
                if (label == null) {
                    malformed = true;
                    return;
                }
                options[i] = new String(label, UTF_8);
            }
        }
        records.add(new Element(role, id, new String(text, UTF_8), new String(value, UTF_8),
                s, family, options));
    }

    private static boolean container(int role) {
        switch (role) {
            case APP: case NAV: case PAGE: case PANEL: case COLUMN: case ROW: case CARD: case FORM:
                return true;
            default:
                return false;
        }
    }

    private static long sibling(int parent, int key) {
        return ((long)parent << 32) | (key & 0xffffffffL);
    }

    // Requires one balanced root. Keys every control by its ID and every
    // container by the first control ID inside it.
    private boolean preflight() {
        int n = records.size(), depth = 0;
        int[] open = new int[n];
        for (int i = 0; i < n; i++) {
            Element r = records.get(i);
            if (i > 0 && depth == 0) return false;
            r.parent = depth == 0 ? -1 : open[depth - 1];
            if (r.role == END) {
                if (depth == 0) return false;
                depth--;
            } else if (container(r.role)) {
                open[depth++] = i;
            } else if (r.id != 0) {
                r.key = r.id;
                // An outer container is keyed whenever an inner one is.
                for (int d = depth - 1; d >= 0 && records.get(open[d]).key == 0; d--)
                    records.get(open[d]).key = r.id;
            }
        }
        if (n == 0 || depth != 0) return false;
        for (int i = 0; i < n; i++) {
            Element r = records.get(i);
            if (r.key != 0 && r.role != END && keys.put(sibling(r.parent, r.key), i) != null)
                keys.put(sibling(r.parent, 0), -1);
        }
        return true;
    }

    private boolean partner(View view, Element r) {
        Object tag = view.getTag();
        return tag instanceof Slot && ((Slot)tag).key == r.key && ((Slot)tag).role == r.role;
    }

    // A later sibling record owns this view's key.
    private boolean claimed(View view) {
        Object tag = view.getTag();
        int parent = records.get(current).parent;
        if (!(tag instanceof Slot) || ((Slot)tag).key == 0
                || keys.containsKey(sibling(parent, 0))) return false;
        Slot slot = (Slot)tag;
        Integer later = keys.get(sibling(parent, slot.key));
        return later != null && later > current && records.get(later).role == slot.role;
    }

    private boolean holdsFocus(View view) {
        return view.hasFocus() || inside(anchor, view) || inside(collapsedFocus, view)
                || inside(restoreFocus, view);
    }

    private static void move(ViewGroup container, int from, int to) {
        View child = container.getChildAt(from);
        ViewGroup.LayoutParams params = child.getLayoutParams();
        container.removeViewAt(from);
        container.addView(child, to, params);
    }

    // Brings the child at j to index. Views no later record claims leave as in
    // a clean rebuild. The focused subtree is never detached, so its input
    // connection, composition and selection survive. Others move around it.
    private void bring(ViewGroup container, int index, int j) {
        for (int k = j - 1; k >= index; k--) {
            View child = container.getChildAt(k);
            if (!claimed(child) && !holdsFocus(child)) {
                container.removeViewAt(k);
                j--;
            }
        }
        if (j == index) return;
        if (!holdsFocus(container.getChildAt(j))) {
            move(container, j, index);
            return;
        }
        for (int k = index; k < j; k++) move(container, index, container.getChildCount() - 1);
    }

    // Moves and removals must not leave a gap before the first child.
    private void space(Slot parent) {
        if (!(parent.box instanceof LinearLayout)) return;
        LinearLayout box = (LinearLayout)parent.box;
        boolean row = box.getOrientation() == LinearLayout.HORIZONTAL;
        int gap = dp(parent.style[GAP]);
        for (int i = 0; i < box.getChildCount(); i++) {
            View child = box.getChildAt(i);
            if (!(child.getLayoutParams() instanceof LinearLayout.LayoutParams)) continue;
            LinearLayout.LayoutParams params = (LinearLayout.LayoutParams)child.getLayoutParams();
            int margin = i == 0 ? 0 : gap;
            if ((row ? params.getMarginStart() : params.topMargin) == margin) continue;
            if (row) params.setMarginStart(margin);
            else params.topMargin = margin;
            child.setLayoutParams(params);
        }
    }

    private void place(Element r) {
        int role = r.role, id = r.id;
        if (role == END) {
            Slot parent = parents.pop();
            int extra = parent.box.getChildCount() - parent.next;
            if (extra > 0) parent.box.removeViews(parent.next, extra);
            space(parent);
            return;
        }
        Context context = getContext();
        String label = r.label, data = r.value, family = r.family;
        int[] s = r.style;
        Typeface registered = registeredFont(family);
        if (role == PAGE) {
            // Dormant editors belong to the page that hid them. Forget them
            // before another page's controls, including the panel, can be restored.
            if (!data.equals(pagePath)) retained.clear();
            pagePath = data;
        }
        Slot parent = parents.peek();
        ViewGroup container = parent == null ? this : parent.box;
        int index = parent == null ? 0 : parent.next++;
        View previous = container.getChildAt(index);
        // A keyed sibling that moved keeps its views, including through
        // inserts, removals and filters before it.
        boolean keyed = parent != null && r.key != 0 && !keys.containsKey(sibling(r.parent, 0));
        if (keyed && previous != null && !partner(previous, r)) {
            for (int j = index + 1; j < container.getChildCount(); j++) {
                if (!partner(container.getChildAt(j), r)) continue;
                bring(container, index, j);
                previous = container.getChildAt(index);
                break;
            }
        }
        if (previous != null) {
            Slot old = previous.getTag() instanceof Slot ? (Slot)previous.getTag() : null;
            boolean mine = keyed && partner(previous, r);
            // A view a later sibling owns stays for it. Insert before it.
            boolean taken = !mine && parent != null && claimed(previous);
            boolean match = !taken && old != null && same(old, r);
            // Siblings that left the viewport go; the next identical subtree
            // stays mounted with its focus and input connection.
            boolean summary = disclosure(role, id, s);
            boolean keep = match && (summary || Arrays.equals(old.style, s));
            for (int j = index + 1; resizing && parent != null && !keep && !mine
                    && j < container.getChildCount(); j++) {
                View later = container.getChildAt(j);
                Object tag = later.getTag();
                if (tag instanceof Slot && (summary || Arrays.equals(((Slot)tag).style, s))
                        && !claimed(later) && same((Slot)tag, r)) {
                    bring(container, index, j);
                    reuse((Slot)tag, r, family, registered);
                    return;
                }
            }
            if (match) {
                reuse(old, r, family, registered);
                return;
            }
            // While resizing, a returning subtree is inserted before the
            // previous child, which can still match a later record. A keyed
            // view that cannot take this record is replaced.
            if (!taken && (mine || !resizing || parent == null)) container.removeViewAt(index);
        }
        Slot kept = id != 0 && resizing ? retained.remove(id) : null;
        if (kept != null && kept.role == role && kept.owner == r.owner
                && kept.label.equals(label) && kept.compatible(r)
                && (kept.refused || data.contentEquals(kept.editor.getText()))) {
            if (kept.view.getParent() != null) ((ViewGroup)kept.view.getParent()).removeView(kept.view);
            System.arraycopy(s, 0, kept.style, 0, s.length);
            kept.key = r.key;
            kept.updateFont(family, registered);
            if (kept.refused) {
                rejected.add(kept.editor);
                kept.editor.setError("Could not save this edit.");
            }
            attach(kept.view, kept);
            return;
        }
        Slot slot = new Slot(r, family, registered);
        slot.key = r.key;
        slot.options = r.options;
        switch (role) {
            case APP: case NAV: case PAGE: case PANEL: case COLUMN: case ROW: case CARD: case FORM:
                if (s[ARRANGED] != 0) {
                    Tracks tracks = new Tracks(slot);
                    slot.box = tracks;
                    style(tracks, s, null, null);
                    attach(s[SCROLL] != 0 ? new Pane(tracks) : tracks, slot);
                    enter(slot);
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
                style(box, s, null, null);
                if (role == PAGE && Build.VERSION.SDK_INT >= 28) box.setAccessibilityPaneTitle(label);
                if (horizontal) {
                    HorizontalScrollView scroll = new HorizontalScrollView(context);
                    scroll.setFillViewport(true);
                    scroll.addView(box, WRAP_CONTENT, WRAP_CONTENT);
                    attach(scroll, slot);
                } else {
                    attach(box, slot);
                }
                enter(slot);
                return;
            case TEXTAREA:
                EditText field = new EditText(context);
                field.setId(View.generateViewId());
                if (slot.masked) {
                    field.setSingleLine(true);
                    field.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_PASSWORD);
                    field.setSaveEnabled(false);
                } else {
                    field.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_MULTI_LINE);
                }
                slot.editor = field;
                field.setText(data);
                style(field, s, family, registered);
                field.addTextChangedListener(new TextWatcher() {
                    public void beforeTextChanged(CharSequence t, int start, int count, int after) {}
                    public void onTextChanged(CharSequence t, int start, int before, int count) {}
                    public void afterTextChanged(Editable t) {
                        watchComposition(t);
                        if (viewportPending) invalidate();
                        // Forward composing text without replacing the Editable or its spans.
                        if (!live(field) || !mounted(field) || renderedGeneration != generation
                                || !slot.currentOwner()) return;
                        if (edit(id, t.toString().getBytes(UTF_8))) {
                            advance(false);
                            if (rejected.remove(field)) field.setError(null);
                        } else {
                            rejected.add(field);
                            field.setError("Could not save this edit.");
                        }
                    }
                });
                watchComposition(field.getText());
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
                    applyTypeface(caption, family, registered, s[WEIGHT]);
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
                if (s[CHOICE] == SELECT) {
                    attachSelect(slot);
                    return;
                }
                Button button = s[CHOICE] == CHECKBOX ? new CheckBox(context) : new Button(context);
                button.setAllCaps(false);
                button.setText(label);
                style(button, s, family, registered);
                if (button instanceof CheckBox) {
                    CheckBox check = (CheckBox)button;
                    check.setChecked(s[STATE] != 0);
                    check.setButtonTintList(ColorStateList.valueOf(check.getCurrentTextColor()));
                    // Android toggles before onClick. Only activation changes the model.
                    check.setOnClickListener(v -> {
                        perform(v);
                        check.setChecked(slot.style[STATE] != 0);
                    });
                } else {
                    if (disclosure(role, id, s)) button.setAccessibilityDelegate(DISCLOSURE);
                    button.setOnClickListener(this::perform);
                }
                attach(button, slot);
                return;
            case HEADING: case TITLE: case TEXT: case CAPTION:
                TextView leaf = new TextView(context);
                leaf.setText(label);
                style(leaf, s, family, registered);
                if (Build.VERSION.SDK_INT >= 28 && (role == HEADING || role == TITLE))
                    leaf.setAccessibilityHeading(true);
                attach(leaf, slot);
        }
    }
}
