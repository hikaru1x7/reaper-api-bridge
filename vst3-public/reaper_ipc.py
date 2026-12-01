#!/usr/bin/env python3
"""Zero-dependency JSON-IPC client for the REAPER official public API Lua bridge.

Communicates directly with `<REAPER_RESOURCE_PATH>/Scripts/reaper-api-bridge/ipc/`
using atomic request/response files (no Node.js or external MCP server required).
"""
import json
import pathlib
import time
import uuid


def read_heartbeat(ipc_dir: pathlib.Path, retries: int = 15, delay: float = 0.02) -> dict:
    hb_path = ipc_dir / 'heartbeat.json'
    last_err = None
    for _ in range(retries):
        try:
            return json.loads(hb_path.read_text(encoding='utf-8'))
        except (FileNotFoundError, json.JSONDecodeError, OSError) as err:
            last_err = err
            time.sleep(delay)
    raise RuntimeError(f'REAPER bridge heartbeat unavailable at {hb_path}: {last_err}')


def call_bridge(
    resource_path: pathlib.Path,
    module: str,
    command: str,
    params: dict,
    timeout: float = 30.0,
) -> dict:
    ipc = resource_path / 'Scripts' / 'reaper-api-bridge' / 'ipc'
    hb = read_heartbeat(ipc)
    req_id = str(uuid.uuid4())
    request = {
        'id': req_id,
        'instance': hb['instance'],
        'expiresAt': int((time.time() + timeout) * 1000),
        'module': module,
        'command': command,
        'params': params,
    }
    tmp = ipc / f'request-{req_id}.json.tmp'
    req = ipc / f'request-{req_id}.json'
    resp = ipc / f'response-{req_id}.json'
    tmp.write_text(json.dumps(request, ensure_ascii=False), encoding='utf-8')
    tmp.replace(req)

    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if resp.is_file():
            raw = resp.read_text(encoding='utf-8')
            try:
                resp.unlink()
            except OSError:
                pass
            data = json.loads(raw)
            if not data.get('success'):
                raise RuntimeError(data.get('error', f'Bridge error in {module}.{command}'))
            return data['data']
        time.sleep(0.015)

    try:
        req.unlink()
    except OSError:
        pass
    raise TimeoutError(f'Timed out waiting for REAPER bridge response ({module}.{command})')


def get_project_identity(resource_path: pathlib.Path) -> dict:
    state = call_bridge(resource_path, 'ops', 'inspect', {})
    return {
        'expectedProject': state['project'],
        'expectedProjectId': state['projectId'],
        'stateChangeCount': state['stateChangeCount'],
        'tracks': state.get('tracks', []),
    }
