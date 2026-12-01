#!/usr/bin/env python3
"""Fast public-specification VST3 catalog generator for AI/MCP control.

Uses only official REAPER ReaScript APIs over the Lua JSON-IPC bridge
(no reverse engineering, no UI automation, no external extensions required).
Instantiates each target plugin on a temporary track, reads all public VST3
parameters, display units, discrete choices, and host preset metadata in a
single IPC round-trip, removes the temporary track, and emits clean JSON +
Markdown catalogs ready for instant AI lookup and execution.
"""
import argparse
import json
import pathlib
import re
import sys
import time

from reaper_ipc import call_bridge, get_project_identity

NUMERIC_RE = re.compile(r'^\s*([+-]?\d*\.?\d+)\s*(.*?)\s*$')


def slugify(name: str) -> str:
    base = re.sub(r'^[A-Za-z0-9]+:\s*', '', name)
    slug = re.sub(r'[^A-Za-z0-9]+', '-', base).strip('-').lower()
    return slug or 'plugin'


def parse_display_numeric(text):
    if not isinstance(text, str):
        return None, None
    match = NUMERIC_RE.match(text)
    if not match:
        return None, None
    num_str, unit = match.group(1), match.group(2)
    if re.search(r'[\d,]', unit) or re.match(r'^[eE][+-]', unit):
        return None, None
    try:
        return float(num_str), unit
    except ValueError:
        return None, None


def enrich_parameter(raw: dict) -> dict:
    choices = raw.get('choices') or None
    steps = raw.get('steps') or {}
    min_val, min_unit = parse_display_numeric(raw.get('minDisplay'))
    max_val, max_unit = parse_display_numeric(raw.get('maxDisplay'))
    cur_val, cur_unit = parse_display_numeric(raw.get('display'))

    unit = None
    if min_unit is not None and max_unit is not None and min_unit == max_unit:
        unit = min_unit
    elif cur_unit is not None:
        unit = cur_unit

    if steps.get('isToggle'):
        kind = 'toggle'
    elif choices and len(choices) >= 2:
        kind = 'discrete'
    elif min_val is not None and max_val is not None and min_val != max_val:
        kind = 'continuous'
    else:
        kind = 'normalized'

    entry = {
        'index': raw['index'],
        'name': raw['name'],
        'ident': raw.get('ident', ''),
        'kind': kind,
        'defaultNormalized': raw.get('normalized'),
        'defaultDisplay': raw.get('display'),
        'minDisplay': raw.get('minDisplay'),
        'maxDisplay': raw.get('maxDisplay'),
    }
    if unit is not None:
        entry['unit'] = unit
    if min_val is not None and max_val is not None and kind == 'continuous':
        entry['displayRange'] = [min(min_val, max_val), max(min_val, max_val)]
    if choices:
        entry['choices'] = choices
    return entry


def escape_md(text) -> str:
    return str(text if text is not None else '').replace('|', '\\|').replace('\n', ' ').strip()


def write_plugin_markdown(catalog: dict, md_path: pathlib.Path) -> None:
    lines = [
        f"# {catalog['fxName']}",
        '',
        f"- **Format**: `{catalog['fxType'] or 'VST3'}`",
        f"- **FX Ident**: `{catalog['fxIdent']}`",
        f"- **Public Parameters**: {catalog['parameterCount']}",
        f"- **Host Presets**: {catalog['presetCount']}",
        f"- **Scan Time**: {catalog['scanSeconds']:.3f}s",
        '',
        '[Back to Plugin Catalog Index](INDEX.md)',
        '',
        '| # | Parameter Name | Kind | Unit / Range | Default | Choices / Notes |',
        '|---:|---|---|---|---|---|',
    ]
    for p in catalog['parameters']:
        if p['kind'] == 'continuous' and 'displayRange' in p:
            lo, hi = p['displayRange']
            u = f" {p['unit']}" if p.get('unit') else ''
            rng = f'{lo:g} .. {hi:g}{u}'
        elif p.get('minDisplay') or p.get('maxDisplay'):
            rng = f"{p.get('minDisplay', '')} .. {p.get('maxDisplay', '')}"
        else:
            rng = '0 .. 1'

        if p.get('choices'):
            labels = [c['label'] for c in p['choices']]
            preview = ', '.join(labels[:8]) + (f' (+{len(labels) - 8} more)' if len(labels) > 8 else '')
        else:
            preview = f"`ident: {p['ident']}`" if p.get('ident') else ''

        lines.append(
            f"| {p['index']} | {escape_md(p['name'])} | `{p['kind']}` | {escape_md(rng)} | {escape_md(p.get('defaultDisplay', ''))} | {escape_md(preview)} |"
        )
    md_path.write_text('\n'.join(lines) + '\n', encoding='utf-8')


def write_index(out_dir: pathlib.Path) -> None:
    entries = []
    for jf in sorted(out_dir.glob('*.json')):
        if jf.name == 'index.json':
            continue
        data = json.loads(jf.read_text(encoding='utf-8'))
        entries.append({
            'slug': jf.stem,
            'fxName': data['fxName'],
            'fxIdent': data.get('fxIdent', ''),
            'fxType': data.get('fxType', ''),
            'parameterCount': data['parameterCount'],
            'presetCount': data.get('presetCount', 0),
            'continuousCount': sum(1 for p in data['parameters'] if p['kind'] == 'continuous'),
            'discreteCount': sum(1 for p in data['parameters'] if p['kind'] in ('discrete', 'toggle')),
            'jsonFile': jf.name,
            'mdFile': f'{jf.stem}.md',
        })

    (out_dir / 'index.json').write_text(
        json.dumps({'count': len(entries), 'plugins': entries}, ensure_ascii=False, indent=2) + '\n',
        encoding='utf-8',
    )

    lines = [
        '# Public VST3 Parameter Catalog Index',
        '',
        f'Auto-generated from official VST3 public specifications via REAPER ReaScript APIs (**{len(entries)} plugins**).',
        '',
        '| Plugin | Parameters | Continuous | Discrete / Toggle | Host Presets | Table | JSON |',
        '|---|---:|---:|---:|---:|---|---|',
    ]
    for e in entries:
        lines.append(
            f"| {escape_md(e['fxName'])} | {e['parameterCount']} | {e['continuousCount']} | {e['discreteCount']} | {e['presetCount']} | [`{e['mdFile']}`]({e['mdFile']}) | [`{e['jsonFile']}`]({e['jsonFile']}) |"
        )
    (out_dir / 'INDEX.md').write_text('\n'.join(lines) + '\n', encoding='utf-8')


def main() -> None:
    parser = argparse.ArgumentParser(description='Fast public-specification VST3 catalog scanner for REAPER.')
    parser.add_argument('resource_path', type=pathlib.Path, help='Path to REAPER resource directory')
    parser.add_argument('--list', action='store_true', help='List installed plugins without instantiating')
    parser.add_argument('--format', default='VST3', choices=['VST3', 'VST', 'CLAP', 'JS', 'ALL'], help='Plugin format filter (default: VST3)')
    parser.add_argument('--plugin', action='append', default=[], help='Substring filter for plugin names to scan (repeatable)')
    parser.add_argument('--all', action='store_true', help='Scan all matching installed plugins')
    parser.add_argument('--limit', type=int, default=0, help='Maximum number of plugins to scan (0 = unlimited)')
    parser.add_argument('--out', type=pathlib.Path, default=pathlib.Path('vst3-catalog'), help='Output directory for JSON + Markdown catalogs')
    parser.add_argument('--only-missing', action='store_true', help='Skip plugins whose JSON catalog already exists')
    parser.add_argument('--max-choices', type=int, default=32, help='Maximum discrete steps to enumerate labels for (default: 32)')
    args = parser.parse_args()

    listing = call_bridge(args.resource_path, 'ops', 'vst3_public_scan', {
        'action': 'list',
        'format': args.format,
    })
    plugins = listing.get('plugins', [])

    if args.list:
        print(json.dumps({'format': listing['format'], 'count': len(plugins), 'plugins': [p['name'] for p in plugins]}, ensure_ascii=False, indent=2))
        return

    if not args.all and not args.plugin:
        parser.error('Specify --list, --plugin <substring>, or --all')

    targets = plugins
    if args.plugin:
        needles = [s.lower() for s in args.plugin]
        targets = [p for p in plugins if any(n in p['name'].lower() for n in needles)]
    if args.limit > 0:
        targets = targets[:args.limit]

    args.out.mkdir(parents=True, exist_ok=True)
    proj = get_project_identity(args.resource_path)

    results = []
    for p in targets:
        slug = slugify(p['name'])
        json_path = args.out / f'{slug}.json'
        if args.only_missing and json_path.is_file():
            results.append({'plugin': p['name'], 'slug': slug, 'status': 'skipped_existing'})
            continue

        t0 = time.monotonic()
        try:
            raw = call_bridge(args.resource_path, 'ops', 'vst3_public_scan', {
                'action': 'scan',
                'expectedProject': proj['expectedProject'],
                'expectedProjectId': proj['expectedProjectId'],
                'pluginName': p['name'],
                'maxChoices': args.max_choices,
                'sampleChoices': True,
            }, timeout=45.0)
            elapsed = time.monotonic() - t0
            catalog = {
                'schemaVersion': 1,
                'source': 'official-vst3-public-api',
                'slug': slug,
                'requestedName': raw['requestedName'],
                'fxName': raw['fxName'],
                'fxIdent': raw.get('fxIdent', ''),
                'fxType': raw.get('fxType', ''),
                'parameterCount': raw['parameterCount'],
                'presetCount': raw.get('presetCount', 0),
                'currentPreset': raw.get('currentPreset', ''),
                'tracksRestored': raw.get('tracksRestored', False),
                'scanSeconds': round(elapsed, 4),
                'parameters': [enrich_parameter(row) for row in raw.get('parameters', [])],
            }
            json_path.write_text(json.dumps(catalog, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')
            write_plugin_markdown(catalog, args.out / f'{slug}.md')
            results.append({
                'plugin': catalog['fxName'],
                'slug': slug,
                'status': 'ok',
                'parameters': catalog['parameterCount'],
                'presets': catalog['presetCount'],
                'seconds': catalog['scanSeconds'],
                'tracksRestored': catalog['tracksRestored'],
            })
        except Exception as err:
            results.append({
                'plugin': p['name'],
                'slug': slug,
                'status': 'error',
                'error': str(err),
            })

    write_index(args.out)
    print(json.dumps({'scanned': len(results), 'outDir': str(args.out), 'results': results}, ensure_ascii=False, indent=2))
    if any(r['status'] == 'error' for r in results):
        sys.exit(1)


if __name__ == '__main__':
    main()
