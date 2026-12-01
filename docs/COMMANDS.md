# Bridge Commands

Each request names a `module` and a `command` ([protocol](PROTOCOL.md)). This page lists the commands that run the 879 APIs in [API_INDEX.md](API_INDEX.md) and the fields of `params` that each handler reads. Open the linked handler for types, limits, and the shape of the reply.

## Common Parameters

- `expectedProject`, `expectedProjectId`: the path and identity of the current project, read from `core.get_project_info` (`project`, `projectId`). Commands check them so a request never acts on another project.
- `expectedStateChangeCount`: the project change counter (`stateChangeCount`) read just before an edit. The edit is refused when the project changed in between.
- `write: true`: required by `ops.native_api` and `ops.c_call` batches that change the project, windows, or user input.
- `dryRun: true`: validates a request without changing anything, where the handler reads it.

## Commands

| Command | APIs | Handler | Parameters read by the handler |
|---|---:|---|---|
| `core.get_action` | 4 | [`lua/core.lua`](../lua/core.lua) | `action`, `section` |
| `core.get_tempo_map` | 1 | [`lua/core.lua`](../lua/core.lua) | `expectedProject`, `expectedProjectId` |
| `core.list_available_fx` | 1 | [`lua/core.lua`](../lua/core.lua) | (none) |
| `core.redo_project` | 1 | [`lua/core.lua`](../lua/core.lua) | `expectedLabel`, `expectedProject`, `expectedProjectId`, `expectedStateChangeCount` |
| `core.run_action` | 3 | [`lua/core.lua`](../lua/core.lua) | `acknowledgeRisk`, `action`, `controlValue`, `expectedContext`, `expectedControllerSend`, `expectedControllerTargets`, `expectedPanMode`, `expectedProject`, `expectedProjectId`, `expectedRecordArm`, `expectedStateChangeCount`, `expectedToggle`, `expectedTrackFxEnabled`, `expectedTrackGuid`, `expectedTrackMute`, `expectedTrackSolo`, `inspectedNativeName`, `observe`, `prepareWindowSection`, `regionSeek`, `rulerLane`, `section` |
| `core.save_project` | 1 | [`lua/core.lua`](../lua/core.lua) | `expectedProject`, `expectedProjectId` |
| `core.search_actions` | 6 | [`lua/core.lua`](../lua/core.lua) | `limit`, `offset`, `query`, `section` |
| `core.set_cursor_position` | 2 | [`lua/core.lua`](../lua/core.lua) | `expectedProject`, `expectedProjectId`, `position` |
| `core.set_track_property` | 9 | [`lua/core.lua`](../lua/core.lua) | `expected`, `expectedGuid`, `expectedProject`, `expectedProjectId`, `property`, `track`, `value` |
| `core.transport` | 7 | [`lua/core.lua`](../lua/core.lua) | `action`, `expectedProject`, `expectedProjectId` |
| `core.undo_project` | 7 | [`lua/core.lua`](../lua/core.lua) | `expectedLabel`, `expectedProject`, `expectedProjectId`, `expectedStateChangeCount` |
| `files.analyze_audio_file` | 2 | [`lua/files.lua`](../lua/files.lua) | `mode`, `path`, `start` |
| `files.get_render_settings` | 2 | [`lua/files.lua`](../lua/files.lua) | (none) |
| `files.insert_audio_file` | 3 | [`lua/files.lua`](../lua/files.lua) | `expectedProject`, `expectedProjectId`, `path`, `position`, `trackGuid` |
| `files.render_start` | 3 | [`lua/files.lua`](../lua/files.lua) | `collectStatistics`, `expectedSettings`, `expectedStateChangeCount`, `expectedTargets`, `jobId` |
| `metadata.item_ruler` | 7 | [`lua/metadata.lua`](../lua/metadata.lua) | `action`, `dryRun`, `expectedProject`, `expectedProjectId`, `expectedStateChangeCount`, `itemGuid`, `mode`, `timeSignature`, `useProjectTimeSignature` |
| `metadata.track_midi_learn` | 3 | [`lua/metadata.lua`](../lua/metadata.lua) | `action`, `binding`, `control`, `dryRun`, `expectedProject`, `expectedProjectId`, `expectedStateChangeCount`, `mode`, `trackGuid` |
| `ops.alternate_raw` | 3 | [`lua/ops_lib/handlers/native_bridge.lua`](../lua/ops_lib/handlers/native_bridge.lua) | `expectedProject`, `expectedProjectId`, `keys`, `version` |
| `ops.automation_override` | 1 | [`lua/ops_lib/handlers/project.lua`](../lua/ops_lib/handlers/project.lua) | `dryRun`, `expected`, `expectedProject`, `expectedProjectId`, `value` |
| `ops.bridge_request` | 22 | [`lua/ops_lib/handlers/native_bridge.lua`](../lua/ops_lib/handlers/native_bridge.lua) | `api`, `expectedProject`, `expectedProjectId`, `request` |
| `ops.c_call` | 117 | [`lua/ops_lib/handlers/native_bridge.lua`](../lua/ops_lib/handlers/native_bridge.lua) | `calls`, `expectedProject`, `expectedProjectId`, `expectedStateChangeCount`, `write` |
| `ops.extension_state` | 5 | [`lua/ops_lib/handlers/settings.lua`](../lua/ops_lib/handlers/settings.lua) | `action`, `dryRun`, `expected`, `expectedExists`, `expectedProject`, `expectedProjectId`, `expectedStateChangeCount`, `key`, `limit`, `offset`, `persist`, `scope`, `section`, `value` |
| `ops.fx_editor` | 6 | [`lua/ops_lib/handlers/media_fx.lua`](../lua/ops_lib/handlers/media_fx.lua) | `fxGuid`, `hideChain`, `inspectOnly`, `takeGuid`, `trackGuid`, `view`, `visible` |
| `ops.host_catalogs` | 6 | [`lua/ops_lib/handlers/media_fx.lua`](../lua/ops_lib/handlers/media_fx.lua) | `expectedProject`, `expectedProjectId`, `kind`, `limit`, `offset`, `trackGuid` |
| `ops.layout` | 2 | [`lua/ops_lib/handlers/settings.lua`](../lua/ops_lib/handlers/settings.lua) | `action`, `color`, `dryRun`, `expected`, `expectedTheme`, `layout`, `parameter`, `parameterName`, `section`, `themeFile`, `value` |
| `ops.mouse_modifiers` | 1 | [`lua/ops_lib/handlers/settings.lua`](../lua/ops_lib/handlers/settings.lua) | `action`, `changes`, `context`, `contexts`, `dryRun`, `expected`, `expectedProject`, `expectedProjectId`, `modifier` |
| `ops.native_api` | 623 | [`lua/ops_lib/native_api/init.lua`](../lua/ops_lib/native_api/init.lua) | `calls`, `definitions`, `dryRun`, `expectedProject`, `expectedProjectId`, `expectedStateChangeCount`, `write` |
| `ops.open_window` | 2 | [`lua/ops_lib/handlers/settings.lua`](../lua/ops_lib/handlers/settings.lua) | `action`, `expectedProject`, `expectedProjectId`, `preferencesPage`, `preferencesPageId` |
| `ops.osc_local` | 3 | [`lua/ops_lib/handlers/native_bridge.lua`](../lua/ops_lib/handlers/native_bridge.lua) | `expectedProject`, `expectedProjectId`, `expectedStateChangeCount`, `send`, `waitMs` |
| `ops.project` | 3 | [`lua/ops_lib/handlers/project.lua`](../lua/ops_lib/handlers/project.lua) | `action`, `expectedProject`, `expectedProjectId`, `expectedStateChangeCount`, `ignoreDefaultTemplate`, `newTab`, `path`, `targetProjectId` |
| `ops.project_playrate` | 1 | [`lua/ops_lib/handlers/project.lua`](../lua/ops_lib/handlers/project.lua) | `dryRun`, `expected`, `expectedProject`, `expectedProjectId`, `expectedStateChangeCount`, `value` |
| `ops.set_track_settings` | 1 | [`lua/ops_lib/handlers/project.lua`](../lua/ops_lib/handlers/project.lua) | `dryRun`, `expectedProject`, `expectedProjectId`, `updates` |
| `ops.settings` | 2 | [`lua/ops_lib/handlers/settings.lua`](../lua/ops_lib/handlers/settings.lua) | `action`, `changes`, `dryRun`, `expectedProject`, `expectedProjectId`, `keys`, `limit`, `names`, `offset`, `optionEncodings`, `query` |
| `ops.shortcuts` | 3 | [`lua/ops_lib/handlers/settings.lua`](../lua/ops_lib/handlers/settings.lua) | `action`, `commandId`, `dryRun`, `expectedProject`, `expectedProjectId`, `expectedShortcuts`, `index`, `script`, `section`, `shortcut` |
| `ops.theme` | 2 | [`lua/ops_lib/handlers/settings.lua`](../lua/ops_lib/handlers/settings.lua) | `action`, `expectedTheme`, `path` |
| `processing.audio_read` | 7 | [`lua/processing.lua`](../lua/processing.lua) | `duration`, `expectedProject`, `expectedProjectId`, `expectedStateChangeCount`, `sampleRate`, `start`, `takeGuid`, `token` |
| `processing.source_properties` | 1 | [`lua/processing.lua`](../lua/processing.lua) | `expectedProject`, `expectedProjectId`, `expectedStateChangeCount`, `takeGuids` |
| `processing.source_waveform` | 3 | [`lua/processing.lua`](../lua/processing.lua) | `bins`, `duration`, `expectedProject`, `expectedProjectId`, `expectedStateChangeCount`, `start`, `takeGuid` |
| `processing.take_source` | 3 | [`lua/processing.lua`](../lua/processing.lua) | `action`, `activate`, `dryRun`, `expectedActiveTakeGuid`, `expectedAllTakesPlay`, `expectedProject`, `expectedProjectId`, `expectedStateChangeCount`, `name`, `path`, `takeGuid` |

`core.transport` takes `action` (`play`, `pause`, `stop`, or `record`). `processing.audio_read` writes the samples to `ipc/audio-<token>.f32` (32-bit float, interleaved) and returns its size; the caller reads and deletes the file.

## Python Bridge Commands (C++ SDK)

These commands run REAPER's built-in Python (enable **Preferences -> Plug-ins -> ReaScript -> Enable Python**). Request strings use tab-separated fields; text values are sent as hexadecimal UTF-8 bytes.

### `ops.c_call`

`params`: `expectedProject`, `expectedProjectId`, optional `expectedStateChangeCount`, `write`, and `calls`: a list of `{"name": "<C++ function>", "ret": "<return kind>", "args": [...]}` (up to 20 arguments). Calls run in order in one batch; the first failing call stops the batch.

| Argument | Meaning |
|---|---|
| `i:<integer>`, `d:<double>`, `f:<float>`, `n:` | Integer, double, float, or a null pointer |
| `s:<hex>` | NUL-terminated string (hex bytes) |
| `{"object": "ReaProject"}` | The current project |
| `{"object": "MediaTrack" \| "MediaItem" \| "MediaItem_Take", "guid": "<GUID>"}` | A track, item, or take by GUID |
| `{"object": "PCM_source", "takeGuid": "<GUID>"}` | The source of a take |
| `R:<n>[:<type>]`, `D:<n>[:<type>]` | The pointer returned by call `n` of the same batch (`D` also releases it after this call) |
| `A:<i\|q\|d\|f\|u\|c>:<count>[:<initial>]` | An array the function fills; its contents are returned |
| `W:<window>`, `M:<menu>`, `N:` | A window or menu of this REAPER, or a new empty popup menu whose items are returned |
| `K:<section id>`, `Z:<index>[:<guid hex>]`, `T:<hex name>` | An action section, a region/marker, or an icon theme entry |
| `E:<frame>:<hex bytes>`, `C:<flags>:<key>:<command>`, `G:<window>:<msg>:<wParam>:<lParam>` | A MIDI event, an accelerator, or a window message |
| `F:<i32\|i64\|f64\|f32\|u8><a\|d>` | An ascending or descending comparator for sort functions |

Return kinds: `v` void, `i` int32, `u` uint32, `q` int64, `d` double, `f` float, `b` bool, `s` string (hex), `S` double-NUL string list (hex), `x<i|q|d|f|b|c|g>` value behind the returned pointer, `p<type>` pointer, `o<type>|<destroyer>` owned object released at the end of the batch, `h<destroyer>` owned string. The reply `output` has one line per call (`<index>\tok\t<value>` or `<index>\terr\t<message>`) and a last line `released\t<count>`.

### `ops.bridge_request`

`params`: `expectedProject`, `expectedProjectId`, `api`, and `request` (one line). The reply has `status` and `output`.

| `api` | `request` |
|---|---|
| `preview` | `create\t<take\|file>\t<take GUID or hex path>\t<volume>\t<loop 0/1>\t<output channel>\t<track GUID or empty>`, `call\t<id>\t<PlayPreview\|PlayPreviewEx\|PlayTrackPreview\|PlayTrackPreview2\|PlayTrackPreview2Ex\|StopPreview\|StopTrackPreview\|StopTrackPreview2\|StartPreviewFade>\t[<arg>\t<arg>]`, `set\t<id>\t<volume\|curpos\|loop>\t<value>`, `destroy\t<id>`, `list` |
| `peaks` | `<name>\t<take GUID>\t<start seconds>\t<peak rate>\t<points>\t<channels>` |
| `audio` | `measure\t<block limit>\t<wait ms>` (registers an audio hook, measures channel peaks, then removes the hook) |
| `internal` | `timer`, `bigbuf\t<track GUID>`, `screenset\t<new\|old>`, `localize_menu\t<section>\t<menu id>`, `localize_dialog\t<prepare\|init>\t<dialog id>`, `mpeg\t<path>`, `mp3meta\t<path>`, `vac`, `simple\t<seconds>`: each registers or creates the object, checks it, and removes it again |

### `ops.osc_local` and `ops.alternate_raw`

`ops.osc_local` opens REAPER's local OSC handler for one round trip: `waitMs` (0-3000) and an optional `send: {"address": "/...", "tags": "i|f|s", "value": "<text>"}` (with `expectedStateChangeCount`). `ops.alternate_raw` reads the raw bytes of configuration variables through `get_config_var` / `projectconfig_var_addr`: `keys` (setting names) and `version` (the REAPER version from the heartbeat).
