#!/usr/bin/env python3
"""Safe, human-unit VST3 parameter & preset controller using scanned public catalogs.

Supports:
  - search  : instant offline lookup of parameters, units, and discrete choices
  - inspect : live readback of an FX instance on a REAPER track/take
  - set     : safe parameter edit by display value ("-6.0 dB", "1000 Hz"),
              discrete choice label ("Low Shelf"), or normalized value (0..1)
              with readback verification and automatic rollback via fx-parameters.lua
  - preset  : official host preset selection via TrackFX_SetPreset / TrackFX_SetPresetByIndex
"""
import argparse
import json
import pathlib
import re
import sys

from reaper_ipc import call_bridge, get_project_identity

DISPLAY_SPEC_RE = re.compile(r'^\s*([+-]?\d*\.?\d+)\s*(.*?)\s*$')

# Embedded official ReaScript API definitions for standalone preset switching
# (works from both vst3-public/ and installed skills/vst3-public-mcp/scripts/).
PRESET_API_DEFS = {
    'TrackFX_SetPreset': {
        'name': 'TrackFX_SetPreset',
        'route': 'typed_headless',
        'mode': 'write',
        'parameters': [
            {'type': 'MediaTrack', 'name': 'track', 'optional': False},
            {'type': 'integer', 'name': 'fx', 'optional': False},
            {'type': 'string', 'name': 'presetname', 'optional': False},
        ],
        'returns': [{'type': 'boolean', 'name': '', 'optional': False}],
    },
    'TrackFX_SetPresetByIndex': {
        'name': 'TrackFX_SetPresetByIndex',
        'route': 'typed_headless',
        'mode': 'write',
        'parameters': [
            {'type': 'MediaTrack', 'name': 'track', 'optional': False},
            {'type': 'integer', 'name': 'fx', 'optional': False},
            {'type': 'integer', 'name': 'idx', 'optional': False},
        ],
        'returns': [{'type': 'boolean', 'name': '', 'optional': False}],
    },
    'TrackFX_GetPreset': {
        'name': 'TrackFX_GetPreset',
        'route': 'typed_headless',
        'mode': 'read',
        'parameters': [
            {'type': 'MediaTrack', 'name': 'track', 'optional': False},
            {'type': 'integer', 'name': 'fx', 'optional': False},
        ],
        'returns': [
            {'type': 'boolean', 'name': 'retval', 'optional': False},
            {'type': 'string', 'name': 'presetname', 'optional': False},
        ],
    },
}


def cmd_search(args: argparse.Namespace) -> None:
    cat_dir: pathlib.Path = args.catalog_dir
    files = sorted(cat_dir.glob('*.json'))
    if args.plugin:
        needle = args.plugin.lower()
        files = [f for f in files if f.name != 'index.json' and needle in f.stem.lower()]
    else:
        files = [f for f in files if f.name != 'index.json']

    terms = args.query.lower().split()
    matches = []
    for jf in files:
        data = json.loads(jf.read_text(encoding='utf-8'))
        for p in data.get('parameters', []):
            choice_text = ' '.join(c['label'] for c in p.get('choices') or [])
            hay = f"{p['name']} {p.get('ident', '')} {p.get('unit', '')} {choice_text}".lower()
            if all(t in hay for t in terms):
                matches.append({
                    'plugin': data['fxName'],
                    'slug': data['slug'],
                    'index': p['index'],
                    'name': p['name'],
                    'kind': p['kind'],
                    'unit': p.get('unit'),
                    'displayRange': p.get('displayRange'),
                    'choices': p.get('choices'),
                })
                if len(matches) >= args.limit:
                    break
        if len(matches) >= args.limit:
            break

    print(json.dumps({'query': args.query, 'count': len(matches), 'matches': matches}, ensure_ascii=False, indent=2))


def cmd_inspect(args: argparse.Namespace) -> None:
    proj = get_project_identity(args.resource_path)
    params = {
        'action': 'inspect',
        'expectedProject': proj['expectedProject'],
        'expectedProjectId': proj['expectedProjectId'],
        'fxGuid': args.fx,
        'details': True,
        'limit': args.limit,
        'offset': args.offset,
    }
    if args.track:
        params['trackGuid'] = args.track
    else:
        params['takeGuid'] = args.take
    if args.query:
        params['query'] = args.query
    if args.index is not None:
        params['indices'] = [args.index]

    reply = call_bridge(args.resource_path, 'ops', 'fx_parameters', params)
    print(json.dumps(reply, ensure_ascii=False, indent=2))


def resolve_catalog_param(catalog: dict, spec: str) -> dict:
    if spec.isdigit():
        idx = int(spec)
        for p in catalog['parameters']:
            if p['index'] == idx:
                return p
        raise ValueError(f'Parameter index {idx} not found in catalog')
    exact = [p for p in catalog['parameters'] if p['name'] == spec]
    if len(exact) == 1:
        return exact[0]
    ci = [p for p in catalog['parameters'] if p['name'].lower() == spec.lower()]
    if len(ci) == 1:
        return ci[0]
    raise ValueError(f'Parameter "{spec}" did not uniquely match catalog ({len(ci)} case-insensitive hits)')


def cmd_set(args: argparse.Namespace) -> None:
    proj = get_project_identity(args.resource_path)
    target_owner = {'trackGuid': args.track} if args.track else {'takeGuid': args.take}

    cat_param = None
    if args.catalog:
        catalog = json.loads(args.catalog.read_text(encoding='utf-8'))
        cat_param = resolve_catalog_param(catalog, args.param)
        param_index = cat_param['index']
    elif args.param.isdigit():
        param_index = int(args.param)
    else:
        # Resolve directly from live FX when no catalog is supplied
        search = call_bridge(args.resource_path, 'ops', 'fx_parameters', {
            'action': 'inspect',
            'expectedProject': proj['expectedProject'],
            'expectedProjectId': proj['expectedProjectId'],
            **target_owner,
            'fxGuid': args.fx,
            'exactNames': [args.param],
            'details': True,
            'limit': 10,
        })
        if len(search['parameters']) != 1:
            raise RuntimeError(f'Could not uniquely find live parameter "{args.param}"')
        param_index = search['parameters'][0]['index']

    live = call_bridge(args.resource_path, 'ops', 'fx_parameters', {
        'action': 'inspect',
        'expectedProject': proj['expectedProject'],
        'expectedProjectId': proj['expectedProjectId'],
        **target_owner,
        'fxGuid': args.fx,
        'indices': [param_index],
        'details': True,
        'limit': 1,
    })
    if not live['parameters']:
        raise RuntimeError(f'Parameter index {param_index} unavailable on live FX')
    cur = live['parameters'][0]

    edit = {
        'index': cur['index'],
        'exactName': cur['exactName'],
        'ident': cur['ident'],
        'expectedNormalized': cur['normalized'],
    }

    if args.normalized is not None:
        edit['normalized'] = args.normalized
    elif args.choice is not None:
        if not cat_param or not cat_param.get('choices'):
            raise RuntimeError('--choice requires --catalog pointing to a parameter with enumerated choices')
        wanted = args.choice.strip().lower()
        hit = next((c for c in cat_param['choices'] if c['label'].strip().lower() == wanted), None)
        if not hit:
            avail = ', '.join(c['label'] for c in cat_param['choices'])
            raise RuntimeError(f'Choice "{args.choice}" not found; available: {avail}')
        edit['normalized'] = hit['normalized']
    elif args.display is not None:
        match = DISPLAY_SPEC_RE.match(args.display)
        if not match:
            raise RuntimeError(f'Invalid --display value "{args.display}" (expected e.g. "-6.0 dB" or "1000 Hz")')
        val = float(match.group(1))
        unit = match.group(2)
        if not unit and cur.get('displayUnit'):
            unit = cur['displayUnit']
        edit['displayValue'] = val
        edit['unit'] = unit
        edit['displayTolerance'] = args.tolerance
    else:
        raise RuntimeError('Specify one of --display, --choice, or --normalized')

    reply = call_bridge(args.resource_path, 'ops', 'fx_parameters', {
        'action': 'set',
        'expectedProject': live['project'],
        'expectedProjectId': live['projectId'],
        **target_owner,
        'fxGuid': args.fx,
        'expectedCount': live['parameterCount'],
        'expectedStateChangeCount': live['stateChangeCount'],
        'dryRun': args.dry_run,
        'parameters': [edit],
    })
    print(json.dumps(reply, ensure_ascii=False, indent=2))


def cmd_preset(args: argparse.Namespace) -> None:
    proj = get_project_identity(args.resource_path)

    if args.name is not None:
        fn = 'TrackFX_SetPreset'
        fn_args = [{'type': 'MediaTrack', 'guid': args.track}, {'type': 'FX', 'guid': args.fx}, args.name]
    else:
        fn = 'TrackFX_SetPresetByIndex'
        fn_args = [{'type': 'MediaTrack', 'guid': args.track}, {'type': 'FX', 'guid': args.fx}, args.index]

    calls = [
        {'function': fn, 'args': fn_args},
        {'function': 'TrackFX_GetPreset', 'args': [{'type': 'MediaTrack', 'guid': args.track}, {'type': 'FX', 'guid': args.fx}]},
    ]
    reply = call_bridge(args.resource_path, 'ops', 'native_api', {
        'expectedProject': proj['expectedProject'],
        'expectedProjectId': proj['expectedProjectId'],
        'expectedStateChangeCount': proj['stateChangeCount'],
        'write': True,
        'calls': calls,
        'definitions': [PRESET_API_DEFS[c['function']] for c in calls],
    })
    print(json.dumps(reply, ensure_ascii=False, indent=2))


def main() -> None:
    parser = argparse.ArgumentParser(description='Control VST3 plugins via public catalogs and REAPER JSON-IPC.')
    sub = parser.add_subparsers(dest='cmd', required=True)

    p_search = sub.add_parser('search', help='Search generated VST3 catalogs offline')
    p_search.add_argument('catalog_dir', type=pathlib.Path)
    p_search.add_argument('query')
    p_search.add_argument('--plugin', help='Filter by plugin slug substring')
    p_search.add_argument('--limit', type=int, default=25)
    p_search.set_defaults(func=cmd_search)

    p_insp = sub.add_parser('inspect', help='Inspect live FX parameters on a track or take')
    p_insp.add_argument('resource_path', type=pathlib.Path)
    owner_i = p_insp.add_mutually_exclusive_group(required=True)
    owner_i.add_argument('--track', help='Track GUID')
    owner_i.add_argument('--take', help='Take GUID')
    p_insp.add_argument('--fx', required=True, help='FX GUID')
    p_insp.add_argument('--query', help='Filter parameter names')
    p_insp.add_argument('--index', type=int, help='Inspect a specific parameter index')
    p_insp.add_argument('--limit', type=int, default=20)
    p_insp.add_argument('--offset', type=int, default=0)
    p_insp.set_defaults(func=cmd_inspect)

    p_set = sub.add_parser('set', help='Set a parameter by display value, choice label, or normalized value')
    p_set.add_argument('resource_path', type=pathlib.Path)
    owner_s = p_set.add_mutually_exclusive_group(required=True)
    owner_s.add_argument('--track', help='Track GUID')
    owner_s.add_argument('--take', help='Take GUID')
    p_set.add_argument('--fx', required=True, help='FX GUID')
    p_set.add_argument('--catalog', type=pathlib.Path, help='Path to plugin catalog JSON')
    p_set.add_argument('--param', required=True, help='Parameter name or integer index')
    mode = p_set.add_mutually_exclusive_group(required=True)
    mode.add_argument('--display', help='Formatted display value with unit (e.g. "-6.0 dB", "1000 Hz")')
    mode.add_argument('--choice', help='Discrete choice label from catalog (e.g. "Low Shelf")')
    mode.add_argument('--normalized', type=float, help='Normalized value in [0.0, 1.0]')
    p_set.add_argument('--tolerance', type=float, default=0.05, help='Allowed display readback tolerance (default: 0.05)')
    p_set.add_argument('--dry-run', action='store_true', help='Compute target without modifying REAPER')
    p_set.set_defaults(func=cmd_set)

    p_pre = sub.add_parser('preset', help='Switch an official host preset on a track FX')
    p_pre.add_argument('resource_path', type=pathlib.Path)
    p_pre.add_argument('--track', required=True, help='Track GUID')
    p_pre.add_argument('--fx', required=True, help='FX GUID')
    pmode = p_pre.add_mutually_exclusive_group(required=True)
    pmode.add_argument('--name', help='Preset name')
    pmode.add_argument('--index', type=int, help='Preset index')
    p_pre.set_defaults(func=cmd_preset)

    args = parser.parse_args()
    args.func(args)


if __name__ == '__main__':
    main()
