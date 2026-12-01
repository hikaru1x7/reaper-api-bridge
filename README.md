# REAPER API Bridge

[![REAPER APIs: 879](https://img.shields.io/badge/REAPER_APIs-879-2563eb?style=flat-square)](#reaper-core-all-879-public-apis) [![VST3: Fast Batch Catalog](https://img.shields.io/badge/VST3-Fast_Batch_Catalog-0891b2?style=flat-square)](#vst3-plugins-fast-batch-cataloging-and-control) [![AI and MCP Ready](https://img.shields.io/badge/AI_%26_MCP-Ready-7c3aed?style=flat-square)](#ai-agents-and-mcp-integration)

REAPER API Bridge lets you control REAPER and VST3 plugins from AI agents, MCP servers, and scripts using only REAPER's built-in Lua and the Python standard library. It pairs a fast execution bridge covering all 879 REAPER public APIs with a sub-second VST3 batch cataloger, a CLI controller, and a drop-in AI Agent Skill.

<br>

## REAPER Core: All 879 Public APIs

Every public API exposed by REAPER runs directly inside REAPER without third-party DAW extensions or UI clicking:

| Music Production Task | Examples of What You Can Automate | Layer |
|---|---|---|
| **Session Setup & Mixing** | Create Vocal/Drum/Bass tracks, group folders, set volume/pan/mute/solo, wire reverb/delay sends | Lua |
| **MIDI & Arrangement** | Write or edit chord progressions, basslines, drum patterns, velocity, CC curves, items & takes | Lua |
| **Automation & Song Structure** | Write volume/pan/FX automation curves, tempo changes, time signatures, Intro/Verse/Chorus markers & regions | Lua |
| **Audio & Stems Export** | Drop audio files onto tracks, check loudness/peaks, configure render settings, export 2-mix or stems | Lua |
| **FX Chains & Workflow** | Insert/bypass/reorder FX chains, run any REAPER action, switch layouts/themes, wrap edits in undo blocks | Lua |
| **Low-Level C++ SDK APIs** | Direct PCM audio sources, preview playback, audio hooks, local OSC, and C++ SDK-only functions | Python Bridge (Windows x64) |

- **Fast Execution Architecture**: **620** APIs via a typed Lua dispatcher ([`lua/ops_lib/native_api/`](lua/ops_lib/native_api/init.lua)), **114** dedicated & guarded Lua handlers, and **145** C++ SDK-only APIs via [`python/native-bridge.py`](python/native-bridge.py) (`plugin_getapi`).
- **Platform Support**: All **734 Lua APIs** and the **VST3 workflow** run on Windows, macOS, and Linux (REAPER built-in Lua + Python 3 stdlib). The **145 C++ SDK Python Bridge APIs** require **Windows x64** with Python enabled in REAPER (**Preferences → Plug-ins → ReaScript → Enable Python**).
- **Code-Linked API Reference**: Browse all 879 APIs by category with English descriptions and direct links to the exact implementation lines in [`docs/API_INDEX.md`](docs/API_INDEX.md).

<br>

## VST3 Plugins: Fast Batch Cataloging and Control

On top of REAPER's 879 core APIs, this repo includes a dedicated CLI workflow for **rapidly cataloging installed VST3 plugins and controlling them directly** through the standard VST3 public specification.

### Fast One-Command Batch Cataloging

- **Catalog all installed VST3s in one run**: Extracts each plugin's host-exposed parameters, units (`dB`, `Hz`, `ms`, `%`), ranges, choices, and host presets in a single IPC round-trip (**typically ~0.1–0.2s per plugin**).
- **No UI windows, no project clutter**: Runs headless inside REAPER without popping up plugin GUIs or leaving temporary tracks behind.
- **Incremental scans**: Run with `--only-missing` after installing new plugins to catalog only newly added ones.

### Everyday Music Production Controls Once Cataloged

| Plugin Type | What You Can Control Directly |
|---|---|
| **EQ** | Roll off vocal low end (e.g., 100 Hz Low Cut), boost/cut presence bands (`+2.0 dB` at `3 kHz`), switch filter shapes (`Low Shelf`, `Bell`, `High Cut`) |
| **Compressor & Limiter** | Dial in `Threshold`, `Ratio`, `Attack`, `Release`, `Makeup / Output Gain`, or clipper ceiling |
| **Reverb & Delay** | Adjust `Mix (Wet/Dry)`, `Decay` time, `Pre-delay`, damping, feedback, and sync settings |
| **Synths & Instruments** | Shape `Filter Cutoff`, `Resonance`, `Attack / Release` envelopes, modulation depth, and switch official host presets |

> [!NOTE]
> **Public VST3 specification only (not full GUI control):** This covers the standard parameters and host presets that a plugin officially exposes to the DAW. Controls that exist only inside a plugin's custom GUI (such as internal preset browsers or unexposed UI-only buttons) are out of scope.

<br>

## AI Agents and MCP Integration

Both REAPER's 879 core APIs and the VST3 workflow are built to plug straight into AI agents and MCP tooling:

- **Drop-In AI Agent Skill (VST3)**: Installed automatically during [Installation](#installation) (or manually from [`skills/vst3-public-mcp/`](skills/vst3-public-mcp/SKILL.md)) for Claude Code, Codex, Antigravity, or any Agent Skill-compatible tool so the agent can catalog your installed VST3s once and dial in EQ, compression, reverb, or synth parameters on request.
- **Custom MCP Servers & LLM Runners (All 879 APIs)**: Use [`docs/PROTOCOL.md`](docs/PROTOCOL.md), machine-readable schemas in [`catalog/`](catalog/api-catalog.json), and [`examples/minimal_client.py`](examples/minimal_client.py) to expose any REAPER API over local JSON files in Python, TypeScript, Go, Rust, or any other language.

> [!TIP]
> **Example AI prompts once connected:**
> - *"Scan my installed VST3 plugins into `./vst3-catalog`."*
> - *"Create Vocal, Bass, and Drum tracks, put an EQ on Vocal, and apply a 100 Hz low-cut."*
> - *"Lower the reverb Mix slightly and shorten the Decay time on the vocal bus."*

<br>

## Installation

Requires REAPER 7.x, Node.js 18+ (for the one-command installer), and Python 3 (for the VST3 CLI / example client).

```bash
npx --allow-git=root github:hikaru1x7/reaper-api-bridge
```

> On npm 11 or earlier, `npx github:hikaru1x7/reaper-api-bridge` also works directly.

Then load and run `reaper-control-start.lua` inside REAPER (**Actions → Show action list → New action → Load ReaScript...**, then click **Run**).

- Automatically installs the REAPER Lua/Python bridge, startup script, and the `vst3-public-mcp` AI agent skill (zero external dependencies).
- Options: `--reaper-path <dir>`, `--skill auto|claude|codex|agents|all|none`, `--skill-dir <dir>`, `--dry-run`.

<br>

## Architecture

```mermaid
flowchart LR
  AI["AI Agent (Claude / Codex / etc.)"] --> MCP["Custom MCP Server"]
  AI --> Skill["VST3 Agent Skill & Python CLI"]
  MCP -->|"JSON files"| Bridge["bridge.lua (inside REAPER)"]
  Skill -->|"JSON files"| Bridge
  Scripts["Scripts (any language)"] -->|"JSON files"| Bridge
  Bridge --> Lua["Lua Engine (734 APIs + VST3 Scanner)"]
  Bridge --> Py["Python Bridge (145 C++ SDK APIs, Win x64)"]
  Lua --> REAPER["REAPER & VST3 Plugins"]
  Py --> REAPER
```

<br>

*Independent, unofficial project. Not affiliated with Cockos Incorporated or Steinberg Media Technologies GmbH.*
