# JSON-IPC Protocol Specification

`lua/bridge.lua` runs inside REAPER (REAPER 7 or later on Windows x64) as a deferred ReaScript and exposes all Lua and Python-bridged commands over atomic JSON files in `<REAPER_RESOURCE_PATH>/Scripts/reaper-api-bridge/ipc/`.

No MCP server or Node.js runtime is required to call it: any language (Python, TypeScript, Rust, Go, etc.) can integrate directly.

## 1. Heartbeat

Every 0.5 seconds, `bridge.lua` atomically updates `ipc/heartbeat.json`:

```json
{
  "instance": "{GUID}",
  "unixMs": 1764500000000,
  "version": "{GetAppVersion() result}",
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

`definitions` come from [`catalog/api-catalog.json`](../catalog/api-catalog.json). The commands of each module and the `params` they read are listed in [COMMANDS.md](COMMANDS.md).

### Allowed `module` Values

| Module | Entry File | Responsibility |
|---|---|---|
| `core` | `lua/core.lua` | Project state, tracks, items, MIDI notes, transport, tempo, actions, undo/redo |
| `ops` | `lua/ops.lua` + `lua/ops_lib/` | Typed `native_api` dispatcher, settings, shortcuts, theme, VST3 scanner, Python/C++ bridge |
| `files` | `lua/files.lua` | Audio file insertion, analysis, render settings, rendering |
| `processing` | `lua/processing.lua` | Audio sample readback, waveform peaks, click repair, phase alignment |
| `metadata` | `lua/metadata.lua` | Item ruler, track MIDI learn, project metadata |
| `system` | `lua/bridge.lua` (`shutdown`) | Cleanly stops the running bridge instance (`{"module": "system", "command": "shutdown", "params": {}}`) |

> Note: The Python bridge commands (`c_call`, `osc_local`, `bridge_request`, `alternate_raw` under `ops`) also need Python enabled in REAPER (**Preferences -> Plug-ins -> ReaScript -> Enable Python**). Paths in `params` are absolute Windows paths.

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

## 4. Rendering Jobs (`files.render_start`)

A render can keep REAPER busy for a long time, so it runs as a durable job that the client reserves before sending the request:

1. Read `files.get_render_settings` and build the `render_start` params (project identity, change counter, expected settings and targets; see the handler in [COMMANDS.md](COMMANDS.md)).
2. Pick a new lowercase UUID as `jobId` and write `ipc/jobs/<jobId>/00000000.json`:
   `{"jobId": "<jobId>", "instance": "<heartbeat instance>", "state": "submitting", "acceptedAt": null, "submittedAt": <unix ms>, "requestExpiresAt": <unix ms + 20000>, "request": <params>, "automaticRetry": false}`.
3. Reserve the bridge by hard-linking that file to `ipc/jobs/active.json`. If `active.json` already exists, another render is running: do not submit.
4. Send the request with `"id": "<jobId>"`, `"module": "files"`, `"command": "render_start"`, `params` that include `jobId`, and `expiresAt` set to `requestExpiresAt`.
5. Follow the job in the newest `ipc/jobs/<jobId>/NNNNNNNN.json`. Final states are `output_produced`, `cancelled_or_failed`, `failed`, `restore_failed`, and `interrupted`. Never resubmit a job ID.

While `ipc/jobs/active.json` exists, the bridge refuses other requests with `Render busy`.
