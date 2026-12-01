-- Headless source inspection and narrowly scoped audio edits through official APIs.

local M = {}

local function project(r, p, write)
  local proj, path = r.EnumProjects(-1, '')
  assert(path == p.expectedProject and tostring(proj) == p.expectedProjectId, 'Project changed')
  assert(r.GetAllProjectPlayStates(0) == 0, 'Stop all transports first')
  if p.expectedStateChangeCount ~= nil then
    assert(r.GetProjectStateChangeCount(proj) == p.expectedStateChangeCount, 'Project changed since inspection')
  end
  if write then
    assert(p.expectedStateChangeCount ~= nil, 'Expected state counter required')
  end
  return proj, path
end

local function take(r, proj, guid)
  local t = r.GetMediaItemTakeByGUID(proj, guid)
  assert(t and not r.TakeIsMIDI(t), 'Expected existing audio take')
  return t, r.GetMediaItemTake_Item(t)
end

local function snapshot(r, t, item)
  local src = r.GetMediaItemTake_Source(t)
  local _, guid = r.GetSetMediaItemInfo_String(item, 'GUID', '', false)
  local duration, isQN = r.GetMediaSourceLength(src)
  local rate = r.GetMediaSourceSampleRate(src)
  local path = r.GetMediaSourceFileName(src, '')
  local kind = r.GetMediaSourceType(src, '')

  -- Inactive/offline item sources can report zero metadata although the accessor reads them.
  -- A temporary independent file source obtains real metadata without bringing project media online.
  if (duration <= 0 or rate <= 0) and path ~= '' and not r.GetMediaSourceParent(src) then
    local probe = r.PCM_Source_CreateFromFileEx(path, true)
    if probe then
      duration, isQN = r.GetMediaSourceLength(probe)
      rate = r.GetMediaSourceSampleRate(probe)
      r.PCM_Source_Destroy(probe)
    end
  end

  local ok, itemChunk = r.GetItemStateChunk(item, '', false)
  assert(ok, 'Cannot inspect source edits')
  local hasSampleEdits = itemChunk:match('[\r\n]%s*SAMPLEEDITS%s') ~= nil
  return {
    spectralEdits = r.GetMediaItemTakeInfo_Value(t, 'IP_SPECEDIT:CNT'),
    sampleEdits = hasSampleEdits,
    itemGuid = guid,
    position = r.GetMediaItemInfo_Value(item, 'D_POSITION'),
    length = r.GetMediaItemInfo_Value(item, 'D_LENGTH'),
    offset = r.GetMediaItemTakeInfo_Value(t, 'D_STARTOFFS'),
    rate = r.GetMediaItemTakeInfo_Value(t, 'D_PLAYRATE'),
    pitch = r.GetMediaItemTakeInfo_Value(t, 'D_PITCH'),
    volume = r.GetMediaItemTakeInfo_Value(t, 'D_VOL'),
    itemVolume = r.GetMediaItemInfo_Value(item, 'D_VOL'),
    channelMode = r.GetMediaItemTakeInfo_Value(t, 'I_CHANMODE'),
    sourceType = kind,
    sourcePath = path,
    sourceLength = duration,
    sourceLengthIsQN = isQN,
    sampleRate = rate,
    channels = r.GetMediaSourceNumChannels(src),
    loop = r.GetMediaItemInfo_Value(item, 'B_LOOPSRC') ~= 0,
    takeFX = r.TakeFX_GetCount(t),
    takeEnvelopes = r.CountTakeEnvelopes(t),
    stretchMarkers = r.GetTakeNumStretchMarkers(t)
  }
end

local function plain(r, t, item)
  local s = snapshot(r, t, item)
  assert(
    r.GetActiveTake(item) == t and r.GetMediaItemInfo_Value(item, 'B_ALLTAKESPLAY') == 0,
    'Requires single active audio take'
  )
  assert(
    s.rate == 1 and s.pitch == 0 and s.stretchMarkers == 0,
    'Render time/pitch-stretched material first; unsupported accessor timing is not approximated'
  )
  return s
end

M.source_properties = function(p, h)
  local r = h.reaper
  local proj = project(r, p, false)
  local out = {}
  for _, guid in ipairs(p.takeGuids) do
    local t = assert(r.GetMediaItemTakeByGUID(proj, guid), 'Take GUID missing')
    local item = r.GetMediaItemTake_Item(t)
    local s = snapshot(r, t, item)
    s.takeGuid = guid
    local source = r.GetMediaItemTake_Source(t)
    s.parents = {}
    local ok, offset, length, reverse = r.PCM_Source_GetSectionInfo(source)
    s.section = ok and { offset = offset, length = length, reverse = reverse } or nil

    local _, keys = r.GetMediaFileMetadata(source, '')
    s.metadata = {}
    local n = 0
    for key in keys:gmatch('[^\r\n]+') do
      n = n + 1
      if n > 256 then
        s.metadataTruncated = true
        break
      end
      local size, value = r.GetMediaFileMetadata(source, key)
      s.metadata[#s.metadata + 1] = {
        key = key,
        size = size,
        value = value:sub(1, 16384),
        truncated = #value > 16384
      }
    end

    for i = 1, 16 do
      source = r.GetMediaSourceParent(source)
      if not source then break end
      s.parents[#s.parents + 1] = {
        type = r.GetMediaSourceType(source, ''),
        path = r.GetMediaSourceFileName(source, '')
      }
    end

    out[#out + 1] = s
  end
  return { sources = out, stateChangeCount = r.GetProjectStateChangeCount(proj) }
end

M.sample_edits = function(p, h)
  local r = h.reaper
  local proj = project(r, p, true)
  local t, it = take(r, proj, p.takeGuid)
  local s = plain(r, t, it)
  assert(
    s.sourceType == 'WAVE'
      and s.sampleRate > 0
      and s.channels <= 2
      and s.takeFX == 0
      and s.takeEnvelopes == 0
      and s.channelMode == 0,
    'Native sample edit currently verified only for plain mono/stereo WAV without take FX/envelopes'
  )
  assert(not s.loop or s.offset + s.length <= s.sourceLength, 'Source wrapping is unsupported')

  local actions = {
    zero = 43797,
    linear = 43798,
    curve = 43800,
    delete_range = 43796,
    delete_all = 43804
  }
  local action = assert(actions[p.action], 'Unsupported sample edit')
  if p.action ~= 'delete_all' then
    assert(
      p.start and p.duration and p.start >= s.position and p.start + p.duration <= s.position + s.length,
      'Range outside item'
    )
    local n = p.duration * s.sampleRate
    assert(n >= 8 and n <= 16000, 'Native sample edits need 8..16000 samples, avoiding native warning dialogs')
  end
  if p.dryRun then
    return { dryRun = true, allChannels = true, actionId = action, sourceUnchanged = true }
  end

  local selected = {}
  for i = 0, r.CountSelectedMediaItems(proj) - 1 do
    selected[#selected + 1] = r.GetSelectedMediaItem(proj, i)
  end
  local a, b = r.GetSet_LoopTimeRange2(proj, false, false, 0, 0, false)
  local v1, v2 = r.GetSet_ArrangeView2(proj, false, 0, 0, 0, 0)
  local okBefore, before = r.GetItemStateChunk(it, '', false)
  assert(okBefore, 'Cannot inspect item')
  local label = 'MCP: native sample edit ' .. r.time_precise()

  r.Undo_BeginBlock2(proj)
  local ok, result = pcall(function()
    r.SelectAllMediaItems(proj, false)
    r.SetMediaItemSelected(it, true)
    if p.action ~= 'delete_all' then
      r.GetSet_LoopTimeRange2(proj, true, false, p.start, p.start + p.duration, false)
      r.GetSet_ArrangeView2(proj, true, 0, 0, p.start - .001, p.start + p.duration + .001)
    end
    r.Main_OnCommandEx(action, 0, proj)
    local success, after = r.GetItemStateChunk(it, '', false)
    assert(success, 'Cannot read sample edit result')
    if p.action ~= 'delete_all' and p.action ~= 'delete_range' then
      assert(after ~= before and after:match('[\r\n]%s*SAMPLEEDITS%s'), 'No native sample edit was stored')
    end
    assert(r.GetMediaSourceFileName(r.GetMediaItemTake_Source(t), '') == s.sourcePath, 'Source file reference changed')
    return {
      changed = after ~= before,
      allChannels = true,
      actionId = action,
      nativeSampleEditsStored = after:match('[\r\n]%s*SAMPLEEDITS%s') ~= nil,
      originalFilePreserved = true,
      guiInputOperations = 0
    }
  end)

  r.GetSet_LoopTimeRange2(proj, true, false, a, b, false)
  r.GetSet_ArrangeView2(proj, true, 0, 0, v1, v2)
  r.SelectAllMediaItems(proj, false)
  for _, item in ipairs(selected) do
    if r.ValidatePtr2(proj, item, 'MediaItem*') then
      r.SetMediaItemSelected(item, true)
    end
  end
  r.Undo_EndBlock2(proj, label, -1)
  if not ok then
    if r.Undo_CanUndo2(proj) == label then
      r.Undo_DoUndo2(proj)
    end
    error(result)
  end

  result.stateChangeCount = r.GetProjectStateChangeCount(proj)
  return result
end

M.audio_read = function(p, h)
  local r = h.reaper
  local proj = project(r, p, false)
  local t, item = take(r, proj, p.takeGuid)
  local s = plain(r, t, item)
  assert(type(p.token) == 'string' and p.token:match('^[%x%-]+$'), 'Invalid analysis token')
  local channels = s.channels
  assert(channels >= 1 and channels <= 16, 'Unsupported source channel count')
  local rate = p.sampleRate
  assert(rate >= 8000 and rate <= 192000 and rate % 1 == 0, 'Invalid sample rate')
  local frames = math.floor(p.duration * rate + .5)
  assert(frames > 0 and frames * channels <= 4000000, 'Analysis window too large')
  local start = p.start
  assert(
    start >= s.position - .000001 and start + p.duration <= s.position + s.length + .000001,
    'Analysis must be inside item bounds'
  )

  local accessor = assert(r.CreateTakeAudioAccessor(t), 'Audio accessor unavailable')
  local path = r.GetResourcePath() .. '/Scripts/reaper-api-bridge/ipc/audio-' .. p.token .. '.f32'
  local ok, result = pcall(function()
    local a, b = r.GetAudioAccessorStartTime(accessor), r.GetAudioAccessorEndTime(accessor)
    local localStart = start - s.position
    assert(
      localStart >= a - .000001 and localStart + p.duration <= b + .000001,
      'Requested interval outside take-relative accessor bounds'
    )
    local f = assert(io.open(path, 'wb'))
    local count = 0
    local readok, err = pcall(function()
      while count < frames do
        local n = math.min(4096, frames - count)
        local buffer = r.new_array(n * channels)
        local status = r.GetAudioAccessorSamples(accessor, rate, channels, localStart + count / rate, n, buffer)
        assert(status >= 0, 'Audio accessor read error')
        local values = buffer.table()
        local parts = {}
        for i = 1, n * channels do
          local v = values[i] or 0
          assert(v == v and math.abs(v) < math.huge, 'Nonfinite source samples')
          parts[i] = string.pack('<f', v)
        end
        f:write(table.concat(parts))
        count = count + n
      end
    end)
    f:close()
    if not readok then error(err) end
    assert(not r.AudioAccessorStateChanged(accessor), 'Audio changed during analysis')
    return {
      file = path,
      frames = frames,
      channels = channels,
      sampleRate = rate,
      start = start,
      accessorStart = a,
      accessorEnd = b,
      accessorReadStart = localStart,
      snapshot = s,
      takeGuid = p.takeGuid,
      stateChangeCount = r.GetProjectStateChangeCount(proj),
      scope = 'take-relative accessor mapped to project time, immediately pre-FX; not final mix'
    }
  end)

  r.DestroyAudioAccessor(accessor)
  if not ok then
    os.remove(path)
    error(result)
  end
  return result
end

M.source_waveform = function(p, h)
  local r = h.reaper
  local proj = project(r, p, false)
  local t, it = take(r, proj, p.takeGuid)
  local s = snapshot(r, t, it)
  assert(
    p.start >= s.position and p.start + p.duration <= s.position + s.length + .000001,
    'Waveform range outside item'
  )
  local channels = s.channels
  assert(channels >= 1 and channels <= 16, 'Unsupported channel count')

  local buffer = r.new_array(p.bins * channels * 2)
  local result = r.GetMediaItemTake_Peaks(t, p.bins / p.duration, p.start, channels, p.bins, 0, buffer)
  local count = result & 0xfffff
  local values = buffer.table()
  local data = {}
  for ch = 0, channels - 1 do
    local row = { channel = ch, min = {}, max = {} }
    for i = 0, count - 1 do
      row.max[#row.max + 1] = values[i * channels + ch + 1]
      row.min[#row.min + 1] = values[p.bins * channels + i * channels + ch + 1]
    end
    data[#data + 1] = row
  end

  return {
    status = count == p.bins and 'complete' or count > 0 and 'partial' or 'peaks_unavailable',
    bins = count,
    requestedBins = p.bins,
    outputMode = (result >> 20) & 15,
    start = p.start,
    duration = p.duration,
    channels = data,
    stateChangeCount = r.GetProjectStateChangeCount(proj),
    scope = 'native take peak overview; not final mix/true-peak measurement'
  }
end

M.tempo_match_source = function(p, h)
  local r = h.reaper
  local proj = project(r, p, false)
  local t, it = take(r, proj, p.takeGuid)
  local src = r.GetMediaItemTake_Source(t)
  local ok, rate, length = r.GetTempoMatchPlayRate(src, p.sourceScale, p.position, p.multiplier)
  return {
    available = ok,
    rate = ok and rate or nil,
    targetLength = ok and length or nil,
    position = p.position,
    sourceScale = p.sourceScale,
    multiplier = p.multiplier,
    applied = false
  }
end

M.take_source = function(p, h)
  local r = h.reaper
  local proj = project(r, p, true)
  local t = assert(r.GetMediaItemTakeByGUID(proj, p.takeGuid), 'Take GUID missing')
  local it = r.GetMediaItemTake_Item(t)
  local active = assert(r.GetActiveTake(it), 'Item has no active take')
  local _, activeGuid = r.GetSetMediaItemTakeInfo_String(active, 'GUID', '', false)
  local allTakesPlay = r.GetMediaItemInfo_Value(it, 'B_ALLTAKESPLAY') ~= 0
  local audioEdit = p.action == 'replace' or (p.action == 'add' and (p.activate ~= false or allTakesPlay))

  if not p.dryRun then
    assert(
      p.expectedActiveTakeGuid == activeGuid and p.expectedAllTakesPlay == allTakesPlay,
      'Take playback state changed since preview'
    )
  end
  assert(type(p.path) == 'string' and r.file_exists(p.path), 'Source file missing')
  assert(
    not p.path:lower():match('%.rpp$') and not p.path:lower():match('%.midi?$'),
    'Use subproject/import_midi_file for these sources'
  )

  local source = assert(r.PCM_Source_CreateFromFile(p.path), 'Cannot open source')
  local duration, isQN = r.GetMediaSourceLength(source)
  local offset = p.action == 'replace' and r.GetMediaItemTakeInfo_Value(t, 'D_STARTOFFS') or 0
  local rate = p.action == 'replace' and r.GetMediaItemTakeInfo_Value(t, 'D_PLAYRATE') or 1
  if isQN or duration <= 0 or offset + r.GetMediaItemInfo_Value(it, 'D_LENGTH') * rate > duration + .000001 then
    r.PCM_Source_Destroy(source)
    error('New source does not cover the item at the retained offset/rate; no implicit looping or trim')
  end

  if p.dryRun then
    r.PCM_Source_Destroy(source)
    return {
      dryRun = true,
      sourceLength = duration,
      offset = offset,
      rate = rate,
      audioEdit = audioEdit,
      allTakesPlay = allTakesPlay,
      activeTakeGuid = activeGuid,
      stateChangeCount = r.GetProjectStateChangeCount(proj)
    }
  end

  local label = 'MCP: ' .. p.action .. ' take source ' .. r.time_precise()
  r.Undo_BeginBlock2(proj)
  local oldSource
  local ok, result = pcall(function()
    local target = t
    if p.action == 'add' then
      target = assert(r.AddTakeToMediaItem(it), 'Cannot add take')
    end
    oldSource = r.GetMediaItemTake_Source(target)
    assert(r.SetMediaItemTake_Source(target, source), 'Source assignment rejected')
    source = nil
    if oldSource then
      r.PCM_Source_Destroy(oldSource)
      oldSource = nil
    end

    local actual = r.GetMediaItemTake_Source(target)
    assert(
      r.GetMediaSourceFileName(actual, ''):gsub('\\', '/'):lower() == p.path:gsub('\\', '/'):lower(),
      'Source path readback differs'
    )
    if p.action == 'add' then
      r.GetSetMediaItemTakeInfo_String(target, 'P_NAME', p.name or p.path:match('[^/\\]+$'), true)
      r.SetActiveTake(p.activate ~= false and target or active)
    end
    local expectedActive = p.action == 'add' and p.activate ~= false and target or active
    assert(r.GetActiveTake(it) == expectedActive, 'Active take readback differs')
    local _, guid = r.GetSetMediaItemTakeInfo_String(target, 'GUID', '', false)
    local _, afterActiveGuid = r.GetSetMediaItemTakeInfo_String(expectedActive, 'GUID', '', false)
    return {
      takeGuid = guid,
      path = p.path,
      action = p.action,
      previousTakeGuid = p.takeGuid,
      previousTakeRetained = p.action == 'add',
      activeTakeGuid = afterActiveGuid,
      allTakesPlay = allTakesPlay,
      audioEdit = audioEdit,
      sourceFileUnchanged = true
    }
  end)

  if source then
    r.PCM_Source_Destroy(source)
  end
  r.UpdateArrange()
  r.Undo_EndBlock2(proj, label, -1)

  if not ok then
    if r.Undo_CanUndo2(proj) == label then
      r.Undo_DoUndo2(proj)
    end
    local restored = false
    local actualGuid = '<unavailable>'
    local original = r.GetMediaItemTakeByGUID(proj, activeGuid)
    if original then
      local originalItem = r.GetMediaItemTake_Item(original)
      if r.GetActiveTake(originalItem) ~= original then
        r.SetActiveTake(original)
      end
      local actual = r.GetActiveTake(originalItem)
      restored = actual == original
      if actual then
        local _, g = r.GetSetMediaItemTakeInfo_String(actual, 'GUID', '', false)
        actualGuid = g
      end
    end
    error(tostring(result) .. '; activeTakeRestored=' .. tostring(restored) .. '; activeTakeGuid=' .. actualGuid)
  end

  if oldSource then
    r.PCM_Source_Destroy(oldSource)
  end
  result.stateChangeCount = r.GetProjectStateChangeCount(proj)
  return result
end

M.align_apply = function(p, h)
  local r = h.reaper
  local proj = project(r, p, true)
  local edits = {}
  local seen = {}
  for _, change in ipairs(p.changes) do
    local t, item = take(r, proj, change.takeGuid)
    local s = plain(r, t, item)
    assert(not seen[item], 'Duplicate alignment item')
    seen[item] = true
    for k, v in pairs(change.before) do
      assert(s[k] == v, 'Source changed: ' .. k)
    end
    assert(math.abs(change.shiftSeconds) <= 1 and change.shiftSeconds == change.shiftSeconds, 'Invalid shift')
    local pos = s.position + change.shiftSeconds
    local offset = s.offset - change.shiftSeconds
    if p.mode == 'position' then
      assert(pos >= 0, 'Alignment would move before project start')
    else
      assert(offset >= 0 and offset + s.length <= s.sourceLength + .000001, 'Content shift outside source bounds')
    end
    edits[#edits + 1] = {
      t = t,
      item = item,
      before = s,
      position = pos,
      offset = offset,
      invert = change.invertPolarity,
      guid = change.takeGuid
    }
  end

  local label = 'MCP: phase/time alignment ' .. r.time_precise()
  r.Undo_BeginBlock2(proj)
  local ok, err = pcall(function()
    for _, e in ipairs(edits) do
      if p.mode == 'position' then
        assert(r.SetMediaItemInfo_Value(e.item, 'D_POSITION', e.position))
        assert(math.abs(r.GetMediaItemInfo_Value(e.item, 'D_POSITION') - e.position) < 1e-9)
      else
        assert(r.SetMediaItemTakeInfo_Value(e.t, 'D_STARTOFFS', e.offset))
        assert(math.abs(r.GetMediaItemTakeInfo_Value(e.t, 'D_STARTOFFS') - e.offset) < 1e-9)
      end
      if e.invert then
        assert(r.SetMediaItemTakeInfo_Value(e.t, 'D_VOL', -e.before.volume))
        assert(r.GetMediaItemTakeInfo_Value(e.t, 'D_VOL') == -e.before.volume)
      end
    end
  end)

  r.UpdateArrange()
  r.Undo_EndBlock2(proj, label, -1)
  if not ok then
    if r.Undo_CanUndo2(proj) == label then
      r.Undo_DoUndo2(proj)
    end
    error(err)
  end

  local after = {}
  for _, e in ipairs(edits) do
    after[#after + 1] = { takeGuid = e.guid, state = snapshot(r, e.t, e.item) }
  end
  return {
    applied = true,
    items = after,
    stateChangeCount = r.GetProjectStateChangeCount(proj),
    guiInputOperations = 0
  }
end

M.split_apply = function(p, h)
  local r = h.reaper
  local proj = project(r, p, true)
  local t, item = take(r, proj, p.takeGuid)
  local s = plain(r, t, item)
  for k, v in pairs(p.before) do
    assert(s[k] == v, 'Source changed: ' .. k)
  end
  assert(#p.times > 0 and #p.times <= 2000, 'No split points or too many')
  local previous = s.position
  for _, time in ipairs(p.times) do
    assert(time > previous + .000001 and time < s.position + s.length - .000001, 'Invalid/unsorted split point')
    previous = time
  end

  local label = 'MCP: dynamic split ' .. r.time_precise()
  r.Undo_BeginBlock2(proj)
  local pieces = { item }
  local ok, err = pcall(function()
    for _, time in ipairs(p.times) do
      local right = assert(r.SplitMediaItem(pieces[#pieces], time), 'Split failed')
      pieces[#pieces + 1] = right
    end
  end)

  r.UpdateArrange()
  r.Undo_EndBlock2(proj, label, -1)
  if not ok then
    if r.Undo_CanUndo2(proj) == label then
      r.Undo_DoUndo2(proj)
    end
    error(err)
  end

  local out = {}
  for _, it in ipairs(pieces) do
    local _, guid = r.GetSetMediaItemInfo_String(it, 'GUID', '', false)
    out[#out + 1] = {
      guid = guid,
      position = r.GetMediaItemInfo_Value(it, 'D_POSITION'),
      length = r.GetMediaItemInfo_Value(it, 'D_LENGTH')
    }
  end
  return {
    items = out,
    stateChangeCount = r.GetProjectStateChangeCount(proj),
    guiInputOperations = 0,
    removedAudio = false
  }
end

M.export_midi_data = function(p, h)
  local r = h.reaper
  local proj = project(r, p, false)
  local state = r.GetProjectStateChangeCount(proj)
  local num, den, bpm = r.TimeMap_GetTimeSigAtTime(proj, 0)
  local tempo = { { qn = 0, bpm = bpm, numerator = num, denominator = den } }
  local tracks = {}
  local requested = {}
  for _, g in ipairs(p.trackGuids or {}) do
    requested[g] = true
  end
  local found = {}
  local total = 0

  for i = 0, r.CountTempoTimeSigMarkers(proj) - 1 do
    local ok, time, _, _, b, n, d, linear = r.GetTempoTimeSigMarker(proj, i)
    assert(ok and not linear, 'Gradual tempo export needs explicit approximation; no silent tempo loss')
    tempo[#tempo + 1] = {
      qn = r.TimeMap2_timeToQN(proj, time),
      bpm = b,
      numerator = n,
      denominator = d
    }
  end

  for i = 0, r.CountTracks(proj) - 1 do
    local tr = r.GetTrack(proj, i)
    local guid = r.GetTrackGUID(tr)
    if #p.trackGuids == 0 or requested[guid] then
      found[guid] = true
      local _, name = r.GetTrackName(tr)
      local row = { guid = guid, name = name, events = {} }
      for k = 0, r.CountTrackMediaItems(tr) - 1 do
        local item = r.GetTrackMediaItem(tr, k)
        local t = r.GetActiveTake(item)
        if t and r.TakeIsMIDI(t) and (p.includeMuted or r.GetMediaItemInfo_Value(item, 'B_MUTE') == 0) then
          assert(r.GetMediaItemInfo_Value(item, 'B_ALLTAKESPLAY') == 0, 'All-takes-play export is not implicit')
          assert(r.GetMediaItemTakeInfo_Value(t, 'D_PLAYRATE') == 1, 'Render MIDI playback rate to events before export')
          local a = r.TimeMap2_timeToQN(proj, r.GetMediaItemInfo_Value(item, 'D_POSITION'))
          local b = r.TimeMap2_timeToQN(
            proj,
            r.GetMediaItemInfo_Value(item, 'D_POSITION') + r.GetMediaItemInfo_Value(item, 'D_LENGTH')
          )
          local period, isQN = r.GetMediaSourceLength(r.GetMediaItemTake_Source(t))
          local loop = r.GetMediaItemInfo_Value(item, 'B_LOOPSRC') ~= 0
          assert(not loop or (isQN and period > 0), 'MIDI loop length unavailable')
          local _, notes = r.MIDI_CountEvts(t)

          -- Raw events preserve note-off velocity, CC, program changes, pitch bend, text and SysEx.
          -- Refuse clipping through a note rather than silently export a hanging/missing note.
          for n = 0, notes - 1 do
            local ok, _, muted, s, e = r.MIDI_GetNote(t, n)
            if ok and (p.includeMuted or not muted) then
              local qs, qe = r.MIDI_GetProjQNFromPPQPos(t, s), r.MIDI_GetProjQNFromPPQPos(t, e)
              local lo, hi = 0, 0
              if loop then
                lo = math.floor((a - qe) / period)
                hi = math.ceil((b - qs) / period)
              end
              for cycle = lo, hi do
                local start, finish = qs + cycle * period, qe + cycle * period
                if finish > a + 1e-9 and start < b - 1e-9 then
                  assert(
                    start >= a - 1e-9 and finish <= b + 1e-9,
                    'Item boundary clips a MIDI note; trim/glue MIDI before lossless export'
                  )
                end
              end
            end
          end

          for ev = 0, 200000 do
            local ok, _, muted, ppq, msg = r.MIDI_GetEvt(t, ev)
            if not ok then break end
            assert(ev < 200000, 'MIDI source event limit exceeded')
            if #msg > 0 and (p.includeMuted or not muted) then
              local q = r.MIDI_GetProjQNFromPPQPos(t, ppq)
              local lo, hi = 0, 0
              if loop then
                lo = math.ceil((a - q - 1e-9) / period)
                hi = math.floor((b - q + 1e-9) / period)
              end
              local status = msg:byte(1)
              local noteOff = status & 240 == 128 or (status & 240 == 144 and msg:byte(3) == 0)
              for cycle = lo, hi do
                local qn = q + cycle * period
                if qn >= a - 1e-9 and (qn < b - 1e-9 or (noteOff and qn <= b + 1e-9)) then
                  local bytes = {}
                  for j = 1, #msg do
                    bytes[j] = msg:byte(j)
                  end
                  row.events[#row.events + 1] = { qn = math.max(0, qn), bytes = bytes }
                  total = total + 1
                  assert(total <= 200000, 'MIDI export event limit exceeded')
                end
              end
            end
          end
        end
      end
      if #row.events > 0 then
        tracks[#tracks + 1] = row
      end
    end
  end

  for g in pairs(requested) do
    assert(found[g], 'Requested track GUID missing')
  end
  assert(#tracks > 0, 'No MIDI events in requested tracks')
  assert(state == r.GetProjectStateChangeCount(proj), 'Project changed during export')
  return {
    tempo = tempo,
    tracks = tracks,
    stateChangeCount = state,
    scope = 'active MIDI takes before track/take FX; project QN, lossless supported item boundaries'
  }
end

M.subproject = function(p, h)
  local r = h.reaper
  local proj, parent = project(r, p, p.action == 'create')
  if p.action == 'list' then
    local items = {}
    for i = 0, r.CountMediaItems(proj) - 1 do
      local item = r.GetMediaItem(proj, i)
      for j = 0, r.CountTakes(item) - 1 do
        local t = r.GetTake(item, j)
        local src = r.GetMediaItemTake_Source(t)
        local file = r.GetMediaSourceFileName(src, '')
        if file:lower():match('%.rpp$') then
          local _, guid = r.GetSetMediaItemTakeInfo_String(t, 'GUID', '', false)
          items[#items + 1] = {
            takeGuid = guid,
            path = file,
            sourceType = r.GetMediaSourceType(src, ''),
            loadedProject = r.GetSubProjectFromSource(src) ~= nil
          }
        end
      end
    end
    return { subprojects = items }
  end

  assert(
    type(p.path) == 'string'
      and p.path:match('^[A-Za-z]:[/\\]')
      and p.path:lower():match('%.rpp$')
      and not p.path:find('[\r\n%z]'),
    'New absolute .rpp path required'
  )
  assert(not r.file_exists(p.path), 'Subproject destination exists')

  local tr
  for i = 0, r.CountTracks(proj) - 1 do
    local t = r.GetTrack(proj, i)
    if r.GetTrackGUID(t) == p.trackGuid then
      tr = t
      break
    end
  end
  assert(tr, 'Target track missing')

  local f = assert(io.open(p.path, 'wb'), 'Destination directory unavailable')
  f:write(
    '<REAPER_PROJECT 0.1 '
      .. r.GetAppVersion():match('^[%d%.]+')
      .. ' 1\nTEMPO '
      .. (r.GetProjectTimeSignature2(proj))
      .. '\nMARKER 0 0 "=START"\nMARKER 1 '
      .. p.length
      .. ' "=END"\n>\n'
  )
  f:close()

  local src = r.PCM_Source_CreateFromFileEx(p.path, true)
  assert(src, 'Subproject file created, but REAPER could not create its source: ' .. p.path)
  local kind = r.GetMediaSourceType(src, '')
  local file = r.GetMediaSourceFileName(src, '')
  if file:gsub('\\', '/'):lower() ~= p.path:gsub('\\', '/'):lower() then
    r.PCM_Source_Destroy(src)
    error('Subproject source identity differs; new file retained')
  end
  if r.EnumProjects(-1, '') ~= proj then
    r.PCM_Source_Destroy(src)
    error('Active project changed during subproject creation; inspect before retrying')
  end

  local label = 'MCP: create native subproject ' .. r.time_precise()
  r.Undo_BeginBlock2(proj)
  local ok, result = pcall(function()
    local item = assert(r.AddMediaItemToTrack(tr))
    local t = assert(r.AddTakeToMediaItem(item))
    assert(r.SetMediaItemTake_Source(t, src))
    src = nil
    r.SetMediaItemInfo_Value(item, 'D_POSITION', p.position)
    r.SetMediaItemInfo_Value(item, 'D_LENGTH', p.length)
    r.SetMediaItemInfo_Value(item, 'B_LOOPSRC', 0)
    local _, guid = r.GetSetMediaItemTakeInfo_String(t, 'GUID', '', false)
    local source = r.GetMediaItemTake_Source(t)
    assert(
      r.GetMediaSourceFileName(source, ''):gsub('\\', '/'):lower() == p.path:gsub('\\', '/'):lower(),
      'Inserted source readback differs'
    )
    return {
      path = p.path,
      takeGuid = guid,
      sourceType = kind,
      position = p.position,
      length = p.length,
      empty = true
    }
  end)

  if src then
    r.PCM_Source_Destroy(src)
  end
  r.UpdateArrange()
  r.Undo_EndBlock2(proj, label, -1)
  if not ok then
    if r.Undo_CanUndo2(proj) == label then
      r.Undo_DoUndo2(proj)
    end
    error(result)
  end

  result.guiInputOperations = 0
  return result
end

M.import_midi_data = function(p, h)
  local r = h.reaper
  local proj = project(r, p, true)
  local tr
  for i = 0, r.CountTracks(proj) - 1 do
    local t = r.GetTrack(proj, i)
    if r.GetTrackGUID(t) == p.trackGuid then
      tr = t
      break
    end
  end
  assert(tr, 'Track GUID missing')
  assert(#p.events > 0 and #p.events <= 200000 and p.position >= 0, 'Invalid MIDI import')

  local startQN = r.TimeMap2_timeToQN(proj, p.position)
  local finish = r.TimeMap2_QNToTime(proj, startQN + math.max(p.lengthQN, 1 / 960))
  local label = 'MCP: direct MIDI import ' .. r.time_precise()

  r.Undo_BeginBlock2(proj)
  local ok, result = pcall(function()
    local item = assert(r.CreateNewMIDIItemInProj(tr, p.position, finish, false))
    local t = assert(r.GetActiveTake(item))
    r.SetMediaItemInfo_Value(item, 'B_LOOPSRC', 0)

    -- Write note-on and note-off together: inserting them separately can create one-tick notes.
    local events = {}
    for i, e in ipairs(p.events) do
      local parts = {}
      for j, v in ipairs(e.bytes) do
        assert(v >= 0 and v <= 255 and v % 1 == 0)
        parts[j] = string.char(v)
      end
      local ppq = math.floor(r.MIDI_GetPPQPosFromProjQN(t, startQN + e.qn) + 0.5)
      assert(ppq >= 0, 'MIDI event before item start')
      events[#events + 1] = { ppq = ppq, order = i, msg = table.concat(parts) }
    end

    table.sort(events, function(a, b)
      return a.ppq < b.ppq or (a.ppq == b.ppq and a.order < b.order)
    end)

    local raw, previous = {}, 0
    local function append(ppq, msg)
      local delta = ppq - previous
      assert(delta >= 0, 'MIDI events out of order')
      while delta > 0x7fffffff do
        raw[#raw + 1] = string.pack('<i4Bs4', 0x7fffffff, 0, '')
        delta = delta - 0x7fffffff
      end
      raw[#raw + 1] = string.pack('<i4Bs4', delta, 0, msg)
      previous = ppq
    end

    for _, e in ipairs(events) do
      append(e.ppq, e.msg)
    end
    local endPPQ = math.floor(r.MIDI_GetPPQPosFromProjQN(t, startQN + math.max(p.lengthQN, 1 / 960)) + 0.5)
    append(math.max(previous, endPPQ), '')
    assert(r.MIDI_SetAllEvts(t, table.concat(raw)), 'MIDI events rejected')
    r.MIDI_Sort(t)

    local _, guid = r.GetSetMediaItemInfo_String(item, 'GUID', '', false)
    local _, takeGuid = r.GetSetMediaItemTakeInfo_String(t, 'GUID', '', false)
    r.GetSetMediaItemTakeInfo_String(t, 'P_NAME', p.path:match('[^/\\]+$'), true)
    return {
      itemGuid = guid,
      takeGuid = takeGuid,
      position = p.position,
      length = finish - p.position,
      events = #p.events
    }
  end)

  r.UpdateArrange()
  r.Undo_EndBlock2(proj, label, -1)
  if not ok then
    if r.Undo_CanUndo2(proj) == label then
      r.Undo_DoUndo2(proj)
    end
    error(result)
  end

  result.guiInputOperations = 0
  return result
end

M.media_references = function(p, h)
  local r = h.reaper
  local proj, path = project(r, p, false)
  assert(path ~= '', 'Save the project before scanning its directory')
  local paths = {}
  local seen = {}
  local projects = {}

  local function add(source)
    if not source or seen[source] then return end
    seen[source] = true
    local file = r.GetMediaSourceFileName(source, '')
    if file ~= '' then
      paths[#paths + 1] = file
    end
    add(r.GetMediaSourceParent(source))
  end

  for i = 0, 1000 do
    local tab, name = r.EnumProjects(i, '')
    if not tab then break end
    projects[#projects + 1] = {
      path = name,
      dirty = r.IsProjectDirty(tab),
      stateChangeCount = r.GetProjectStateChangeCount(tab),
      id = tostring(tab)
    }
    for j = 0, r.CountMediaItems(tab) - 1 do
      local item = r.GetMediaItem(tab, j)
      for k = 0, r.CountTakes(item) - 1 do
        add(r.GetMediaItemTake_Source(r.GetTake(item, k)))
      end
    end
  end

  return {
    project = path,
    directory = path:match('^(.*)[/\\][^/\\]+$'),
    references = paths,
    openProjects = projects
  }
end

M.repair_apply = function(p, h)
  local r = h.reaper
  local proj = project(r, p, true)
  local t, item = take(r, proj, p.takeGuid)
  local s = plain(r, t, item)
  for k, v in pairs(p.before) do
    assert(s[k] == v, 'Source changed: ' .. k)
  end
  assert(
    (not s.loop or s.offset + s.length <= s.sourceLength + .000001)
      and s.takeFX == 0
      and s.takeEnvelopes == 0
      and s.channelMode == 0
      and s.spectralEdits == 0
      and not s.sampleEdits,
    'Repair requires plain take without source wraps, channel remapping, FX or envelopes'
  )
  assert(type(p.path) == 'string' and r.file_exists(p.path), 'Repair file missing')

  local source = assert(r.PCM_Source_CreateFromFile(p.path), 'Cannot load repair source')
  local length, isQN = r.GetMediaSourceLength(source)
  if isQN or math.abs(length - s.length) > 1 / s.sampleRate then
    r.PCM_Source_Destroy(source)
    error('Repair file length differs')
  end

  local label = 'MCP: repair clicks as new take ' .. r.time_precise()
  r.Undo_BeginBlock2(proj)
  local ok, result = pcall(function()
    local new = assert(r.AddTakeToMediaItem(item), 'Cannot add repair take')
    assert(r.SetMediaItemTake_Source(new, source), 'Cannot assign repair source')
    source = nil
    for _, key in ipairs({ 'D_VOL', 'D_PAN', 'D_PANLAW', 'I_CHANMODE', 'I_CUSTOMCOLOR' }) do
      r.SetMediaItemTakeInfo_Value(new, key, r.GetMediaItemTakeInfo_Value(t, key))
    end
    r.GetSetMediaItemTakeInfo_String(new, 'P_NAME', r.GetTakeName(t) .. ' - repaired', true)
    r.SetActiveTake(new)
    assert(r.GetActiveTake(item) == new, 'Repair take did not become active')
    local _, guid = r.GetSetMediaItemTakeInfo_String(new, 'GUID', '', false)
    return { takeGuid = guid, originalTakeGuid = p.takeGuid, originalPreserved = true }
  end)

  if source then
    r.PCM_Source_Destroy(source)
  end
  r.UpdateArrange()
  r.Undo_EndBlock2(proj, label, -1)
  if not ok then
    if r.Undo_CanUndo2(proj) == label then
      r.Undo_DoUndo2(proj)
    end
    error(result)
  end

  result.stateChangeCount = r.GetProjectStateChangeCount(proj)
  result.guiInputOperations = 0
  return result
end

return M
