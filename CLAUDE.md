# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

`marjenoti` is a **KOReader plugin** (pure Lua, no build step) that renders
annotation notes in the right page margin next to their highlights — like
glosses in a critical edition. *Marjenoti* = Esperanto *marĝeno* (margin) +
*noto* (note).

There is no compiler, package manager or linter config in this repo. "Running"
means loading the plugin inside a KOReader install; all `require(...)` targets
(`ui/widget/...`, `datastorage`, `device`, …) resolve against KOReader's
runtime, not anything vendored here, so `main.lua` cannot run standalone.
The pure logic (stacking notes, page filter, text-block edge) lives in
`marjenoti_layout.lua`; tests run under plain Lua from the repo root:
`lua tests/layout_test.lua` and `lua tests/main_test.lua` (main.lua on stubs).

## Files

| File | Role |
|---|---|
| `main.lua` | The plugin. `MarginNotes = Widget:extend{...}`, registered as a KOReader **view module**. |
| `_meta.lua` | Plugin manifest (name / fullname / description) KOReader reads to list the plugin. |
| `marjenoti_layout.lua` | Pure Lua (no KOReader modules): page filter, text-block edge from page margins, note stacking with one-line cut and `+N` marker. Tested in `tests/`. |
| `paginmapo.lua` | Vendored CRengine word/sentence extractor. Only `collect_words` is used here. |
| `README.md` | User-facing install/usage. |

## Deploy / test loop

The repo root **is** the plugin's contents, but KOReader expects them inside a
directory named `marjenoti.koplugin/`. To test a change, copy or symlink the
repo into KOReader's `plugins/` dir under that name, then restart KOReader:

```
~/.config/koreader/plugins/marjenoti.koplugin/         # Linux native
~/.var/app/rocks.koreader.KOReader/config/koreader/plugins/marjenoti.koplugin/   # Flatpak
```

Tests cover the pure logic only; on-device verification is manual: open a reflowable doc
(EPUB/FB2) that has annotation notes and confirm the margin boxes render,
stack without overlap, and survive font-size / reflow changes. Font controls
live under *Tools → Marjenoti*.

## Architecture — the two-phase rule (critical)

KOReader repaints on every page render. The plugin obeys a hard split:

1. **`_update_items()`** — the only place allowed to call document APIs
   (`doc:getScreenBoxesFromPositions`, `paginmapo.collect_words`). It runs on
   `onReaderReady`, `onPageUpdate`, `onPosUpdate`, `onUpdatePos`,
   `onAnnotationsModified`. It walks `ui.annotation.annotations`, keeps only
   entries with a non-empty `note` plus `pos0`/`pos1`, resolves each to screen
   boxes, and precomputes `y_top` + box height into `self._items`.

2. **`paintTo(bb, x, y)`** — pure drawing, **no doc API calls**. Reads the
   cached `self._items` / `self._nx` / `self._note_w` and blits rectangles +
   text. Keeping doc calls out of `paintTo` is what keeps rendering fast and
   avoids re-entrancy against CRengine during a paint.

If you add behavior, respect this boundary: anything that queries the document
belongs in `_update_items` (or a helper it calls), never in `paintTo`.

## Margin-edge detection

The notes pin to the **right edge of the text block**, not the screen edge, so
a short mid-line highlight doesn't drag a note into the running text.
`_text_block_right()`:

- Reflowable docs (`doc.info.has_pages == false`): `sw - doc:getPageMargins().right`
  (`Layout.text_block_right`). `paginmapo.collect_words` is only a fallback if the
  margins are unavailable: it stops after 400 words, so on a two-column or
  small-type page it never reaches the right column.
- Paged docs (PDF) or if neither works: falls back to `floor(sw * 0.78)`.

## `paginmapo.lua` is vendored, shared code

This file is a verbatim copy shared with sibling plugins (keyreader, kopad,
assistant). Each plugin ships its own copy to stay runtime-independent. **If
you edit `paginmapo.lua` here, keep it byte-identical to the upstream copies** —
diverging it silently breaks the shared contract. Prefer fixing it upstream and
re-vendoring. Most `marjenoti` work touches only `main.lua`.

## Coordination with the plugin family (pluginaro)

marjenoti is a **provider** for keyreader's visel; it has no gamepad code and must not get any.
Sibling repos: `keyreader` (with `visel`), `kopad` (gamepad), `textolimiti`, `kotheme`,
`frontespico`; each is its own GitHub repo and carries the same rules in its own `CLAUDE.md`.

- The one integration: `main.lua` registers `visel.ext.marjenoti.note_jump` via
  `Pluginaro.register("visel", {...})`. The registration itself carries the data:
  `get_targets({ui, doc})` returns an array of xpointers of annotations that have a note and are
  on the current page, sorted top-to-bottom, left-to-right (`MarginNotes:_note_targets`). visel
  owns the **N** key and reads this lazily; the toggle lives in keyreader's menu → *Extensions*.
- That return shape and the `(visel, marjenoti, note_jump)` triple are a contract with
  keyreader. Change them only together with `visel/controller.lua` (`Visel:_note_jump`), and name
  the other repo's commit in each commit message.
- Rules: no plugin `require`s another; opt-in (`default_enabled = false`, literally); absence-tolerant
  in both directions (without visel the registration is inert, and nothing here may depend on it);
  re-registering on every document open is normal (fresh closure over the current instance).
- Pad access to "jump to next note" is **not** marjenoti's job. It would be a new optional method in
  visel's `gamepad_select` `provide` table plus a route in kopad.
- `pluginaro.lua` is vendored like `paginmapo.lua`: edit the canonical copy in `koreader-konfig`
  `lib/` and run `bin/sync-pluginaro.fish`, never the local file.
- Working copies: develop in `~/utensili/koreader/marjenoti`;
  `~/modi/koreader/koplugins/marjenoti.koplugin` is a submodule checkout of the same repo used for
  deployment — pull there after pushing, do not commit there.

## Fonts & settings

- Best-serif autodetection at module load walks a priority list
  (`Literata → Bookerly → Brill → … → DejaVu Serif → infofont`) via
  `Font:getFace`, wrapped in `pcall`. First that loads wins.
- User overrides persist to `<SettingsDir>/marjenoti.lua` via `LuaSettings`
  (`font_name`, `font_size`). Changing either calls `_apply_font()` (which
  invalidates the cached `_line_h`) then `_update_items()` then marks the view
  dirty.

## License

AGPL-3.0, matching KOReader. Keep new files compatible.
