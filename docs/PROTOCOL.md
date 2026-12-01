# JSON-IPC Protocol Specification

`lua/bridge.lua` runs inside REAPER as a deferred ReaScript and exposes all Lua and Python-bridged APIs over atomic JSON files in `<REAPER_RESOURCE_PATH>/Scripts/reaper-control/ipc/`.

No external MCP server or Node.js runtime is required to call it: any language (Python, TypeScript, Rust, Go, etc.) can integrate directly.

## 1. Heartbeat

Every 0.5 seconds, `bridge.lua` atomically updates `ipc/heartbeat.json`:

```json
{
  "instance": "{GUID}",
  "unixMs": 1764500000000,
  "version": "7.86/x64",
  "transport": "self-owned-reascript"
}
```

Clients read `instance` from `heartbeat.json` and include it in every request to guarantee they are talking to the currently running bridge process.

## 2. Request Format

Write `ipc/request-<uuid>.json` atomically (write `.tmp`, then rename):

```json
{
  "id": "a1b2c3d4-0000-4000-8000-000000000001",
  "instance": "{GUID from heartbeat.json}",
  "expiresAt": 1764500010000,
  "module": "ops",
  "command": "native_api",
  "params": {
    "expectedProject": "C:/path/to/song.rpp",
    "expectedProjectId": "userdata: ...",
    "write": false,
    "calls": [
      { "function": "CountTracks", "args": [{ "type": "ReaProject" }] }
    ],
    "definitions": [
      {
        "name": "CountTracks",
        "route": "typed_headless",
        "mode": "read",
        "parameters": [{ "name": "proj", "type": "ReaProject", "optional": false }],
        "returns": [{ "name": "", "type": "integer" }]
      }
    ]
  }
}
```

### Allowed `module` Values

| Module | Entry File | Responsibility |
|---|---|---|
| `core` | `lua/core.lua` | Project state, tracks, items, MIDI notes, transport, tempo, actions, undo/redo |
| `ops` | `lua/ops.lua` + `lua/ops_lib/` | Typed `native_api` dispatcher (620+ APIs), settings, shortcuts, theme, VST3 scanner, Windows x64 Python/C++ bridge |
| `files` | `lua/files.lua` | Audio file insertion, analysis, render settings, render start/status |
| `processing` | `lua/processing.lua` | Audio sample readback, waveform peaks, click repair, phase alignment |
| `metadata` | `lua/metadata.lua` | Item ruler, track MIDI learn, project metadata |
| `system` | `lua/bridge.lua` (`shutdown`) | Cleanly stops the running bridge instance (`{"module": "system", "command": "shutdown", "params": {}}`) |

> Note: The Python C++ SDK bridge handlers (`c_call`, `osc_local`, `bridge_request`, `alternate_raw` under `ops`) require Windows x64 and Python enabled in REAPER (**Preferences -> Plug-ins -> ReaScript -> Enable Python**). All 734 Lua APIs and the VST3 workflow run on Windows, macOS, and Linux without REAPER Python enabled.

## 3. Response Format

`bridge.lua` executes the handler in `pcall` and atomically writes `ipc/response-<uuid>.json`:

```json
{
  "id": "a1b2c3d4-0000-4000-8000-000000000001",
  "success": true,
  "data": { "...": "..." }
}
```

On failure, `"success": false` and `"error": "<message>"` are returned without crashing the bridge.
