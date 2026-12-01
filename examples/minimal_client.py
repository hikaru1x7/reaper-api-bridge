#!/usr/bin/env python3
"""Minimal zero-dependency Python client for the REAPER Lua JSON-IPC bridge.

Usage:
  python3 examples/minimal_client.py <REAPER_RESOURCE_PATH>
"""
import json
import pathlib
import sys
import time
import uuid


def call_bridge(resource_path: pathlib.Path, module: str, command: str, params: dict, timeout: float = 10.0):
    ipc = resource_path / 'Scripts' / 'reaper-api-bridge' / 'ipc'
    hb_path = ipc / 'heartbeat.json'
    heartbeat = None
    for _ in range(15):
        try:
            heartbeat = json.loads(hb_path.read_text(encoding='utf-8'))
            break
        except (FileNotFoundError, json.JSONDecodeError):
            time.sleep(0.02)
    if heartbeat is None:
        raise RuntimeError(f'Bridge heartbeat unavailable: {hb_path}')
    req_id = str(uuid.uuid4())
    request = {
        'id': req_id,
        'instance': heartbeat['instance'],
        'expiresAt': int((time.time() + timeout) * 1000),
        'module': module,
        'command': command,
        'params': params,
    }
    tmp = ipc / f'request-{req_id}.json.tmp'
    req = ipc / f'request-{req_id}.json'
    resp = ipc / f'response-{req_id}.json'
    tmp.write_text(json.dumps(request), encoding='utf-8')
    tmp.replace(req)

    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if resp.is_file():
            data = json.loads(resp.read_text(encoding='utf-8'))
            resp.unlink(missing_ok=True)
            if not data.get('success'):
                raise RuntimeError(data.get('error', 'Unknown bridge error'))
            return data['data']
        time.sleep(0.02)
    raise TimeoutError(f'Timed out waiting for REAPER bridge response ({module}.{command})')


def main():
    if len(sys.argv) < 2:
        print('Usage: python3 examples/minimal_client.py <REAPER_RESOURCE_PATH>')
        sys.exit(1)
    resource = pathlib.Path(sys.argv[1])
    state = call_bridge(resource, 'ops', 'inspect', {})
    print(f"Project: {state['project'] or '(unsaved)'} | Tracks: {len(state['tracks'])} | StateChange: {state['stateChangeCount']}")

    # Example: call an official ReaScript API via native_api (CountTracks)
    api_catalog = json.loads((pathlib.Path(__file__).resolve().parents[1] / 'catalog' / 'api-catalog.json').read_text(encoding='utf-8'))
    count_tracks_def = next(f for f in api_catalog['functions'] if f['name'] == 'CountTracks')
    reply = call_bridge(resource, 'ops', 'native_api', {
        'expectedProject': state['project'],
        'expectedProjectId': state['projectId'],
        'write': False,
        'calls': [{'function': 'CountTracks', 'args': [{'type': 'ReaProject'}]}],
        'definitions': [count_tracks_def],
    })
    print('CountTracks via native_api:', reply['results'][0]['returns'])


if __name__ == '__main__':
    main()
