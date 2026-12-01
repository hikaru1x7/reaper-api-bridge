# REAPER Public API Index

Complete executable mapping for **879 REAPER public APIs**.

## Execution Architecture Summary

| Layer | Count | Entry Code | Platform & Role |
|---|---:|---|---|
| Lua Typed Dispatcher (`native_api`) | 620 | [`lua/ops_lib/native_api/init.lua`](../lua/ops_lib/native_api/init.lua) | Windows / macOS / Linux. Type-checked, GUID-safe, Undo-wrapped batch execution with readback & rollback |
| Lua Dedicated & Guarded Handlers | 114 | [`lua/core.lua`](../lua/core.lua), [`lua/files.lua`](../lua/files.lua), [`lua/ops_lib/handlers/project.lua`](../lua/ops_lib/handlers/project.lua) | Windows / macOS / Linux. Safe high-level handlers for transport, rendering, settings, shortcuts, and audio processing |
| Python Bridge (C++ SDK Only) | 145 | [`python/native_bridge/ccall.py`](../python/native_bridge/ccall.py) | Windows x64 + REAPER Python enabled. Typed `plugin_getapi` dispatcher for C++ SDK functions not exposed to Lua |

## Category Tables

| Category | APIs | Table | Description |
|---|---:|---|---|
| Tracks & Routing | 100 | [`docs/api/tracks.md`](api/tracks.md) | Track creation, properties, selection, sends, folders, and control-surface track controls. |
| Media Items & Takes | 56 | [`docs/api/items-takes.md`](api/items-takes.md) | Media items, takes, stretch markers, comping, and take sources. |
| MIDI & MIDI Editor | 77 | [`docs/api/midi.md`](api/midi.md) | MIDI notes, CC, SysEx, text events, inline/editor queries, and hardware MIDI I/O. |
| FX & Parameters | 98 | [`docs/api/fx.md`](api/fx.md) | Track FX and Take FX chains, parameters, presets, containers, and FX windows. |
| Envelopes & Automation | 49 | [`docs/api/envelopes.md`](api/envelopes.md) | Track/take envelopes, automation items, envelope points, and global automation modes. |
| Project, Transport, Tempo & Markers | 151 | [`docs/api/project-transport.md`](api/project-transport.md) | Projects, tabs, undo, transport playback, tempo/time-signature map, loop/time selection, and markers/regions. |
| Audio Sources, Peaks & Rendering | 48 | [`docs/api/audio-render.md`](api/audio-render.md) | PCM sources, audio accessors, peaks, rendering, preview playback, and audio device info. |
| Actions, UI, Theme & Configuration | 155 | [`docs/api/actions-ui-config.md`](api/actions-ui-config.md) | Action lookup, shortcuts, mouse modifiers, config variables, ExtState, themes, layouts, and windows. |
| C++ SDK Native-Only APIs (Python Bridge) | 145 | [`docs/api/native-cpp-sdk.md`](api/native-cpp-sdk.md) | Public REAPER C++ SDK functions not exposed to Lua, executed via the bundled Windows x64 Python bridge. |
