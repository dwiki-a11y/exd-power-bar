# EXD Power Bar — Project state

**Status (2026-12-02):** v1.3.0 built (`EXD_Power_Bar_v1.3.0.rbz`), committed locally on branch `ui-v2`, not pushed (GitHub account not linked to Claude). Not yet tested inside SketchUp.

## Decisions
- Panel redesigned in English, unslopped: graphite dark UI, one accent (#4fb3e8), off-white primary button, live preview drawing at the top. Design canvas: https://claude.ai/artifact/ENsGfHPivozXdf75dYvrBE
- Round + Bevel are one UI tool "Edges" (Corner = round tab, Edges & loops = bevel tab). Ruby keeps both tabs.
- Simple/Full toggle removed, replaced by "More options" per tool. Unit set once in header.
- Push/Pull modes relabeled: Joint → Unified, Vector → One axis, Normal → Per face, Follow → Average.
- All Ruby user-facing strings, menu and toolbar text translated to English.
- Dialog preferences key changed to `com.exd.power_bar.v2` so the new size (360×780) applies.

## Fixes in 1.3.0
- Enter on Guides tool no longer runs the Edges apply.
- Push/Pull presets follow the chosen unit (were always mm).
- Unused vars / indentation warnings, "Update Dwiki Vector 3D" op name.

## Next step
1. Install the .rbz in SketchUp and test every tool (pick, apply, edit, reset, live update, drag & drop import, updater).
2. Push `ui-v2` to GitHub, create release v1.3.0 with the .rbz attached.
3. MANUAL_EXD_POWER_BAR.md/.pdf still describe the old Indonesian UI; update after testing.
