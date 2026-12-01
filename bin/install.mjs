#!/usr/bin/env node
/**
 * Zero-dependency installer for REAPER API Bridge (reaper-api-bridge).
 *
 * Usage:
 *   npx --allow-git=root github:hikaru1x7/reaper-api-bridge
 *   npx --allow-git=root github:hikaru1x7/reaper-api-bridge --reaper-path <REAPER_RESOURCE_PATH>
 *   npx --allow-git=root github:hikaru1x7/reaper-api-bridge --skill auto|claude|codex|agents|all|none
 *   npx --allow-git=root github:hikaru1x7/reaper-api-bridge --skill-dir <DIR>
 *   npx --allow-git=root github:hikaru1x7/reaper-api-bridge --dry-run
 *
 * On npm 11 or earlier, omit --allow-git=root.
 */
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const PKG_ROOT = path.resolve(HERE, '..');

function printHelp() {
  console.log(`REAPER API Bridge installer (reaper-api-bridge)

Usage:
  npx --allow-git=root github:hikaru1x7/reaper-api-bridge [options]
  (On npm 11 or earlier: npx github:hikaru1x7/reaper-api-bridge [options])

REAPER API Bridge supports REAPER on Windows x64. From another system (such as WSL),
pass the Windows REAPER resource folder with --reaper-path.

Options:
  --reaper-path <dir>   Target REAPER resource directory (auto-detected on Windows if omitted)
  --skill <target>      AI skill target: auto (default), claude, codex, agents, all, none
  --skill-dir <dir>     Custom directory where vst3-public-mcp/ skill will be copied
  --dry-run             Show what would be installed without writing files
  -h, --help            Show this help message`);
}

function parseArgs(argv) {
  const opts = {
    reaperPath: null,
    skill: 'auto',
    skillDir: null,
    dryRun: false,
    help: false,
  };
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === '-h' || arg === '--help') {
      opts.help = true;
    } else if (arg === '--dry-run') {
      opts.dryRun = true;
    } else if (arg === '--reaper-path' && i + 1 < argv.length) {
      opts.reaperPath = argv[++i];
    } else if (arg.startsWith('--reaper-path=')) {
      opts.reaperPath = arg.slice('--reaper-path='.length);
    } else if (arg === '--skill' && i + 1 < argv.length) {
      opts.skill = argv[++i].toLowerCase();
    } else if (arg.startsWith('--skill=')) {
      opts.skill = arg.slice('--skill='.length).toLowerCase();
    } else if (arg === '--skill-dir' && i + 1 < argv.length) {
      opts.skillDir = argv[++i];
    } else if (arg.startsWith('--skill-dir=')) {
      opts.skillDir = arg.slice('--skill-dir='.length);
    } else {
      console.error(`Unknown option: ${arg}`);
      process.exit(1);
    }
  }
  return opts;
}

function detectReaperResourcePath() {
  if (process.env.REAPER_RESOURCE_PATH) {
    return path.resolve(process.env.REAPER_RESOURCE_PATH);
  }
  if (process.platform !== 'win32') {
    console.error('REAPER API Bridge supports REAPER on Windows x64 only. Pass --reaper-path <Windows REAPER resource folder>.');
    process.exit(1);
  }
  const appData = process.env.APPDATA || path.join(os.homedir(), 'AppData', 'Roaming');
  return path.join(appData, 'REAPER');
}

function resolveSkillTargets(skillOpt, customDir) {
  if (customDir) {
    return [path.join(path.resolve(customDir), 'vst3-public-mcp')];
  }
  const home = os.homedir();
  const presets = {
    claude: path.join(home, '.claude', 'skills', 'vst3-public-mcp'),
    codex: path.join(home, '.codex', 'skills', 'vst3-public-mcp'),
    agents: path.join(home, '.agents', 'skills', 'vst3-public-mcp'),
  };

  if (skillOpt === 'none') {
    return [];
  }
  if (skillOpt === 'all') {
    return Object.values(presets);
  }
  if (presets[skillOpt]) {
    return [presets[skillOpt]];
  }
  if (skillOpt !== 'auto') {
    console.error(`Invalid --skill value: ${skillOpt} (expected: auto, claude, codex, agents, all, none)`);
    process.exit(1);
  }

  const detected = [];
  for (const [key, target] of Object.entries(presets)) {
    const parent = path.dirname(path.dirname(target));
    if (fs.existsSync(parent)) {
      detected.push(target);
    }
  }
  return detected.length > 0 ? detected : [presets.agents];
}

function copyTree(srcDir, dstDir, dryRun) {
  let count = 0;
  for (const entry of fs.readdirSync(srcDir, { withFileTypes: true })) {
    if (entry.name === '__pycache__' || entry.name.endsWith('.pyc')) {
      continue;
    }
    const src = path.join(srcDir, entry.name);
    const dst = path.join(dstDir, entry.name);
    if (entry.isDirectory()) {
      count += copyTree(src, dst, dryRun);
    } else if (entry.isFile()) {
      if (!dryRun) {
        fs.mkdirSync(path.dirname(dst), { recursive: true });
        fs.copyFileSync(src, dst);
      }
      count += 1;
    }
  }
  return count;
}

function main() {
  const opts = parseArgs(process.argv.slice(2));
  if (opts.help) {
    printHelp();
    return;
  }

  const reaperRoot = opts.reaperPath
    ? path.resolve(opts.reaperPath)
    : detectReaperResourcePath();
  const scriptsRoot = path.join(reaperRoot, 'Scripts');
  const controlDir = path.join(scriptsRoot, 'reaper-api-bridge');
  const startScript = path.join(scriptsRoot, 'reaper-api-bridge-start.lua');
  const skillTargets = resolveSkillTargets(opts.skill, opts.skillDir);

  const luaCount = copyTree(path.join(PKG_ROOT, 'lua'), controlDir, opts.dryRun);
  const pyCount = copyTree(path.join(PKG_ROOT, 'python'), controlDir, opts.dryRun);

  const startLua = "dofile(reaper.GetResourcePath() .. '/Scripts/reaper-api-bridge/bridge.lua')\n";
  if (!opts.dryRun) {
    fs.mkdirSync(scriptsRoot, { recursive: true });
    fs.writeFileSync(startScript, startLua, 'utf8');
  }

  const skillSrc = path.join(PKG_ROOT, 'skills', 'vst3-public-mcp');
  const installedSkills = [];
  for (const target of skillTargets) {
    const n = copyTree(skillSrc, target, opts.dryRun);
    installedSkills.push({ target, count: n });
  }

  const prefix = opts.dryRun ? '[dry-run] Would install' : 'Installed';
  console.log(`${prefix} REAPER API Bridge:`);
  console.log(`  REAPER bridge (${luaCount} Lua + ${pyCount} Python files) -> ${controlDir}`);
  console.log(`  REAPER startup script -> ${startScript}`);
  if (installedSkills.length === 0) {
    console.log('  AI agent skill -> skipped (--skill none)');
  } else {
    for (const s of installedSkills) {
      console.log(`  AI agent skill (${s.count} files) -> ${s.target}`);
    }
  }

  if (!opts.dryRun) {
    console.log('\nNext step inside REAPER:');
    console.log(`  Load "${startScript}" (Actions -> Show action list -> New action -> Load ReaScript...) and click Run.`);
  }
}

main();
