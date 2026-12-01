---
name: vst3-public-mcp
description: Rapidly catalog and control VST3 plugins inside REAPER using official VST3 public specifications (host-exposed parameters, formatted display values, discrete choices, and host presets) over the JSON-IPC Lua bridge. No UI automation or third-party DAW extensions required.
---

# Public VST3 Catalog & Control

Use this workflow when asked to discover, catalog, or control VST3 plugins inside REAPER using official VST3 and REAPER APIs without GUI clicking.

## Prerequisites

- REAPER 7 or later on Windows x64 is running with `lua/bridge.lua` active (`<REAPER_RESOURCE_PATH>/Scripts/reaper-api-bridge/ipc/heartbeat.json` exists).
- Transport is stopped before scanning or writing parameters.

## Step 1: Discover Installed VST3 Plugins

Run the bundled scripts inside this skill's `scripts/` directory (or `vst3-public/` in the repository root). List installed VST3 plugins without loading any plugin UI:

```bash
python3 scripts/scan_vst3.py <REAPER_RESOURCE_PATH> --list --format VST3
```

## Step 2: Fast-Scan Public Parameters into JSON + Markdown Catalogs

Scan specific plugins (or `--all`) in a single IPC round-trip per plugin. Each plugin is loaded on a temporary track, its exposed parameters / display units / discrete choices / host preset counts are extracted read-only, and the temporary track is immediately removed while preserving the project dirty flag:

```bash
# Scan matching plugins
python3 scripts/scan_vst3.py <REAPER_RESOURCE_PATH> --plugin "Pro-Q" --out ./vst3-catalog

# Scan all installed VST3 plugins (skipping already-cataloged ones)
python3 scripts/scan_vst3.py <REAPER_RESOURCE_PATH> --all --only-missing --out ./vst3-catalog
```

Outputs:
- `vst3-catalog/INDEX.md` and `vst3-catalog/index.json` (overview of all scanned plugins)
- `vst3-catalog/<slug>.json` (machine-readable parameter schema, units, and discrete choice tables)
- `vst3-catalog/<slug>.md` (human-readable mapping table)

## Step 3: Search Parameters Offline

Look up exact parameter indices, units (`dB`, `Hz`, `ms`, `%`), ranges, and choice labels from the generated catalog before touching REAPER:

```bash
python3 scripts/vst3_control.py search ./vst3-catalog "freq" --plugin pro-q
```

## Step 4: Inspect Current State, Preview, and Apply

Inspect the live FX instance first, optionally preview with `--dry-run`, then apply using formatted display values (`--display`), catalog choice labels (`--choice`), or normalized values (`--normalized`):

```bash
# 1. Inspect current live values on a track FX
python3 scripts/vst3_control.py inspect <REAPER_RESOURCE_PATH> --track "<TRACK_GUID>" --fx "<FX_GUID>" --query "gain"

# 2. Preview target value conversion without editing REAPER
python3 scripts/vst3_control.py set <REAPER_RESOURCE_PATH> \
  --catalog ./vst3-catalog/<slug>.json \
  --track "<TRACK_GUID>" --fx "<FX_GUID>" \
  --param "Output Gain" --display "-3.0 dB" --dry-run

# 3. Apply by formatted display value (binary-searched via FormatParamValueNormalized, verified on readback)
python3 scripts/vst3_control.py set <REAPER_RESOURCE_PATH> \
  --catalog ./vst3-catalog/<slug>.json \
  --track "<TRACK_GUID>" --fx "<FX_GUID>" \
  --param "Output Gain" --display "-3.0 dB"

# 4. Apply a discrete choice by label from the catalog
python3 scripts/vst3_control.py set <REAPER_RESOURCE_PATH> \
  --catalog ./vst3-catalog/<slug>.json \
  --track "<TRACK_GUID>" --fx "<FX_GUID>" \
  --param "Band 1 Shape" --choice "Low Shelf"

# 5. Switch an official host preset
python3 scripts/vst3_control.py preset <REAPER_RESOURCE_PATH> \
  --track "<TRACK_GUID>" --fx "<FX_GUID>" --index 0
```

## Safety Rules

1. **Public specification only**: Only operate parameters and presets exposed through the official VST3 / REAPER API. If a control is GUI-only and not exposed as a VST3 parameter, report that fact clearly rather than guessing.
2. **Never edit blind**: `vst3_control.py set` automatically reads `expectedCount`, `expectedStateChangeCount`, and `expectedNormalized` before writing, verifies readback after writing, and rolls back the FX's exposed parameters on mismatch.
3. **Preserve user state**: Never modify monitoring FX or edit while playback/recording is running. Keep the `restore` payload returned by `set` if you need to undo a test edit cleanly.
