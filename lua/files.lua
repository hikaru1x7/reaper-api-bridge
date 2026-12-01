-- Portions adapted under the MIT License:
--   Copyright (c) 2026 David Russell (reaper-daemon: render auto-close guard)
--   Copyright (c) 2024-2026 TwelveTake Studios LLC (reaper-mcp: render statistics helpers)
-- See LICENSE at the repository root for full MIT License terms.

local function target(r, p)
  local proj, path = r.EnumProjects(-1, '')
  assert(path == p.expectedProject and tostring(proj) == p.expectedProjectId, 'Project changed')
  assert(r.GetAllProjectPlayStates(0) == 0, 'Stop all transports first')
  return proj, path
end

local function absolute(path, extension)
  assert(
    type(path) == 'string' and path:match('^[A-Za-z]:[/\\]') and not path:find('[\r\n%z]'),
    'Absolute Windows path required'
  )
  if extension then
    assert(path:lower():sub(-#extension) == extension, 'Wrong file extension')
  end
end

local function safe_files(r)
  return dofile(r.GetResourcePath() .. '/Scripts/reaper-control/safe-files.lua')
end

local function read(path)
  local f = assert(io.open(path, 'rb'), 'File unavailable')
  local s = f:read('*a')
  f:close()
  return s
end

local function write_new(r, path, text)
  return safe_files(r).write_new(r, path, text)
end

local function find_track(r, proj, guid)
  for i = -1, r.CountTracks(proj) - 1 do
    local t = i == -1 and r.GetMasterTrack(proj) or r.GetTrack(proj, i)
    if r.GetTrackGUID(t) == guid then
      return t, i
    end
  end
  error('Track GUID not found')
end

local function selected(r, proj)
  local out = {}
  for i = -1, r.CountTracks(proj) - 1 do
    local t = i == -1 and r.GetMasterTrack(proj) or r.GetTrack(proj, i)
    if r.IsTrackSelected(t) then
      out[#out + 1] = t
    end
  end
  return out
end

local function selection(r, proj, list)
  for i = -1, r.CountTracks(proj) - 1 do
    r.SetTrackSelected(i == -1 and r.GetMasterTrack(proj) or r.GetTrack(proj, i), false)
  end
  for _, t in ipairs(list) do
    if r.ValidatePtr2(proj, t, 'MediaTrack*') then
      r.SetTrackSelected(t, true)
    end
  end
end

local numbers = {
  'RENDER_SETTINGS',
  'RENDER_BOUNDSFLAG',
  'RENDER_CHANNELS',
  'RENDER_SRATE',
  'RENDER_STARTPOS',
  'RENDER_ENDPOS',
  'RENDER_TAILFLAG',
  'RENDER_TAILMS',
  'RENDER_ADDTOPROJ',
  'RENDER_DITHER',
  'RENDER_NORMALIZE',
  'RENDER_NORMALIZE_TARGET',
  'RENDER_BRICKWALL',
  'RENDER_FADEIN',
  'RENDER_FADEOUT',
  'RENDER_FADEINSHAPE',
  'RENDER_FADEOUTSHAPE',
  'RENDER_FADELPF',
  'RENDER_PADSTART',
  'RENDER_PADEND',
  'RENDER_TRIMSTART',
  'RENDER_TRIMEND',
  'RENDER_DELAY'
}

local strings = {
  'RENDER_FILE',
  'RENDER_PATTERN',
  'RENDER_FORMAT',
  'RENDER_FORMAT2',
  'RENDER_EXTRAFILEDIR'
}

local function render_state(r, proj)
  local result = { numbers = {}, strings = {} }
  for _, k in ipairs(numbers) do
    result.numbers[k] = r.GetSetProjectInfo(proj, k, 0, false)
  end
  for _, k in ipairs(strings) do
    local ok, v = r.GetSetProjectInfo_String(proj, k, '', false)
    if ok then
      result.strings[k] = v
    end
  end
  local _, targets = r.GetSetProjectInfo_String(proj, 'RENDER_TARGETS', '', false)
  result.targets = {}
  for path in targets:gmatch('[^;]+') do
    result.targets[#result.targets + 1] = path
  end
  return result
end

-- Render-stat preference guard adapted from reaper-daemon (MIT, David Russell, 2026),
-- bridge/reaper_agent_bridge.lua @ b906ce476e28676d2fd860d1ba5a7257c595a89f.
-- This version uses official configuration APIs and has no SWS/runtime dependency.
-- See LICENSE at the repository root for full MIT License terms.
local function with_render_statistics(r, work, onRestore)
  assert(
    r.GetAppVersion():match('^7%.'),
    'REAPER 7.x is required for render-stat preference bits'
  )
  local readable, raw = r.get_config_var_string('renderclosewhendone')
  local original = readable and math.tointeger(tonumber(raw))
  assert(original, 'Cannot inspect render-stat preferences')

  local wanted = original | 1 | (1 << 21)
  local function set(value)
    local result = r.set_config_var_string('renderclosewhendone', tostring(value), 0)
    local ok, actual = r.get_config_var_string('renderclosewhendone')
    return result ~= 0 and ok and tonumber(actual) == value
  end

  if not set(wanted) then
    local restored = set(original)
    if onRestore then onRestore(restored) end
    error('Render-stat preference setup failed; restored=' .. tostring(restored))
  end

  local ok, result = pcall(work)
  local restored = set(original)
  if onRestore then onRestore(restored) end
  assert(restored, 'Render-stat preferences could not be restored; inspect current settings')
  if not ok then error(result) end
  return result
end

local function render_statistics(r, proj, summary, action)
  local ok, raw = r.GetSetProjectInfo_String(
    proj,
    summary and 'RENDER_STATS_SUMMARY' or 'RENDER_STATS',
    action and tostring(action) or '',
    false
  )
  assert(ok, 'Render statistics unavailable')
  return {
    available = raw ~= '',
    raw = raw,
    source = summary and 'RENDER_STATS_SUMMARY' or 'RENDER_STATS',
    freshlyRendered = action ~= nil
  }
end

local function same_number(a, b)
  return type(a) == 'number'
    and type(b) == 'number'
    and (a == b or math.abs(a - b) <= 1e-12 * math.max(1, math.abs(a), math.abs(b)))
end

local function keys(list)
  local t = {}
  for _, k in ipairs(list) do
    t[k] = true
  end
  return t
end

local numberKeys, stringKeys = keys(numbers), keys(strings)
local M = {}

local normalizationModes = {
  lufs_i = 0,
  rms_i = 1,
  peak = 2,
  true_peak = 3,
  lufs_m_max = 4,
  lufs_s_max = 5
}

-- Unity-gain ambiguity check adapted from TwelveTake rendered_file_peak (MIT).
-- Copyright (c) 2024-2026 TwelveTake Studios LLC; see third-party/TwelveTake-LICENSE.txt.
-- A silent/unmeasurable source can return unity for every target, including -6 dB.
local function normalization_gain(r, source, mode, targetDb, start, finish)
  -- Video-source initialization/normalization can block REAPER's main thread.
  -- Never send VIDEO (including a section parent) into synchronous normalization.
  local current = source
  for _ = 1, 32 do
    assert(
      r.GetMediaSourceType(current, '') ~= 'VIDEO',
      'Video normalization is unavailable; extract audio to WAV with the updated external FFmpeg first'
    )
    current = r.GetMediaSourceParent(current)
    if not current then break end
  end

  local gain = r.CalculateNormalization(source, mode, targetDb, start, finish)
  if not gain or gain <= 0 or gain >= math.huge or gain ~= gain then return nil end
  if math.abs(gain - 1) < .01 then
    local lower = r.CalculateNormalization(source, mode, targetDb - 6, start, finish)
    if not lower or lower <= 0 or lower >= math.huge or lower ~= lower or lower > gain * .75 then
      return nil
    end
  end
  return gain
end

M.analyze_audio_file = function(p, h)
  local r = h.reaper
  absolute(p.path)
  assert(r.file_exists(p.path), 'Audio file missing')
  local ext = (p.path:match('%.([^%.]+)$') or ''):lower()
  local video = {
    mkv = true,
    webm = true,
    mp4 = true,
    m4v = true,
    mov = true,
    avi = true,
    wmv = true,
    flv = true,
    mpg = true,
    mpeg = true,
    ts = true,
    m2ts = true,
    ogv = true
  }
  assert(
    not video[ext],
    'Video container analysis is unavailable; extract audio to WAV with the updated external FFmpeg first'
  )

  local source = r.PCM_Source_CreateFromFileEx(p.path, true)
  assert(source, 'Cannot open audio source')
  local ok, result = pcall(function()
    assert(r.GetMediaSourceNumChannels(source) > 0, 'Source has no audio channels')
    local duration, isQN = r.GetMediaSourceLength(source)
    assert(not isQN, 'MIDI is not an audio file')
    local start = p.start or 0
    local finish = p['end'] or duration
    assert(start >= 0 and finish > start and finish <= duration + .001, 'Invalid source analysis interval')
    local gain = normalization_gain(r, source, normalizationModes[p.mode], 0, start, finish)
    return {
      path = p.path,
      mode = p.mode,
      status = gain and 'measured' or 'silent_or_unavailable',
      level = gain and -20 * math.log(gain, 10) or nil,
      unit = p.mode:match('^lufs') and 'LUFS'
        or p.mode == 'true_peak' and 'dBTP'
        or p.mode == 'rms_i' and 'dB (REAPER RMS-I)'
        or 'dBFS',
      start = start,
      ['end'] = finish,
      sampleRate = r.GetMediaSourceSampleRate(source),
      channels = r.GetMediaSourceNumChannels(source),
      position = 'source file; excludes project FX/faders',
      engine = 'REAPER CalculateNormalization; ambiguous unity checked at a second target',
      guiInputOperations = 0
    }
  end)

  r.PCM_Source_Destroy(source)
  if not ok then error(result) end
  return result
end

M.normalize_items = function(p, h)
  local r = h.reaper
  local proj = target(r, p)
  assert(p.expectedStateChangeCount == r.GetProjectStateChangeCount(proj), 'Project changed')
  local tasks = {}
  local seen = {}

  for _, guid in ipairs(p.takeGuids) do
    local take = r.GetMediaItemTakeByGUID(proj, guid)
    assert(take and not r.TakeIsMIDI(take), 'Expected an audio take GUID')
    local item = r.GetMediaItemTake_Item(take)
    assert(not seen[item], 'Multiple takes from the same item are ambiguous')
    seen[item] = true
    assert(
      r.GetActiveTake(item) == take and r.GetMediaItemInfo_Value(item, 'B_ALLTAKESPLAY') == 0,
      'Normalize the single active take only'
    )

    local source = r.GetMediaItemTake_Source(take)
    local length, isQN = r.GetMediaSourceLength(source)
    assert(not isQN and length > 0, 'Not a measurable audio source')
    local start, finish = 0, length
    if p.scope == 'item' then
      start = r.GetMediaItemTakeInfo_Value(take, 'D_STARTOFFS')
      finish = start
        + r.GetMediaItemInfo_Value(item, 'D_LENGTH') * r.GetMediaItemTakeInfo_Value(take, 'D_PLAYRATE')
      if finish > length and r.GetMediaItemInfo_Value(item, 'B_LOOPSRC') ~= 0 then
        assert(
          p.mode == 'peak' or p.mode == 'true_peak',
          'Looped RMS/LUFS needs explicit source scope or a rendered source'
        )
        start = 0
        finish = length
      end
      finish = math.min(length, finish)
      assert(start >= 0 and finish > start, 'Source interval unavailable')
    end

    local takeGain = math.abs(r.GetMediaItemTakeInfo_Value(take, 'D_VOL'))
    assert(takeGain > 0, 'Take gain is zero')
    local gain = normalization_gain(r, source, normalizationModes[p.mode], p.targetDb, start, finish)
    assert(gain, 'Silent/unmeasurable source; no gain edits applied')
    tasks[#tasks + 1] = {
      item = item,
      takeGuid = guid,
      before = r.GetMediaItemInfo_Value(item, 'D_VOL'),
      after = gain / takeGain,
      start = start,
      ['end'] = finish
    }
  end

  assert(p.expectedStateChangeCount == r.GetProjectStateChangeCount(proj), 'Project changed during source analysis')
  if p.dryRun then
    local out = {}
    for _, t in ipairs(tasks) do
      out[#out + 1] = {
        takeGuid = t.takeGuid,
        before = t.before,
        after = t.after,
        start = t.start,
        ['end'] = t['end']
      }
    end
    return { dryRun = true, items = out }
  end

  r.Undo_BeginBlock2(proj)
  local ok, err = pcall(function()
    for _, t in ipairs(tasks) do
      assert(r.SetMediaItemInfo_Value(t.item, 'D_VOL', t.after), 'Item gain write failed')
      assert(math.abs(r.GetMediaItemInfo_Value(t.item, 'D_VOL') - t.after) < 1e-9, 'Item gain readback differs')
    end
  end)

  if not ok then
    for _, t in ipairs(tasks) do
      r.SetMediaItemInfo_Value(t.item, 'D_VOL', t.before)
    end
  end
  r.Undo_EndBlock2(proj, 'MCP: normalize source/item gain', -1)
  if not ok then error(err) end

  local out = {}
  for _, t in ipairs(tasks) do
    out[#out + 1] = {
      takeGuid = t.takeGuid,
      before = t.before,
      after = t.after,
      sourceStart = t.start,
      sourceEnd = t['end']
    }
  end
  return {
    items = out,
    mode = p.mode,
    targetDb = p.targetDb,
    scope = p.scope,
    note = 'Source-based normalization, before item/take FX and track gain. Verify actual sound separately.',
    guiInputOperations = 0
  }
end

M.get_render_settings = function(_, h)
  local r = h.reaper
  local proj, path = r.EnumProjects(-1, '')
  local state = render_state(r, proj)
  state.project = path
  state.projectId = tostring(proj)
  state.stateChangeCount = r.GetProjectStateChangeCount(proj)
  state.dirty = r.IsProjectDirty(proj)
  return state
end

M.set_render_settings = function(p, h)
  local r = h.reaper
  local proj = target(r, p)
  local before = render_state(r, proj)
  for k, v in pairs(p.numbers or {}) do
    assert(numberKeys[k], 'Unsupported numeric render field')
    assert(
      p.expected and p.expected.numbers and same_number(p.expected.numbers[k], before.numbers[k]),
      'Render value changed: ' .. k
    )
    assert(type(v) == 'number', 'Numeric value required')
  end
  for k, v in pairs(p.strings or {}) do
    assert(stringKeys[k], 'Unsupported string render field')
    assert(
      p.expected and p.expected.strings and p.expected.strings[k] == before.strings[k],
      'Render value changed: ' .. k
    )
    assert(type(v) == 'string' and not v:find('[\r\n%z]'), 'Invalid render string')
  end
  if p.dryRun then
    return { dryRun = true, before = before }
  end

  local after
  local ok, err = pcall(function()
    for k, v in pairs(p.numbers or {}) do
      r.GetSetProjectInfo(proj, k, v, true)
    end
    for k, v in pairs(p.strings or {}) do
      assert(r.GetSetProjectInfo_String(proj, k, v, true), 'Render field rejected: ' .. k)
    end
    after = render_state(r, proj)
    for k, v in pairs(p.numbers or {}) do
      assert(after.numbers[k] == v, 'Render readback mismatch: ' .. k)
    end
    for k, v in pairs(p.strings or {}) do
      if k ~= 'RENDER_FORMAT' and k ~= 'RENDER_FORMAT2' then
        assert(after.strings[k] == v, 'Render readback mismatch: ' .. k)
      end
    end
  end)

  if not ok then
    for k in pairs(p.numbers or {}) do
      r.GetSetProjectInfo(proj, k, before.numbers[k], true)
    end
    for k in pairs(p.strings or {}) do
      r.GetSetProjectInfo_String(proj, k, before.strings[k], true)
    end
    return nil, tostring(err) .. '; previous render fields restored'
  end
  return { before = before, after = after }
end

M.render_start = function(p, h)
  local engine = dofile(h.reaper.GetResourcePath() .. '/Scripts/reaper-control/render-engine.lua')
  local snapshot, work = engine.prepare(p, h, {
    target = target,
    render_state = render_state,
    with_render_statistics = with_render_statistics,
    render_statistics = render_statistics
  })
  return h.jobs.accept(p, snapshot, work)
end

-- Direct IPC callers also use the durable deferred path. Node's render_project
-- waits on this journal; there is no second synchronous render implementation.
M.render_project = M.render_start

M.get_render_statistics = function(p, h)
  local r = h.reaper
  local proj = target(r, p)
  return with_render_statistics(r, function()
    return render_statistics(r, proj, p.summary)
  end)
end

M.measure_render_loudness = function(p, h)
  local r = h.reaper
  local proj = target(r, p)
  local tracks = selected(r, proj)
  local a, b = r.GetSet_LoopTimeRange2(proj, false, false, 0, 0, false)
  local l1, l2 = r.GetSet_LoopTimeRange2(proj, false, true, 0, 0, false)
  local cursor = r.GetCursorPositionEx(proj)
  local before = render_state(r, proj)
  local dirty = r.IsProjectDirty(proj)
  assert(not (p.trackGuid and p.trackGuids), 'Use trackGuid or trackGuids, not both')

  local chosen, targets, seen = {}, {}, {}
  for _, guid in ipairs(p.trackGuids or (p.trackGuid and { p.trackGuid } or {})) do
    assert(not seen[guid], 'Duplicate loudness target')
    seen[guid] = true
    local tr, index = find_track(r, proj, guid)
    assert(index >= 0, 'Omit track targets to measure the master')
    local _, name = r.GetTrackName(tr)
    targets[#targets + 1] = { trackGuid = guid, index = index, name = name, ptr = tr }
  end

  table.sort(targets, function(x, y)
    return x.index < y.index
  end)
  for _, t in ipairs(targets) do
    chosen[#chosen + 1] = t.ptr
    t.ptr = nil
  end

  local action = #chosen > 0 and 42439 or 42441
  local ok, result = pcall(function()
    selection(r, proj, chosen)
    r.GetSet_LoopTimeRange2(proj, true, false, p.start, p.start + p.duration, false)
    return with_render_statistics(r, function()
      local valid, raw = r.GetSetProjectInfo_String(proj, 'RENDER_STATS', tostring(action), false)
      assert(valid and raw ~= '', 'Native dry-run returned no statistics')
      return {
        available = true,
        raw = raw,
        source = 'RENDER_STATS',
        freshlyRendered = true
      }
    end)
  end)

  selection(r, proj, tracks)
  r.GetSet_LoopTimeRange2(proj, true, false, a, b, false)
  r.GetSet_LoopTimeRange2(proj, true, true, l1, l2, false)
  r.SetEditCurPos2(proj, cursor, false, false)

  local after = render_state(r, proj)
  local restored = true
  local restoredSelection = selected(r, proj)
  restored = #restoredSelection == #tracks
  for i, t in ipairs(tracks) do
    restored = restored and restoredSelection[i] == t
  end
  for k, v in pairs(before.numbers) do
    if after.numbers[k] ~= v then
      r.GetSetProjectInfo(proj, k, v, true)
      restored = restored and r.GetSetProjectInfo(proj, k, 0, false) == v
    end
  end
  for k, v in pairs(before.strings) do
    if after.strings[k] ~= v then
      r.GetSetProjectInfo_String(proj, k, v, true)
      local valid, value = r.GetSetProjectInfo_String(proj, k, '', false)
      restored = restored and valid and value == v
    end
  end
  local ta, tb = r.GetSet_LoopTimeRange2(proj, false, false, 0, 0, false)
  local la, lb = r.GetSet_LoopTimeRange2(proj, false, true, 0, 0, false)
  restored = restored
    and ta == a
    and tb == b
    and la == l1
    and lb == l2
    and r.GetCursorPositionEx(proj) == cursor
  assert(restored, 'Measurement setup could not be restored')
  if not ok then error(result) end

  return {
    project = p.expectedProject,
    projectId = p.expectedProjectId,
    statistics = result,
    target = #chosen == 0 and 'master' or (#chosen == 1 and 'track' or 'tracks'),
    trackGuid = #targets == 1 and targets[1].trackGuid or nil,
    targets = targets,
    range = { start = p.start, duration = p.duration },
    method = 'native dry-run render; no audio output file',
    settingsRestored = restored,
    dirtyBefore = dirty,
    dirtyAfter = r.IsProjectDirty(proj),
    guiInputOperations = 0,
    progressWindow = 'REAPER may display native progress; no input required'
  }
end

M.insert_audio_file = function(p, h)
  local r = h.reaper
  local proj = target(r, p)
  absolute(p.path)
  assert(r.file_exists(p.path), 'Media file missing')
  local ext = p.path:match('%.([^%.]+)$') or ''
  assert(
    ext:lower() ~= 'mid' and ext:lower() ~= 'midi',
    'Use import_midi_file; native InsertMedia can open a MIDI import dialog'
  )
  assert(r.IsMediaExtension(ext, false), 'Unsupported media extension')

  local track, index = find_track(r, proj, p.trackGuid)
  assert(index >= 0, 'Cannot insert into master')

  local function positive(n)
    return type(n) == 'number' and n > 0 and n < math.huge
  end

  local function source_length(source)
    local length, isQN = r.GetMediaSourceLength(source)
    assert(positive(length), 'Media source has no finite positive length')
    if isQN then
      local start = r.TimeMap2_timeToQN(proj, p.position)
      length = r.TimeMap2_QNToTime(proj, start + length) - p.position
    end
    assert(positive(length), 'Media source has no finite positive duration')
    assert(r.GetMediaSourceType(source, ''):upper() ~= 'MIDI', 'Use import_midi_file for MIDI sources')
  end

  local probe = r.PCM_Source_CreateFromFileEx(p.path, true)
  assert(probe, 'Cannot open media source')
  local probed, probeError = pcall(source_length, probe)
  r.PCM_Source_Destroy(probe)
  if not probed then error(probeError) end

  local beforeItems, selectedItems = {}, {}
  for i = 0, r.CountMediaItems(proj) - 1 do
    local item = r.GetMediaItem(proj, i)
    beforeItems[item] = true
    selectedItems[item] = r.IsMediaItemSelected(item)
  end
  local cursor = r.GetCursorPositionEx(proj)
  local selectedTracks = selected(r, proj)

  r.Undo_BeginBlock2(proj)
  local ok, result = pcall(function()
    r.SetEditCurPos2(proj, p.position, false, false)
    local status = r.InsertMedia(p.path, 512 | (index << 16))
    assert(status > 0, 'InsertMedia failed')
    local added = {}
    for i = 0, r.CountMediaItems(proj) - 1 do
      local item = r.GetMediaItem(proj, i)
      if not beforeItems[item] then
        local _, guid = r.GetSetMediaItemInfo_String(item, 'GUID', '', false)
        local position = r.GetMediaItemInfo_Value(item, 'D_POSITION')
        local length = r.GetMediaItemInfo_Value(item, 'D_LENGTH')
        local take = r.GetActiveTake(item)
        local source = take and r.GetMediaItemTake_Source(take)
        assert(source, 'Inserted item has no source')
        source_length(source)
        assert(
          r.GetMediaItemTrack(item) == track and math.abs(position - p.position) < 1e-7 and positive(length),
          'Inserted item readback mismatch'
        )
        added[#added + 1] = {
          guid = guid,
          position = position,
          length = length,
          sourcePath = r.GetMediaSourceFileName(source, ''),
          sourceType = r.GetMediaSourceType(source, '')
        }
      end
    end
    assert(#added > 0, 'No new media items found')
    return { items = added }
  end)

  local removed = true
  if not ok then
    for i = r.CountMediaItems(proj) - 1, 0, -1 do
      local item = r.GetMediaItem(proj, i)
      if not beforeItems[item] then
        removed = r.DeleteTrackMediaItem(r.GetMediaItemTrack(item), item) and removed
      end
    end
  end

  for i = 0, r.CountMediaItems(proj) - 1 do
    local item = r.GetMediaItem(proj, i)
    r.SetMediaItemSelected(item, selectedItems[item] == true)
  end
  r.SetEditCurPos2(proj, cursor, false, false)
  selection(r, proj, selectedTracks)
  r.Undo_EndBlock2(proj, 'MCP: insert media', -1)

  local restored = r.GetCursorPositionEx(proj) == cursor
  local tracksNow = selected(r, proj)
  restored = restored and #tracksNow == #selectedTracks
  for i, t in ipairs(selectedTracks) do
    restored = restored and tracksNow[i] == t
  end
  for i = 0, r.CountMediaItems(proj) - 1 do
    local item = r.GetMediaItem(proj, i)
    restored = restored and r.IsMediaItemSelected(item) == (selectedItems[item] == true)
  end

  if not ok then
    error(
      tostring(result)
        .. (removed and '' or '; some new items could not be removed')
        .. (restored and '' or '; cursor or selection could not be restored')
    )
  end
  assert(restored, 'Cursor or selection could not be restored; inspect project')
  return result
end

M.save_track_template = function(p, h)
  local r = h.reaper
  local proj = target(r, p)
  absolute(p.path, '.rtracktemplate')
  local safe = safe_files(r)
  local before = safe.snapshot(r, proj)

  local tracks = {}
  for _, guid in ipairs(p.trackGuids) do
    local t, index = find_track(r, proj, guid)
    assert(index >= 0, 'Cannot template master')
    tracks[#tracks + 1] = t
  end

  local old = selected(r, proj)
  selection(r, proj, tracks)
  local ok, err = pcall(function()
    safe.with_native_save(r, function()
      safe.create(r, p.path, function(temporary)
        r.Main_SaveProjectEx(
          proj,
          temporary,
          1 | (p.includeMedia and 2 or 0) | (p.includeEnvelopes and 4 or 0)
        )
      end)
    end)
  end)
  selection(r, proj, old)
  safe.check(r, before, true)
  if not ok then error(err) end
  return { file = p.path, tracks = #tracks }
end

M.insert_track_template = function(p, h)
  local r = h.reaper
  local proj = target(r, p)
  absolute(p.path, '.rtracktemplate')
  assert(r.file_exists(p.path), 'Template missing')

  local before = {}
  for i = 0, r.CountTracks(proj) - 1 do
    before[r.GetTrackGUID(r.GetTrack(proj, i))] = true
  end

  r.Undo_BeginBlock2(proj)
  r.Main_openProject(p.path)
  local active = r.EnumProjects(-1, '')
  assert(active == proj, 'Template unexpectedly switched project')

  local added = {}
  for i = 0, r.CountTracks(proj) - 1 do
    local t = r.GetTrack(proj, i)
    local guid = r.GetTrackGUID(t)
    if not before[guid] then
      r.SetMediaTrackInfo_Value(t, 'I_HEIGHTOVERRIDE', 0)
      r.SetMediaTrackInfo_Value(t, 'B_HEIGHTLOCK', 0)
      added[#added + 1] = { guid = guid, index = i }
    end
  end

  r.set_config_var_string('vzoom3', '2', 0)
  r.TrackList_AdjustWindows(false)
  r.Undo_EndBlock2(proj, 'MCP: insert track template', -1)
  assert(#added > 0, 'No tracks inserted')
  return { tracks = added }
end

-- Only VST3 has a verified file-to-live product identity mapping here. Container
-- children use the same checks; other formats fail before changing the track.
local function chain_identity(line)
  local tag = line:match('^<([%w_]+)')
  if tag == 'CONTAINER' then
    return { tag = tag, children = {} }
  end
  assert(tag == 'VST', 'Unsupported FX-chain identity: ' .. tostring(tag))
  local name, binary, rest = line:match('^<VST%s+"([^"]+)"%s+"([^"]+)"%s+(.+)$')
  if not name then
    name, binary, rest = line:match('^<VST%s+"([^"]+)"%s+(%S+)%s+(.+)$')
  end
  assert(name and name:match('^VST3i?: '), 'Unsupported FX-chain identity; only VST3/VST3i is verified')
  local id = rest:match('^%S+%s+"[^"]*"%s+[%d%-]+{(%x+)}')
  assert(id and #id == 32, 'VST3 class ID unavailable in FX-chain file')
  return { tag = tag, name = name, binary = binary, classId = id:upper() }
end

local function chain_identities(body)
  local root = { children = {} }
  local stack = { root }
  local depth = 0
  local tags = {
    VST = true,
    JS = true,
    AU = true,
    CLAP = true,
    DX = true,
    VIDEO_EFFECT = true,
    CONTAINER = true,
    LV2 = true,
    REWIRE = true
  }

  for _, line in ipairs(body) do
    local s = line:match('^%s*(.-)%s*$')
    if s:sub(1, 1) == '<' then
      local parent = stack[#stack]
      local tag = s:match('^<([%w_]+)')
      if depth == parent.depth or (parent == root and depth == 0) then
        if tags[tag] then
          local entry = chain_identity(s)
          parent.children[#parent.children + 1] = entry
          if entry.children then
            entry.depth = depth + 1
            stack[#stack + 1] = entry
          end
        else
          assert(tag == 'PARMENV' or tag == 'PROGRAMENV', 'Unsupported FX-chain block: ' .. tostring(tag))
        end
      end
      depth = depth + 1
      assert(depth <= 64, 'FX-chain nesting exceeds limit')
    elseif s == '>' then
      depth = depth - 1
      assert(depth >= 0, 'Malformed FX chain')
      if stack[#stack] ~= root and depth < stack[#stack].depth then
        table.remove(stack)
      end
    end
  end

  assert(depth == 0 and #root.children > 0, 'Incomplete or empty FX chain')
  return root.children
end

local function verify_chain_fx(r, t, index, expected, out, seen)
  assert(not seen[index], 'Duplicate FX address')
  seen[index] = true
  local function config(key)
    local ok, value = r.TrackFX_GetNamedConfigParm(t, index, key)
    assert(ok and type(value) == 'string' and value ~= '', 'FX identity unavailable: ' .. key)
    return value
  end

  local liveType = config('fx_type')
  if expected.children then
    assert(liveType == 'Container', 'FX container type mismatch')
    assert(tonumber(config('container_count')) == #expected.children, 'FX container count mismatch')
    for i, child in ipairs(expected.children) do
      local address = tonumber(config('container_item.' .. (i - 1)))
      assert(address and address % 1 == 0, 'Container child address unavailable')
      verify_chain_fx(r, t, address, child, out, seen)
    end
  else
    assert(liveType:match('^VST3i?$'), 'FX type mismatch; expected VST3')
    -- REAPER's fx_ident is path<decimalID{32hex (the closing brace is absent).
    local ident = config('fx_ident')
    local binary, id = ident:match('^(.-)<[%d%-]+{(%x+)')
    assert(id and #id == 32 and id:upper() == expected.classId, 'VST3 class ID readback mismatch')
    local function basename(s)
      return s:gsub('\\', '/'):match('([^/]+)$'):lower()
    end
    assert(binary ~= '' and basename(binary) == basename(expected.binary), 'VST3 binary identity readback mismatch')
    local name = config('original_name')
    assert(name == expected.name, 'VST3 product name readback mismatch')
    local named, liveName = r.TrackFX_GetFXName(t, index, '')
    assert(
      named and type(liveName) == 'string' and liveName ~= '' and not liveName:lower():find('unknown fx', 1, true),
      'Live FX name unavailable or Unknown FX'
    )
    out[#out + 1] = {
      address = index,
      name = name,
      liveName = liveName,
      ident = ident,
      classId = id:upper()
    }
  end
end

M.fx_chain = function(p, h)
  local r = h.reaper
  local proj = target(r, p)
  local t = find_track(r, proj, p.trackGuid)
  absolute(p.path, '.rfxchain')

  local ok, original = r.GetTrackStateChunk(t, '', false)
  assert(ok, 'Cannot read track state')
  local lines = {}
  for line in (original .. '\n'):gmatch('(.-)\r?\n') do
    lines[#lines + 1] = line
  end

  local a, b = h.plan.find_block(lines, 'FXCHAIN')
  if p.action == 'save' then
    assert(a, 'No FX chain')
    local out = {}
    for i = a + 1, b - 1 do
      out[#out + 1] = lines[i]
    end
    write_new(r, p.path, table.concat(out, '\n') .. '\n')
    return { file = p.path, fxCount = r.TrackFX_GetCount(t) }
  end

  local content = read(p.path)
  assert(not content:match('<TRACK') and not content:match('<REAPER_PROJECT'), 'Expected an FX-chain file')
  local body = {}
  for line in (content .. '\n'):gmatch('(.-)\r?\n') do
    body[#body + 1] = line
  end
  local ca, cb = h.plan.find_block(body, 'FXCHAIN')
  if ca then
    local inner = {}
    for i = ca + 1, cb - 1 do
      inner[#inner + 1] = body[i]
    end
    body = inner
  end

  local expected = chain_identities(body)
  local count = #expected
  for i, line in ipairs(body) do
    body[i] = line:gsub('(FXID%s+){[%x%-]+}', function(prefix)
      return prefix .. r.genGuid()
    end)
  end

  local oldCount = r.TrackFX_GetCount(t)
  local merged = {}
  if a then
    for i = 1, a do
      merged[#merged + 1] = lines[i]
    end
    if p.append then
      for i = a + 1, b - 1 do
        merged[#merged + 1] = lines[i]
      end
    end
  else
    for i = 1, #lines do
      if i == #lines or (i == #lines - 1 and lines[i] == '>') then break end
      merged[#merged + 1] = lines[i]
    end
    merged[#merged + 1] = '<FXCHAIN'
  end

  for _, line in ipairs(body) do
    merged[#merged + 1] = line
  end
  merged[#merged + 1] = '>'
  if b then
    for i = b + 1, #lines do
      merged[#merged + 1] = lines[i]
    end
  else
    merged[#merged + 1] = '>'
  end

  r.Undo_BeginBlock2(proj)
  local actual
  local verified = {}
  local loaded, why = pcall(function()
    assert(r.SetTrackStateChunk(t, table.concat(merged, '\n'), false), 'Track state write failed')
    actual = r.TrackFX_GetCount(t)
    local offset = p.append and oldCount or 0
    assert(actual == offset + count, 'FX count readback mismatch')
    local seen = {}
    for i, entry in ipairs(expected) do
      verify_chain_fx(r, t, offset + i - 1, entry, verified, seen)
    end
  end)

  if not loaded then
    local restored, restoreError = pcall(function()
      assert(r.SetTrackStateChunk(t, original, false), 'Track state restore write failed')
      local valid, state = r.GetTrackStateChunk(t, '', false)
      assert(valid and state == original, 'Original track chunk readback differs')
      assert(r.TrackFX_GetCount(t) == oldCount, 'Original FX count readback differs')
    end)
    r.Undo_EndBlock2(proj, 'MCP: FX-chain load failed', -1)
    return nil, 'FX-chain readback failed: '
      .. tostring(why)
      .. (
        restored
          and '; original track chunk and FX count restored; plugin runtime/audio not verified'
          or '; restoration unconfirmed: ' .. tostring(restoreError)
      )
  end

  r.Undo_EndBlock2(proj, 'MCP: load FX chain', -1)
  return {
    file = p.path,
    fxCount = actual,
    previousCount = oldCount,
    verifiedFx = verified,
    verification = 'New VST3/VST3i class IDs, binary basenames and original product names match file; container structure checked; runtime/audio not verified'
  }
end

return M
