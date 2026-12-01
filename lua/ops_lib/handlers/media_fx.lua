-- FX, presets, sound recall, media metadata, host catalogs, MIDI editor, audio device, bitmap, and OSC handlers.

return function(common)
  local M = {}

  function M.fx_parameters(p, host)
    if p.expectedPreset then
      local _, obj, fx, _, prefix = common.fx_target(host.reaper, p)
      local ok, name = host.reaper[prefix .. '_GetPreset'](obj, fx, '')
      assert(ok and name == p.expectedPreset, 'FX preset changed')
    end
    return dofile(host.reaper.GetResourcePath() .. '/Scripts/reaper-api-bridge/fx-parameters.lua')
      .bind(common.fx_target, common.fx_entries)(p, host)
  end

  function M.fx_inventory(p, host)
    local r = host.reaper
    local proj, obj, prefix, index = common.fx_owner(r, p)
    return {
      ownerType = prefix,
      trackGuid = p.trackGuid,
      takeGuid = p.takeGuid,
      fx = common.fx_entries(r, obj, prefix, index == -1),
      stateChangeCount = r.GetProjectStateChangeCount(proj),
      readOnly = true,
    }
  end

  function M.fx_inspect(p, host)
    local data = common.fx_read(host.reaper, p)
    return data
  end

  function M.fx_control_context(p, host)
    local r = host.reaper
    local proj, path, id = common.current(r)
    assert(path == p.expectedProject and id == p.expectedProjectId, 'Project changed')
    assert(type(p.trackGuid) == 'string' and type(p.fxGuid) == 'string' and not p.takeGuid, 'Normal track FX GUIDs required')
    local play = r.GetPlayStateEx(proj)
    local all = r.GetAllProjectPlayStates(0)
    assert(play == 0 and all == 0, 'Stop all transports before plugin control')
    local state = r.GetProjectStateChangeCount(proj)
    if p.expectedStateChangeCount ~= nil then
      assert(state == p.expectedStateChangeCount, 'Project changed since inspect')
    end
    local track, fx
    for i = 0, r.CountTracks(proj) - 1 do
      local t = r.GetTrack(proj, i)
      if r.GetTrackGUID(t) == p.trackGuid then
        assert(not track, 'Ambiguous track GUID')
        track = t
      end
    end
    assert(track, 'Normal track GUID missing')
    for i = 0, r.TrackFX_GetCount(track) - 1 do
      if r.TrackFX_GetFXGUID(track, i) == p.fxGuid then
        assert(fx == nil, 'Ambiguous FX GUID')
        fx = i
      end
    end
    assert(fx ~= nil, 'Normal track FX GUID missing (take/input/monitor/container FX unsupported)')
    local ok, ident = r.TrackFX_GetNamedConfigParm(track, fx, 'fx_ident')
    assert(ok and ident ~= '', 'FX identity unavailable')
    local hwnd = r.TrackFX_GetFloatingWindow(track, fx)
    assert(hwnd, 'Already-open floating FX required')
    return {
      project = path,
      projectId = id,
      trackGuid = p.trackGuid,
      fxGuid = p.fxGuid,
      fxIdent = ident,
      fxIndex = fx,
      playState = play,
      allPlayStates = all,
      stateChangeCount = state,
      dirty = r.IsProjectDirty(proj),
      windowHandle = tostring(hwnd),
      reaperWindowHandle = tostring(r.GetMainHwnd()),
      readOnly = true,
    }
  end

  function M.fx_editor(p, host)
    local r = host.reaper
    local _, t, f, _, prefix = common.fx_target(r, p)
    local view = p.view or 'floating'
    assert(view == 'floating' or view == 'chain', 'Unknown editor view')
    if view == 'chain' then
      assert(prefix == 'TrackFX' and f >= 0 and f < r.TrackFX_GetCount(t), 'Chain view requires normal top-level track FX')
    end
    if p.inspectOnly then
      assert(p.visible == nil and not p.hideChain and p.view == nil, 'inspectOnly cannot change editor state')
    else
      assert(type(p.visible) == 'boolean', 'visible or inspectOnly required')
      assert(r.GetAllProjectPlayStates(0) == 0, 'Stop all transports before opening/closing editors')
      r[prefix .. '_Show'](t, f, view == 'chain' and (p.visible and 1 or 0) or (p.visible and 3 or 2))
      if not p.visible and p.hideChain then
        r[prefix .. '_Show'](t, f, 0)
      end
    end
    local hwnd = r[prefix .. '_GetFloatingWindow'](t, f)
    local chain = prefix == 'TrackFX' and r.TrackFX_GetChainVisible(t) or nil
    return {
      visible = view == 'chain' and chain ~= -1 or (view == 'floating' and hwnd ~= nil),
      view = view,
      chainVisibleIndex = chain,
      windowHandle = hwnd and tostring(hwnd) or nil,
      trackGuid = p.trackGuid,
      takeGuid = p.takeGuid,
      fxGuid = p.fxGuid,
    }
  end

  function M.host_preset_file(p, host)
    local r = host.reaper
    local _, owner, index, _, prefix = common.fx_target(r, p)
    local file = r[prefix .. '_GetUserPresetFilename'](owner, index)
    assert(type(file) == 'string' and #file > 0, 'No host user-preset filename for this FX')
    local _, name = r[prefix .. '_GetFXName'](owner, index, '')
    local found, ident = r[prefix .. '_GetNamedConfigParm'](owner, index, 'fx_ident')
    assert(found and ident ~= '', 'FX identity unavailable')
    local named, original = r[prefix .. '_GetNamedConfigParm'](owner, index, 'fx_name')
    assert(named and original ~= '', 'Original FX name unavailable')
    return { path = file, fxGuid = p.fxGuid, fxName = name, originalName = original, fxIdent = ident }
  end

  function M.sound_capture(p, host)
    local r = host.reaper
    local data, _, t, f = common.sound_target(r, p)
    local file, ctx = common.sound_context(r, host, p, 'out')
    local ok, chunk = r.GetTrackStateChunk(t, '', false)
    assert(ok, 'Unable to read track')
    local lines, a, b = common.fx_block(chunk, host.plan, f)
    local out = {}
    for i = a, b do out[#out + 1] = lines[i] end
    local result, err = ctx.write(file, table.concat(out, '\n') .. '\n')
    if not result then return nil, err end
    data.stateFormat = 'reaper-vst3-block'
    return { source = data, file = file }
  end

  function M.sound_prepare(p, host)
    local r = host.reaper
    local data = common.sound_target(r, p)
    local file = common.sound_context(r, host, p, 'in')
    return { target = { trackGuid = data.trackGuid, fxGuid = data.fxGuid, fxName = data.fxName }, file = file }
  end

  function M.sound_apply(p, host)
    local r = host.reaper
    local _, proj, t, f = common.sound_target(r, p)
    local file, ctx = common.sound_context(r, host, p, 'in')
    local ok, chunk = r.GetTrackStateChunk(t, '', false)
    if not ok then return nil, 'Unable to snapshot track' end
    if p.recipe.stateFormat ~= 'reaper-vst3-block' then
      return nil, 'Unverified state format; register sound again'
    end

    local transient = {}
    local hostBypass
    for _, v in ipairs(p.recipe.parameters) do
      if v.name == 'Host Bypass' then hostBypass = v.index end
    end
    for _, i in ipairs(p.recipe.transientParameterIndices or {}) do
      local v = type(i) == 'number' and i % 1 == 0 and p.recipe.parameters[i + 1]
      local normal = hostBypass and i > hostBypass and i <= hostBypass + 3 and v and v.name == 'Internal'
      local expectedName = i == hostBypass + 5 and 'Pitch Bend'
        or i == hostBypass + 6 and 'Channel Pressure'
        or i == hostBypass + 136 and 'Internal'
        or 'MIDI CC'
      local events = hostBypass and i >= hostBypass + 4 and i <= hostBypass + 136 and v and v.name == expectedName
      assert(p.recipe.fxName:match(' %(FabFilter%)$') and v and v.index == i and (normal or events), 'Invalid transient parameter mask')
      transient[i] = true
    end

    local source = ctx.read(file)
    if not source or not source:match('^%s*<VST "VST3') or not source:match('>%s*$') then
      return nil, 'Invalid saved VST3 block'
    end
    local depth = 0
    for line in source:gmatch('[^\r\n]+') do
      local s = line:match('^%s*(.-)%s*$')
      if s:sub(1, 1) == '<' then depth = depth + 1 elseif s == '>' then depth = depth - 1 end
      if depth < 0 then return nil, 'Unbalanced saved block' end
    end
    if depth ~= 0 then return nil, 'Unbalanced saved block' end

    local lines, a, b, g = common.fx_block(chunk, host.plan, f)
    local out = {}
    for i = 1, a - 1 do out[#out + 1] = lines[i] end
    out[#out + 1] = source:gsub('%s+$', '')
    for i = b + 1, #lines do
      out[#out + 1] = i == g and ('FXID ' .. r.genGuid('')) or lines[i]
    end

    r.Undo_BeginBlock2(proj)
    local text = table.concat(out, '\n') .. '\n'
    local result = r.SetTrackStateChunk(t, text, false)
    if not result then
      local restored = r.SetTrackStateChunk(t, chunk, false)
      r.Undo_EndBlock2(proj, 'MCP: failed sound recall', -1)
      return nil, 'State rejected; restored=' .. tostring(restored)
    end

    local reported = p.recipe.exposureReported == true
    assert(not reported or p.recipe.fxName:match(' %(sonible%)$'), 'Invalid exposure rule')
    local function check()
      local aData = common.fx_read(r, {
        expectedProject = p.expectedProject,
        expectedProjectId = p.expectedProjectId,
        trackGuid = p.trackGuid,
        fxGuid = r.TrackFX_GetFXGUID(t, f),
      })
      assert(aData.parameterCount == p.recipe.parameterCount, 'Parameter count changed')
      for _, v in ipairs(p.recipe.parameters) do
        local got = aData.parameters[v.index + 1]
        if not (
          got and got.name == v.name
          and type(got.normalized) == 'number'
          and got.normalized == got.normalized
          and math.abs(got.normalized) < math.huge
          and (transient[v.index] or reported or math.abs(got.normalized - v.normalized) < 0.0001)
        ) then
          error(('Recall readback mismatch: %s (saved %s, read %s)'):format(v.name, tostring(v.normalized), tostring(got and got.normalized)))
        end
      end
      if p.recipe.preset ~= '' then
        assert(aData.preset == p.recipe.preset, 'Preset name readback mismatch')
      end
      return aData
    end

    local passed, after = pcall(check)
    local freshInstance = false
    if not passed and r.TrackFX_Delete(t, f) and r.SetTrackStateChunk(t, text, false) then
      freshInstance = true
      passed, after = pcall(check)
    end
    if not passed then
      local restored = r.SetTrackStateChunk(t, chunk, false)
      r.Undo_EndBlock2(proj, 'MCP: failed sound recall', -1)
      return nil, tostring(after) .. '; restored=' .. tostring(restored)
    end

    r.Undo_EndBlock2(proj, 'MCP: recall learned sound', -1)
    after.stateChangeCount = r.GetProjectStateChangeCount(proj)
    after.projectId = tostring(proj)
    return {
      recalled = true,
      after = after,
      freshInstance = freshInstance,
      needsAudioReview = true,
      verification = 'Plugin identity, persistent exposed values and available preset name; full native state and actual sound must still be checked.',
      transientParameterIndices = p.recipe.transientParameterIndices or {},
      saved = false,
    }
  end

  function M.apply_parameters(p, host)
    local r = host.reaper
    local target = {
      expectedProject = p.expectedProject,
      expectedProjectId = p.expectedProjectId,
      trackGuid = p.trackGuid,
      fxGuid = p.fxGuid,
    }
    local before, proj, t, f = common.fx_read(r, target)
    local recipe = p.recipe
    if r.GetAllProjectPlayStates(0) ~= 0 then return nil, 'Stop all transports before applying FX settings' end
    if not recipe or before.fxIdent ~= recipe.fxIdent or before.fxName ~= recipe.fxName or before.parameterCount ~= recipe.parameterCount then
      return nil, 'Registered plugin identity/layout differs'
    end
    if type(recipe.parameters) ~= 'table' or #recipe.parameters == 0 then
      return nil, 'Recipe has no parameters'
    end
    local seen = {}
    for _, v in ipairs(recipe.parameters) do
      local a = type(v.index) == 'number' and v.index % 1 == 0 and before.parameters[v.index + 1]
      if not a or a.name ~= v.name or seen[v.index] or type(v.normalized) ~= 'number'
        or v.normalized ~= v.normalized or v.normalized < 0 or v.normalized > 1
      then
        return nil, 'Invalid parameter or changed layout'
      end
      seen[v.index] = true
    end
    for _, v in ipairs(before.parameters) do
      if type(v.normalized) ~= 'number' or v.normalized ~= v.normalized or v.normalized < 0 or v.normalized > 1 then
        return nil, 'Unable to snapshot exposed parameters'
      end
    end
    if p.dryRun then return { dryRun = true, before = before, requested = recipe.parameters } end

    local monitor = false
    if before.trackIndex == -1 then
      for _, entry in ipairs(common.fx_entries(r, t, 'TrackFX', true)) do
        if entry.fxGuid == p.fxGuid then
          monitor = entry.location == 'monitor'
          break
        end
      end
    end

    if not monitor then r.Undo_BeginBlock2(proj) end
    local success, after = pcall(function()
      for _, v in ipairs(recipe.parameters) do
        assert(r.TrackFX_SetParamNormalized(t, f, v.index, v.normalized), 'Parameter rejected: ' .. v.name)
      end
      local a = common.fx_read(r, target)
      assert(a.fxIdent == before.fxIdent and a.fxName == before.fxName and a.parameterCount == before.parameterCount, 'Plugin identity/layout changed')
      for _, v in ipairs(recipe.parameters) do
        local got = a.parameters[v.index + 1]
        assert(got and got.name == v.name and math.abs(got.normalized - v.normalized) < 0.00001, 'Readback mismatch: ' .. v.name)
      end
      return a
    end)

    local restored = false
    if not success then
      for _, v in ipairs(before.parameters) do pcall(r.TrackFX_SetParamNormalized, t, f, v.index, v.normalized) end
      local ok, readback = pcall(common.fx_read, r, target)
      if ok and readback.fxIdent == before.fxIdent and readback.fxName == before.fxName and readback.parameterCount == before.parameterCount then
        restored = true
        for _, v in ipairs(before.parameters) do
          local got = readback.parameters[v.index + 1]
          if not got or got.name ~= v.name or type(got.normalized) ~= 'number'
            or math.abs(got.normalized - v.normalized) >= 0.00001 or got.normalized ~= got.normalized
          then
            restored = false
            break
          end
        end
      end
    end

    if not monitor then r.Undo_EndBlock2(proj, 'MCP: apply learned FX parameters', -1) end
    if not success then
      return nil, tostring(after) .. '; restored=' .. tostring(restored) .. ' (exposed parameters only)'
    end
    return { applied = true, after = after, saved = false, needsAudioReview = true, projectUndo = not monitor }
  end

  function M.metadata(p, host)
    local r = host.reaper
    local proj, path, id = common.current(r)
    assert(proj and path == p.expectedProject and id == p.expectedProjectId, 'Project changed')
    assert(type(p.keys) == 'table' and #p.keys >= 1 and #p.keys <= 64, 'Invalid metadata keys')
    local seen = {}
    for _, key in ipairs(p.keys) do
      assert(type(key) == 'string' and key ~= '' and not key:find('[|;%z\r\n]') and not seen[key], 'Invalid or repeated metadata key')
      seen[key] = true
    end

    if p.scope == 'file' then
      assert(p.action == 'get' and #p.keys == 1, 'Expected one file metadata key')
      local src, owned
      if p.takeGuid then
        local take = assert(r.GetMediaItemTakeByGUID(proj, p.takeGuid), 'Take not found')
        src = r.GetMediaItemTake_Source(take)
        while src and r.GetMediaSourceParent(src) do src = r.GetMediaSourceParent(src) end
        if src and r.GetMediaSourceLength(src) <= 0 then
          local filename = r.GetMediaSourceFileName(src, '')
          if filename ~= '' then
            owned = r.PCM_Source_CreateFromFile(filename)
            src = owned or src
          end
        end
      else
        assert(type(p.file) == 'string' and not p.file:find('%z') and r.file_exists(p.file), 'Expected an existing media file')
        owned = r.PCM_Source_CreateFromFile(p.file)
        src = owned
      end
      assert(src, 'REAPER could not open this source')
      local ok, size, value = pcall(r.GetMediaFileMetadata, src, p.keys[1])
      if owned then r.PCM_Source_Destroy(owned) end
      assert(ok, size)
      return { key = p.keys[1], available = size > 0, value = value, size = size, project = path, projectId = id }
    end

    assert(p.scope == 'render' or p.scope == 'render_group', 'Unknown metadata scope')
    local before = {}
    local function get(key)
      local ok, v = r.GetSetProjectInfo_String(proj, 'RENDER_METADATA', key, false)
      return ok and v or ''
    end
    for _, key in ipairs(p.keys) do before[key] = get(key) end
    local state = r.GetProjectStateChangeCount(proj)
    if p.action == 'get' then
      return { project = path, projectId = id, stateChangeCount = state, values = before }
    end
    assert(p.action == 'set' and type(p.value) == 'string' and not p.value:find('%z') and state == p.expectedStateChangeCount, 'Invalid value or project changed')
    for _, key in ipairs(p.keys) do assert(p.expected and p.expected[key] == before[key], 'Metadata changed: ' .. key) end
    if p.dryRun then return { dryRun = true, keys = p.keys, before = before, value = p.value } end

    local applied, values = {}, {}
    r.Undo_BeginBlock2(proj)
    local ok, err = pcall(function()
      for _, key in ipairs(p.keys) do
        applied[#applied + 1] = key
        r.GetSetProjectInfo_String(proj, 'RENDER_METADATA', key .. '|' .. p.value, true)
        values[key] = get(key)
        assert(values[key] == p.value, 'Metadata readback differs: ' .. key)
      end
    end)
    local restored = true
    if not ok then
      for i = #applied, 1, -1 do
        local key = applied[i]
        local good = pcall(function()
          r.GetSetProjectInfo_String(proj, 'RENDER_METADATA', key .. '|' .. before[key], true)
          assert(get(key) == before[key])
        end)
        restored = restored and good
      end
    end
    r.Undo_EndBlock2(proj, 'Change project render metadata', -1)
    if not ok then return nil, tostring(err) .. '; rollback=' .. tostring(restored) end
    return { project = path, projectId = id, stateChangeCount = r.GetProjectStateChangeCount(proj), before = before, values = values }
  end

  function M.host_catalogs(p, host)
    local r = host.reaper
    local proj = r.EnumProjects(-1, '')
    local out = {}
    if p.kind == 'pitch_modes' then
      for mode = 0, 255 do
        local ok, name = r.EnumPitchShiftModes(mode)
        if not ok then break end
        local row = { mode = mode, name = name, submodes = {} }
        for sub = 0, 255 do
          local value = r.EnumPitchShiftSubModes(mode, sub)
          if not value or value == '' then break end
          row.submodes[#row.submodes + 1] = { index = sub, name = value }
        end
        out[#out + 1] = row
      end
    elseif p.kind == 'render_formats' then
      for i = 0, 255 do
        local code, name = r.PCM_Sink_Enum(i)
        if not code or code == 0 then break end
        out[#out + 1] = { index = i, code = code, formatId = string.pack('<I4', code), name = name }
      end
    elseif p.kind == 'midi_programs' then
      local path, id
      proj, path, id = common.current(r)
      assert(path == p.expectedProject and id == p.expectedProjectId, 'Project changed')
      local tr
      for i = 0, r.CountTracks(proj) - 1 do
        local t = r.GetTrack(proj, i)
        if r.GetTrackGUID(t) == p.trackGuid then tr = t end
      end
      assert(tr, 'Track GUID missing')
      for i = p.offset, p.offset + p.limit - 1 do
        local ok, name = r.EnumTrackMIDIProgramNamesEx(proj, tr, i, '')
        if not ok then break end
        out[#out + 1] = { program = i, name = name }
      end
    elseif p.kind == 'last_preview' then
      local ok, file, mode, a, b, pitch, vol, rate, bpm, extra = r.MediaExplorerGetLastPlayedFileInfo()
      return {
        available = ok,
        file = ok and file or nil,
        mode = mode,
        selectionStart = a,
        selectionEnd = b,
        pitchSemitones = pitch,
        volumeAdjustment = vol,
        rateAdjustment = rate,
        sourceBpm = bpm,
        extra = extra,
        readOnly = true,
      }
    end
    return { kind = p.kind, entries = out, readOnly = true }
  end

  function M.midi_editor_state(p, host)
    local r = host.reaper
    local proj, path, id = common.current(r)
    assert(path == p.expectedProject and id == p.expectedProjectId, 'Project changed')
    local editor = r.MIDIEditor_GetActive()
    if not editor then return { open = false, openedByThisCall = false } end
    local take = assert(r.MIDIEditor_GetTake(editor), 'Editor has no active take')
    assert(r.ValidatePtr2(proj, take, 'MediaItem_Take*'), 'Active MIDI editor belongs to another project')
    local _, guid = r.GetSetMediaItemTakeInfo_String(take, 'GUID', '', false)
    if p.changes then
      assert(p.expectedTakeGuid == guid, 'MIDI editor target changed')
      assert(r.GetAllProjectPlayStates(0) == 0, 'Stop transports before changing editor settings')
      for key in pairs(p.changes) do
        assert(key == 'active_note_row' or key == 'pixels_per_timebase_unit', 'Setting has no official write API')
        assert(p.expected and p.expected[key] == r.MIDIEditor_GetSetting_int(editor, key), 'Editor setting changed')
      end
      local ok, err = pcall(function()
        for key, value in pairs(p.changes) do
          assert(r.MIDIEditor_SetSetting_int(editor, key, value), 'Editor setting rejected')
          assert(r.MIDIEditor_GetSetting_int(editor, key) == value, 'Editor setting readback differs')
        end
      end)
      if not ok then
        local restored = true
        for key in pairs(p.changes) do
          r.MIDIEditor_SetSetting_int(editor, key, p.expected[key])
          restored = restored and r.MIDIEditor_GetSetting_int(editor, key) == p.expected[key]
        end
        error(tostring(err) .. '; restored=' .. tostring(restored))
      end
    end

    local out = { open = true, openedByThisCall = false, takeGuid = guid, mode = r.MIDIEditor_GetMode(editor), settings = {}, text = {}, takes = {} }
    local intKeys = {
      'snap_enabled', 'active_note_row', 'last_clicked_cc_lane', 'default_note_vel',
      'default_note_chan', 'default_note_len', 'pixels_per_timebase_unit', 'timebase_unit',
      'scale_enabled', 'scale_root', 'list_cnt',
    }
    for _, key in ipairs(intKeys) do out.settings[key] = r.MIDIEditor_GetSetting_int(editor, key) end
    for _, key in ipairs({ 'last_clicked_cc_lane', 'scale' }) do
      local ok, value = r.MIDIEditor_GetSetting_str(editor, key)
      if ok then out.text[key] = value end
    end
    for i = 0, 1023 do
      local t = r.MIDIEditor_EnumTakes(editor, i, false)
      if not t then break end
      local _, g = r.GetSetMediaItemTakeInfo_String(t, 'GUID', '', false)
      out.takes[#out.takes + 1] = { takeGuid = g, inCurrentProject = r.ValidatePtr2(proj, t, 'MediaItem_Take*') }
    end
    return out
  end

  function M.audio_device(_, host)
    local r = host.reaper
    local info = { running = r.Audio_IsRunning(), attributes = {}, inputs = {}, outputs = {} }
    for _, key in ipairs({ 'MODE', 'IDENT_IN', 'IDENT_OUT', 'BSIZE', 'SRATE', 'BPS' }) do
      local available, value = r.GetAudioDeviceInfo(key)
      info.attributes[key] = { available = available, value = available and value or nil }
    end
    for i = 0, r.GetNumAudioInputs() - 1 do
      info.inputs[#info.inputs + 1] = { index = i, name = r.GetInputChannelName(i) }
    end
    for i = 0, r.GetNumAudioOutputs() - 1 do
      info.outputs[#info.outputs + 1] = { index = i, name = r.GetOutputChannelName(i) }
    end
    local a, b = r.GetInputOutputLatency()
    info.latencySamples = { input = a, output = b }
    return info
  end

  function M.bitmap(p, host)
    local r = host.reaper
    local function pixel(text) return assert(tonumber(text, 16), 'Invalid AARRGGBB color') end
    local function signed(c) return c >= 0x80000000 and c - 0x100000000 or c end
    local w, h = p.width, p.height
    assert(w >= 1 and w <= 256 and h >= 1 and h <= 256 and #p.steps <= 64 and #p.samples <= 256 and (not p.includePixels or w * h <= 16384), 'Invalid bitmap limits')
    local b = assert(r.JS_LICE_CreateBitmap(false, w, h), 'LICE bitmap allocation failed')
    local ok, result = pcall(function()
      r.JS_LICE_Clear(b, signed(pixel(p.background)))
      assert(r.JS_LICE_GetWidth(b) == w and r.JS_LICE_GetHeight(b) == h, 'Bitmap size differs')
      for _, s in ipairs(p.steps) do
        local color = s.color and pixel(s.color)
        local c = color and signed(color)
        if s.shape == 'pixel' then r.JS_LICE_PutPixel(b, s.x, s.y, color, s.alpha, s.blend)
        elseif s.shape == 'line' then r.JS_LICE_Line(b, s.x1, s.y1, s.x2, s.y2, c, s.alpha, s.blend, s.antialias)
        elseif s.shape == 'triangle' then r.JS_LICE_FillTriangle(b, s.x1, s.y1, s.x2, s.y2, s.x3, s.y3, c, s.alpha, s.blend)
        elseif s.shape == 'rectangle' then r.JS_LICE_FillRect(b, s.x, s.y, s.width, s.height, c, s.alpha, s.blend)
        elseif s.shape == 'round_rectangle' then r.JS_LICE_RoundRect(b, s.x, s.y, s.width, s.height, s.radius, c, s.alpha, s.blend, s.antialias)
        elseif s.shape == 'circle' then r.JS_LICE_Circle(b, s.x, s.y, s.radius, c, s.alpha, s.blend, s.antialias)
        elseif s.shape == 'filled_circle' then r.JS_LICE_FillCircle(b, s.x, s.y, s.radius, c, s.alpha, s.blend, s.antialias)
        elseif s.shape == 'arc' then r.JS_LICE_Arc(b, s.x, s.y, s.radius, s.startAngle, s.endAngle, c, s.alpha, s.blend, s.antialias)
        elseif s.shape == 'bezier' then r.JS_LICE_Bezier(b, s.x1, s.y1, s.controlX1, s.controlY1, s.controlX2, s.controlY2, s.x2, s.y2, s.tolerance, c, s.alpha, s.blend, s.antialias)
        elseif s.shape == 'hsv' then r.JS_LICE_AlterBitmapHSV(b, s.hue, s.saturation, s.brightness)
        elseif s.shape == 'hsv_rectangle' then r.JS_LICE_AlterRectHSV(b, s.x, s.y, s.width, s.height, s.hue, s.saturation, s.brightness)
        elseif s.shape == 'alpha_mask' then r.JS_LICE_SetAlphaFromColorMask(b, c)
        else error('Unknown bitmap operation') end
      end
      local function read(x, y)
        local v = r.JS_LICE_GetPixel(b, x, y)
        assert(v and v >= 0 and v <= 0xffffffff, 'Pixel unavailable')
        return math.tointeger(v)
      end
      local samples = {}
      for _, pt in ipairs(p.samples) do
        samples[#samples + 1] = { x = pt.x, y = pt.y, color = string.format('%08X', read(pt.x, pt.y)) }
      end
      local raw
      if p.includePixels then
        local rows = {}
        for y = 0, h - 1 do
          for x = 0, w - 1 do
            local v = read(x, y)
            rows[#rows + 1] = string.char((v >> 16) & 255, (v >> 8) & 255, v & 255, (v >> 24) & 255)
          end
        end
        raw = { format = 'RGBA8', encoding = 'base64', data = common.b64encode(table.concat(rows)) }
      end
      return { width = w, height = h, steps = #p.steps, flippedStorage = r.JS_LICE_IsFlipped(b), samples = samples, pixels = raw }
    end)
    r.JS_LICE_DestroyBitmap(b)
    if not ok then error(result) end
    return result
  end

  function M.osc_control(p, host)
    local r = host.reaper
    local proj, path, id = common.current(r)
    assert(path == p.expectedProject and id == p.expectedProjectId and r.GetProjectStateChangeCount(proj) == p.expectedStateChangeCount, 'Project changed')
    assert(r.GetAllProjectPlayStates(0) == 0, 'Stop transport before sending a controller message')
    local address = p.address
    assert(type(address) == 'string' and address:match('^/[%w_/%+%.%-]+$') and #address <= 140, 'Invalid local OSC address')
    local first = address:match('^/([^/]+)')
    local blocked = { play = true, pause = true, record = true, stop = true, forward = true, rewind = true }
    assert(first and not first:find('action') and not first:find('vkb_midi') and not blocked[first], 'Use the dedicated action or transport route')
    assert(type(p.value) == 'number' and math.abs(p.value) <= 100000000, 'Invalid OSC number')
    if not p.dryRun then r.OscLocalMessageToHost(address, p.value) end
    return { address = address, value = p.value, submitted = not p.dryRun, dryRun = p.dryRun, stateChangeCount = r.GetProjectStateChangeCount(proj) }
  end

  function M.osc_position(p, host)
    local r = host.reaper
    local proj, path, id = common.current(r)
    assert(path == p.expectedProject and id == p.expectedProjectId, 'Project changed')
    local key = p.control
    local jump = key == 'GOTO_MARKER' or key == 'GOTO_REGION'
    local loop = key == 'LOOP_START_TIME' or key == 'LOOP_END_TIME'
    assert(jump or loop or key == 'REPEAT' or key == 'TIME', 'Unknown OSC position control')

    local address, destination, number
    if jump then
      assert(type(p.ordinal) == 'number' and p.ordinal >= 1 and p.ordinal % 1 == 0, 'Marker or region ordinal required')
      local ordinal = 0
      local _, markers, regions = r.CountProjectMarkers(proj)
      for i = 0, markers + regions - 1 do
        local found, region, pos, _, _, index = r.EnumProjectMarkers3(proj, i)
        if found > 0 and region == (key == 'GOTO_REGION') then
          ordinal = ordinal + 1
          if ordinal == p.ordinal then
            destination, number = pos, index
            break
          end
        end
      end
      assert(destination, 'Marker or region no longer present')
      address = (key == 'GOTO_MARKER' and '/marker/' or '/region/') .. string.format('%d', p.ordinal)
    else
      assert(p.ordinal == nil, 'Only a marker or region uses an ordinal')
      address = ({ TIME = '/time', REPEAT = '/repeat', LOOP_START_TIME = '/loop/start/time', LOOP_END_TIME = '/loop/end/time' })[key]
    end

    local function read()
      if loop then
        local a, b = r.GetSet_LoopTimeRange2(proj, false, true, 0, 0, false)
        return { start = a, finish = b }
      end
      if key == 'REPEAT' then return { value = r.GetSetRepeat(-1) } end
      return { cursor = r.GetCursorPositionEx(proj), destination = destination, number = number }
    end

    local before = read()
    local count = r.GetProjectStateChangeCount(proj)
    if p.action == 'inspect' then
      return { before = before, project = path, projectId = id, stateChangeCount = count }
    end
    assert(p.action == 'apply' and r.GetAllProjectPlayStates(0) == 0, 'Stop transport before sending local OSC')
    assert(count == p.expectedStateChangeCount and type(p.expected) == 'table', 'Project changed or inspection missing')
    for name, value in pairs(before) do assert(p.expected[name] == value, 'OSC target or before-value changed') end
    for name in pairs(p.expected) do assert(before[name] ~= nil, 'Unexpected before-value') end
    local value = p.value
    if jump then
      assert(value == nil, 'Jump uses the inspected marker or region')
    else
      assert(type(value) == 'number' and value >= 0 and value < math.huge, 'Finite nonnegative value required')
    end
    if key == 'REPEAT' then assert(value == 0 or value == 1, 'Repeat must be 0 or 1') end
    if loop then
      assert(key == 'LOOP_START_TIME' and value < before.finish or key == 'LOOP_END_TIME' and value > before.start, 'Loop bounds would cross')
    end
    local target = jump and destination or value
    local field = loop and (key == 'LOOP_START_TIME' and 'start' or 'finish') or (key == 'REPEAT' and 'value' or 'cursor')
    if p.dryRun or before[field] == target then
      return { dryRun = p.dryRun, before = before, target = target, changed = false }
    end
    r.OscLocalMessageToHost(address, (jump or key == 'REPEAT') and 1 or value)
    local after = read()
    local matched = math.abs(after[field] - target) <= math.max(1, math.abs(target)) * 1e-7
    if loop then
      local other = field == 'start' and 'finish' or 'start'
      matched = matched and before[other] == after[other]
    end
    if not matched then
      if loop then r.GetSet_LoopTimeRange2(proj, true, true, before.start, before.finish, false)
      elseif key == 'REPEAT' then r.GetSetRepeat(before.value)
      else r.SetEditCurPos2(proj, before.cursor, false, false) end
      local restored = read()
      for name, v in pairs(before) do assert(restored[name] == v, 'OSC readback differed and restoration failed') end
      return nil, 'OSC readback differed; previous state restored'
    end
    return { before = before, after = after, changed = true, stateChangeCount = r.GetProjectStateChangeCount(proj) }
  end

  function M.vst3_public_scan(p, host)
    local r = host.reaper
    if p.action == 'list' then
      local want = (p.format or 'VST3'):upper()
      local out = {}
      for i = 0, 50000 do
        local ok, name, ident = r.EnumInstalledFX(i)
        if not ok then break end
        local kind = name:match('^([%w]+):') or 'OTHER'
        local normKind = kind:upper():gsub('I$', '')
        if want == 'ALL' or normKind == want then
          out[#out + 1] = {
            index = i,
            name = name,
            ident = ident,
            format = kind,
            isInstrument = kind:sub(-1) == 'i',
          }
        end
      end
      return { format = want, count = #out, plugins = out }
    end

    assert(p.action == 'scan', 'Expected action list or scan')
    local proj, path, id = common.current(r)
    assert(path == p.expectedProject and id == p.expectedProjectId, 'Project changed')
    assert(r.GetAllProjectPlayStates(0) == 0, 'Stop all transports before scanning VST3 parameters')
    assert(type(p.pluginName) == 'string' and p.pluginName ~= '', 'pluginName required')
    assert(
      p.pluginName:upper() ~= 'FXADD' and not p.pluginName:upper():match('^FXADD:'),
      'Explicit plugin name required'
    )

    local maxChoices = math.tointeger(p.maxChoices) or 32
    assert(maxChoices >= 2 and maxChoices <= 128, 'maxChoices must be 2..128')
    local sampleChoices = p.sampleChoices ~= false
    local dirtyBefore = r.IsProjectDirty(proj)
    local tracksBefore = r.CountTracks(proj)
    local tempTrack = nil

    r.PreventUIRefresh(1)
    local ok, payload = pcall(function()
      r.InsertTrackAtIndex(tracksBefore, false)
      tempTrack = assert(r.GetTrack(proj, tracksBefore), 'Failed to create temporary scan track')
      local fx = r.TrackFX_AddByName(tempTrack, p.pluginName, false, -1)
      assert(fx >= 0, 'Plugin could not be instantiated: ' .. p.pluginName)

      local _, fxName = r.TrackFX_GetFXName(tempTrack, fx, '')
      local validIdent, fxIdent = r.TrackFX_GetNamedConfigParm(tempTrack, fx, 'fx_ident')
      local validType, fxType = r.TrackFX_GetNamedConfigParm(tempTrack, fx, 'fx_type')
      local numParams = r.TrackFX_GetNumParams(tempTrack, fx)
      local presetIndex, presetCount = r.TrackFX_GetPresetIndex(tempTrack, fx)
      local hasPreset, currentPreset = r.TrackFX_GetPreset(tempTrack, fx, '')
      local userPresetFile = r.TrackFX_GetUserPresetFilename(tempTrack, fx, '')

      local params = {}
      local formatFn = r.TrackFX_FormatParamValueNormalized
      local stepFn = r.TrackFX_GetParameterStepSizes
      local identFn = r.TrackFX_GetParamIdent

      for i = 0, numParams - 1 do
        local _, pname = r.TrackFX_GetParamName(tempTrack, fx, i, '')
        local hasIdent, pident = false, ''
        if identFn then
          hasIdent, pident = identFn(tempTrack, fx, i, '')
        end
        local norm = r.TrackFX_GetParamNormalized(tempTrack, fx, i)
        local raw, minVal, maxVal = r.TrackFX_GetParam(tempTrack, fx, i)
        local hasDisp, disp = r.TrackFX_GetFormattedParamValue(tempTrack, fx, i, '')
        local minDisp, maxDisp = nil, nil
        if formatFn then
          local ok0, d0 = formatFn(tempTrack, fx, i, 0.0, '')
          local ok1, d1 = formatFn(tempTrack, fx, i, 1.0, '')
          if ok0 then minDisp = d0 end
          if ok1 then maxDisp = d1 end
        end

        local stepInfo = nil
        local choices = nil
        if stepFn then
          local hasStep, step, smallStep, largeStep, isToggle = stepFn(tempTrack, fx, i)
          if hasStep then
            stepInfo = {
              step = step,
              smallstep = smallStep,
              largestep = largeStep,
              isToggle = isToggle == true,
            }
            if sampleChoices and formatFn then
              if isToggle then
                choices = {}
                for _, v in ipairs({ 0.0, 1.0 }) do
                  local fok, label = formatFn(tempTrack, fx, i, v, '')
                  choices[#choices + 1] = { normalized = v, label = fok and label or tostring(v) }
                end
              elseif step and step > 0 then
                local steps = math.floor(1 / step + 0.5)
                if steps >= 1 and steps <= maxChoices then
                  choices = {}
                  local seenLabel = {}
                  for k = 0, steps do
                    local v = k / steps
                    local fok, label = formatFn(tempTrack, fx, i, v, '')
                    if fok and type(label) == 'string' and not seenLabel[label] then
                      seenLabel[label] = true
                      choices[#choices + 1] = { normalized = v, label = label }
                    end
                  end
                end
              end
            end
          end
        end

        params[#params + 1] = {
          index = i,
          name = pname,
          ident = hasIdent and pident or '',
          normalized = norm,
          raw = raw,
          minValue = minVal,
          maxValue = maxVal,
          display = hasDisp and disp or nil,
          minDisplay = minDisp,
          maxDisplay = maxDisp,
          steps = stepInfo,
          choices = choices,
        }
      end

      return {
        requestedName = p.pluginName,
        fxName = fxName,
        fxIdent = validIdent and fxIdent or '',
        fxType = validType and fxType or '',
        parameterCount = numParams,
        presetCount = presetCount,
        presetIndex = presetIndex,
        currentPreset = hasPreset and currentPreset or '',
        userPresetFile = userPresetFile or '',
        parameters = params,
        guiInputOperations = 0,
      }
    end)

    if tempTrack and r.ValidatePtr2(proj, tempTrack, 'MediaTrack*') then
      for fx = r.TrackFX_GetCount(tempTrack) - 1, 0, -1 do
        r.TrackFX_Delete(tempTrack, fx)
      end
      r.DeleteTrack(tempTrack)
    end
    r.PreventUIRefresh(-1)
    r.TrackList_AdjustWindows(false)
    if r.IsProjectDirty(proj) ~= dirtyBefore then
      r.GetSetProjectInfo(proj, 'DIRTY', dirtyBefore, true)
    end

    if not ok then
      error(payload)
    end
    payload.tracksRestored = r.CountTracks(proj) == tracksBefore
    payload.stateChangeCount = r.GetProjectStateChangeCount(proj)
    return payload
  end

  return M
end
