# Design review: Spark Dashboard (Apple HIG pass)

Reviewed with the [apple-design skill](https://github.com/dickwu/apple-design-skill) against Apple's Human
Interface Guidelines. The dashboard is a web app (plain HTML/CSS/JS) used from desktop browsers and phones,
so the review applies Apple's principles and foundations (accessibility, color, typography, layout,
writing) and the desktop/mobile navigation conventions, translated to the web.

The pre-redesign UI is tagged `ui-v1-before-apple`. To roll back: `git checkout ui-v1-before-apple -- dashboard/`.

## Summary

Before: a capable control panel with a clear job (watch and drive one GPU box) but a generic look — near-black
with an acid-green accent, many ad-hoc font sizes, top tabs that overflow on phones, and several contrast
failures. Rating before: **Needs work**. After: **Good**. The thesis is now explicit — *"who is using my
120 GB right now"* — carried by one signature element, the unified-memory bar.

## Critical (fixed)

- **Primary buttons failed contrast.** White on `#76b900` is 2.41:1. Now `#0b0d09` on `#76b900` = 8.1:1.
  `accessibility.md › Color and effects`, `color.md › Best practices` ("sufficient contrast").
- **Secondary text failed contrast.** Light `--faint #9aa196` was 2.65:1 on white, dark `#636a5f` 3.14:1,
  light warn 3.46:1. New tokens: light muted 6.1:1, faint 5.0:1, warn 5.4:1, red 5.7:1; dark muted 6.9:1,
  faint 5.3:1. `accessibility.md` (4.5:1 for text up to 17 pt).
- **No keyboard focus indication.** Added `:focus-visible` rings everywhere. `accessibility.md › Interactions`.
- **Icon-only buttons had no accessible names.** Added `aria-label` (language, panel, chats, send, close,
  end-terminal, remove-job). `accessibility.md › VoiceOver`.
- **No answer for Reduce Motion / Increase Contrast.** Added `prefers-reduced-motion`, `prefers-contrast: more`
  and `prefers-reduced-transparency`. `accessibility.md › Motion`, `color.md › Accessibility`.

## Improvements (done)

- **High — Appearance follows the system.** Removed the in-app light/dark toggle; pages follow
  `prefers-color-scheme` and update live. `dark-mode.md › Best practices`: "Avoid offering an app-specific
  appearance setting." (`?theme=light|dark` remains for debugging.)
- **High — Navigation.** Top segmented tabs overflowed on phones (Servers cut off). Now: sidebar on wide
  windows, icon rail on medium widths, and a bottom tab bar on phones with five tabs (Overview, Models,
  Docker, Agents, Terminal) plus More for Network and Servers. `sidebars.md › Best practices`,
  `tab-bars.md › Best practices` ("Use a tab bar to support navigation, not to provide actions").
- **High — Segmented control misuse.** "Run container" was a segment next to views. It is now a prominent
  toolbar button. `segmented-controls.md` (segments switch views, they don't perform actions).
- **Medium — Destructive buttons were loud on every row.** Remove/Delete in tables are neutral until hover
  and still confirm before acting. `buttons.md › Style`, `feedback.md`.
- **Medium — Type scale.** 21 distinct sizes collapsed to 11 / 12 / 13 (body) / 15 / 17 / 22 / 28 on the
  system font stack (`-apple-system`, SF Pro, `system-ui`…), mono on `ui-monospace`/SF Mono. Phones use
  15 px body text and 32–36 px tall controls. `typography.md › Best practices`, `layout.md`.
- **Medium — Large page title** per section in the toolbar area, as in macOS/iOS large titles.
- **Medium — Tables on phones** become stacked rows instead of side-scrolling grids. `layout.md`
  ("same functions at any size").
- **Medium — GPU process rows** lead with the container name people recognize, not `VLLM::EngineCore`.
  `writing.md` ("names come from what people recognize").

## Craft notes

- **Signature element:** the Memory card now shows a segmented bar of the unified 120 GB — each GPU model
  (by container name), other apps, cache, free — with a legend. It answers the question this machine is
  actually about, and it is the only place the accent is spent at full strength besides primary actions.
  `branding.md` (brand color saved for primary actions and status).
- **Template risk:** the green accent stays because it is rooted in the product (NVIDIA hardware), but it is
  now a status/action color instead of a decoration, and neutrals carry a slight warm-green tint.
- **Remaining:** the Network card's sparkline is still sparse when idle; the Quick actions card is long.
  Consider a compact list for launchers.

## What works

Clear information grouping, honest live status, confirmations on destructive actions, bilingual UI.

## Platform notes

Web app: Liquid Glass is not applicable; the only translucent material is the floating bar layer
(toolbar / phone tab bar), never content. `materials.md`.
