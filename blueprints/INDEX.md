# Burin UI Blueprints

Copyable, self-contained Zig UI widget and icon blueprints built on top of `burin` core (`DrawBuilder`, `GlyphAtlas`, `contracts`, and `ui_verifier`).

## How Blueprints Work

- **Not compiled into `burin` core:** Files in `blueprints/` are excluded from `src/root.zig` and `build.zig.zon`'s core module API. Downstream apps do not pay compile or dependency costs for opinionated widgets.
- **Copy and own:** Copy any `.zig` file you want into your app's `src/ui/` directory and customize its geometry, tokens, radii, or animations freely. Blueprints that render vector icons (`toggles.zig`, `feedback.zig`, `buttons_and_pills.zig`, `dropdown.zig`, `overlays.zig`) also require copying `icons_studio.zig` into the same directory.
- **Verified on every commit:** `zig build test-blueprints` (wired into `zig build audit`) compiles every blueprint against the live `burin` module and checks emitted instances with `burin.ui_verifier`.

## Catalog

| File | Provides | Core Contracts / Companions Used |
| :--- | :--- | :--- |
| `icons_studio.zig` | 20 resolution-independent vector SDF UI icons (`play`, `pause`, `stop`, `pin`, `lock`, `unlock`, `shield`, `layers`, `sun`, `moon`, `sliders`, `search`, `check`, `close`, `chevron_down`, `chevron_right`, `plus`, `trash`, `copy`, `refresh`) | `burin.instance`, `burin.theme` |
| `buttons_and_pills.zig` | `autoPill`, `autoButton`, `statefulButton` (hover, focus ring, active/pressed, disabled, optional SDF icon) | `burin.contracts.WidgetState`, `burin.kit.DrawBuilder`, `icons_studio.zig` |
| `tabs.zig` | Horizontal segmented `tabBar` with active indicator, hover tint, and focus ring | `burin.contracts.TabsContract`, `burin.kit.DrawBuilder` |
| `text_input.zig` | Single-line `textInput` with placeholder, selection highlight, I-beam caret, and focus ring | `burin.contracts.WidgetState`, `burin.kit.DrawBuilder` |
| `slider.zig` | Continuous horizontal `slider` with filled track, elevated thumb knob, and focus ring | `burin.contracts.SliderContract`, `burin.kit.DrawBuilder` |
| `dropdown.zig` | Trigger button + elevated popup listbox `dropdown` with chevron and hover row highlight | `burin.contracts.DropdownContract`, `burin.kit.DrawBuilder`, `icons_studio.zig` |
| `overlays.zig` | Proportional `scrollBar`, viewport-clamped `tooltip`, and dimmed-scrim `modalDialog` | `ScrollBarContract`, `TooltipContract`, `ModalContract`, `icons_studio.zig` |
| `toggles.zig` | `checkbox`, `toggleSwitch`, and `radioGroup` with focus rings, hover/disabled states, and vector check icon | `burin.contracts.WidgetState`, `burin.contracts.TabsContract`, `burin.kit.DrawBuilder`, `icons_studio.zig` |
| `feedback.zig` | Determinate `progressBar`, `statusBadge`, and dismissible `alertBanner` with severity tones | `burin.kit.DrawBuilder`, `burin.theme.ThemeTokens`, `icons_studio.zig` |
