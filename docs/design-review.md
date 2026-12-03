# Design review: Spark Dashboard — Apple design language (v3)

Reviewed with the [apple-design skill](https://github.com/dickwu/apple-design-skill) against Apple's Human
Interface Guidelines. Spark Dashboard is a web app (plain HTML/CSS/JS) used from desktop browsers and phones,
so this applies Apple's design principles and foundations (accessibility, color, typography, layout, writing),
plus the macOS/iOS navigation and component conventions translated to the web.

Rollback points: `ui-v1-before-apple` (original), `ui-v2-apple` (first HIG pass), `ui-v3-apple` (third pass), `ui-v4-glass` (restrained glass), `ui-v5-liquid-glass` (glass engine, below).
`git checkout <tag> -- dashboard/` restores a version.

## Summary

The UI now uses Apple's design language end to end: system neutrals (`#f5f5f7` / `#000`, `#1c1c1e` cards),
system blue for interaction, green only for status, capsule buttons, filled inputs, iOS switches and segmented
controls, translucent sidebar / tab bar / menus, sheet-style dialogs and short spring-eased motion.
Rating: **Good**. Thesis: *"what is this machine doing, and who holds its 120 GB"*, told by the
unified-memory bar.

## Design system

| Token | Light | Dark | Note |
| --- | --- | --- | --- |
| Background / card | `#f5f5f7` / `#ffffff` | `#000000` / `#1c1c1e` | iOS grouped backgrounds |
| Text / secondary | `#1d1d1f` / `#636368` | `#f5f5f7` / `#a1a1a6` | secondary ≥ 4.46:1 on every fill it sits on |
| Accent (interactive) | fill `#0071e3`, text `#0066cc` | fill `#0071e3`, text `#409cff` | white on fill 4.7:1 |
| Status | green `#1e7b34`, red `#d70015`, orange `#c93400` | `#30d158`, `#ff453a`, `#ff9f0a` | all ≥ 4.5:1 as text |
| Radius | cards 18, controls 10, buttons capsule, dialogs 20–22 | | |
| Shadow | 0.5 px hairline + soft two-layer drop | hairline ring only | `dark-mode.md`: no heavy shadows in dark |
| Type | 11 / 12 / 13 body / 15 / 17 / 22 / 26–34 | | system font; numerals in SF Pro Rounded (`ui-rounded`) |
| Motion | 0.2–0.42 s, `cubic-bezier(.32,.72,0,1)` | | disabled under Reduce Motion |

Brand: NVIDIA-style green stays only in the app mark (logo); `branding.md` — brand defers to content and
lives in a few defining moments.

## Critical — none open

Fixed in this and the previous pass: primary buttons failing contrast; secondary text under 4.5:1 (re-checked
here on translucent fills: light secondary on selected rows was 3.97:1, now 4.67:1); missing focus rings;
unlabeled icon-only controls; no Reduce Motion / Increase Contrast / Reduce Transparency handling
(`accessibility.md`, `color.md › Best practices`).

## Improvements made in this pass

- **High — Components rebuilt to Apple conventions.** Capsule buttons in three levels (filled, gray, plain),
  press feedback by scaling to 0.96; filled text fields with a focus ring; custom select chevrons; iOS switches
  (`role="switch"`, `aria-checked`); segmented controls with a raised selected segment
  (`buttons.md › Style`, `toggles.md`, `segmented-controls.md`, `text-fields.md`).
- **High — Quick actions redesigned.** The long stack of bordered blocks is now an app-icon row (WebUI,
  Jupyter, VS Code, opencode, Share), an inset grouped list of three switches, and a Restart / Shut Down button
  pair. Shut Down still confirms (`lists-and-tables.md`, `alerts.md` — destructive actions confirm).
- **High — Network card.** Current Down / Up rates are shown as large numbers above a compact 64 px sparkline,
  and the overview grid was rebalanced (Network · Services · Quick actions; then Remote GPUs; then Models ·
  Containers · GPU processes), so no card is stretched into empty space (`layout.md` — group related items,
  use space for content).
- **Medium — Materials.** Translucent blur only on the floating functional layer: sidebar, toolbar header,
  phone tab bar, the More menu and pop-up menus. Never on content (`materials.md`, `liquid-glass.md`).
- **Medium — Dialogs as sheets.** No border, large radius, blurred dim backdrop; on phones they become
  bottom sheets that slide up (`sheets.md`, `modality.md`).
- **Medium — Menus.** Agents pop-up menus use the macOS highlight style: the hovered row fills with the accent
  color (`menus.md`).
- **Medium — Chat.** Message-style blue bubbles for the user's messages, a floating rounded composer, a
  circular send button, and code and diff blocks with hairline rings instead of borders.
- **Medium — Lists and tables.** Inset hairline separators, row hover highlight, and quiet column headers.
  On phones, tables become stacked rows.
- **Low — Phone header (Agents).** The chat title now takes the free width, and the context meter is hidden
  on compact width.

## Craft notes

- Signature: the segmented unified-memory bar (per-model GPU memory → other apps → cache → free).
- Numbers use SF Pro Rounded (`ui-rounded`), like Apple's Health and Activity apps. Everything else uses
  the plain system font.
- Color discipline: blue means "you can press this", green means "running/online", red means
  "destructive/busy". Each color has one meaning (`color.md` — one color, one meaning).

## Remaining / judgment calls

- The phone tab bar has 5 tabs + More. `tab-bars.md` discourages a More tab. Network and Servers are used
  least on phones, so they sit in More rather than adding a sixth tab.
- Interface copy uses sentence case (e.g. "Run container") consistently. Apple's title-style capitalization
  for buttons was not adopted, to keep the Chinese/English copy simple (`writing.md` — be consistent).
- Terminal panes keep a fixed dark surface on purpose, because terminal content expects it.

## v4: Liquid Glass (restrained)

Applied per `liquid-glass.md`: glass only on the floating functional layer, never on content.

- **Where:** the sidebar (a floating panel with a 22 px radius, inset 10 px), the Agents composer, pop-up
  menus, dialogs, toasts, the phone tab bar (a floating capsule) and the context pills above the composer.
  Regular variant: blur 24 px, saturate 1.4, fill 62–82 % (larger surfaces are more opaque), a hairline
  inner highlight.
- **Where not:** cards, lists, messages, code blocks, tables. Toolbars have no bar background. A
  scroll-edge fade lets content pass under them instead. Switch knobs become glass only while being
  dragged.
- **Tint:** only the send button and the page's primary action stay filled. Everything else is
  monochrome.
- **Accessibility:** Reduce Transparency makes every surface and scroll edge opaque. Increase Contrast
  gives the fills 94–97 % opacity and a 1 px border. Reduce Motion keeps the existing no-animation path.
- **Composer:** mode, model and reasoning sit on one row with attach and send. On phones that row scrolls
  sideways instead of wrapping.

opencode is now a third engine in Spark Agents (this Spark only), next to Claude Code and Codex. It uses
the `opencode serve` HTTP API: streaming text, reasoning and tool calls, permission prompts, modes, model
and variant selection, compaction, history and resume.

## v5: Liquid Glass engine

The v4 glass was only blur and fill over a flat background, so it was hard to see. v5 models the material
on SwiftUI's `.glassEffect()`:

- **Refraction:** a per-element displacement map from the rounded-rect signed distance field. Within
  the bezel (10–18 px), content beneath is bent toward the edge, which gives the lens rim. It is applied as
  an SVG `feDisplacementMap` inside `backdrop-filter` (Chromium). Other browsers fall back to blur.
- **Specular rim:** a 1 px gradient edge (bright top-left and bottom-right), an inner top highlight and a
  soft drop shadow.
- **Interactive** (like `.interactive()`): a pointer-following highlight and a spring scale on press, only
  on small controls (toolbar buttons, context pills).
- **Ambient backdrop:** a very faint fixed color field behind everything, like the macOS wallpaper seen
  through glass, so the material has something to refract. Cards stay opaque content.
- **Accessibility:** Reduce Transparency removes refraction, blur and the ambient field. Increase Contrast
  uses near-opaque fills and a solid rim. Reduce Motion disables the press animation.

Also fixed: pop-up menus drifted because a glass ancestor's `backdrop-filter` becomes the containing
block for `position: fixed`. Menus now mount on `<body>`. The project folder is chosen with a picker
(recent projects, browsable folders with git badges, breadcrumbs, path typing with Tab completion) on
this Spark and on remote servers.
