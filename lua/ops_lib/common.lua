-- Shared utilities for REAPER ops handlers.
-- Loaded by handlers.lua (installed as ops.lua) via dofile.

local M = {}

M.FIELDS = {
  autoArm = 'B_AUTO_RECARM',
  heightPixels = 'I_HEIGHTOVERRIDE',
  heightLocked = 'B_HEIGHTLOCK',
  showInMixer = 'B_SHOWINMIXER',
  showInArrange = 'B_SHOWINTCP',
}

M.SURFACE_CHANGES = {
  CSurf_OnVolumeChangeEx = { field = 'D_VOL', continuous = true, min = 0 },
  CSurf_OnPanChangeEx = { field = 'D_PAN', continuous = true, min = -1, max = 1 },
  CSurf_OnMuteChangeEx = { field = 'B_MUTE', max = 1 },
  CSurf_OnSoloChangeEx = { field = 'I_SOLO', max = 1 },
  CSurf_OnInputMonitorChangeEx = { field = 'I_RECMON', max = 2 },
  CSurf_OnRecArmChangeEx = { field = 'I_RECARM', max = 1 },
}

function M.current(r)
  local proj, path = r.EnumProjects(-1, '')
  return proj, path, tostring(proj)
end

local B64_ALPHABET = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'

function M.b64encode(raw)
  local out = {}
  for i = 1, #raw, 3 do
    local a, b, c = raw:byte(i, i + 2)
    local bits = (a << 16) | ((b or 0) << 8) | (c or 0)
    local c1 = B64_ALPHABET:sub(((bits >> 18) & 63) + 1, ((bits >> 18) & 63) + 1)
    local c2 = B64_ALPHABET:sub(((bits >> 12) & 63) + 1, ((bits >> 12) & 63) + 1)
    local c3 = b and B64_ALPHABET:sub(((bits >> 6) & 63) + 1, ((bits >> 6) & 63) + 1) or '='
    local c4 = c and B64_ALPHABET:sub((bits & 63) + 1, (bits & 63) + 1) or '='
    out[#out + 1] = c1 .. c2 .. c3 .. c4
  end
  return table.concat(out)
end

function M.b64decode(encoded)
  assert(
    type(encoded) == 'string' and #encoded <= 4194304 and #encoded % 4 == 0,
    'Invalid binary argument size'
  )
  local plain = encoded:gsub('=+$', '')
  assert(#encoded - #plain <= 2 and not plain:find('[^A-Za-z0-9+/]'), 'Invalid base64')
  local out = {}
  local bits, count = 0, 0
  for i = 1, #plain do
    local index = assert(B64_ALPHABET:find(plain:sub(i, i), 1, true)) - 1
    bits = (bits << 6) | index
    count = count + 6
    if count >= 8 then
      count = count - 8
      out[#out + 1] = string.char((bits >> count) & 255)
      bits = bits & ((1 << count) - 1)
    end
  end
  assert(bits == 0, 'Invalid base64 trailing bits')
  return table.concat(out)
end

function M.restart_tabs(r)
  local tabs = {}
  local i = 0
  while true do
    local proj, path = r.EnumProjects(i, '')
    if not proj then break end
    local viewStart, viewEnd = r.GetSet_ArrangeView2(proj, false, 0, 0, 0, 0)
    tabs[#tabs + 1] = {
      path = path,
      id = tostring(proj),
      dirty = r.IsProjectDirty(proj),
      playState = r.GetPlayStateEx(proj),
      cursor = r.GetCursorPositionEx(proj),
      viewStart = viewStart,
      viewEnd = viewEnd,
    }
    i = i + 1
  end
  return tabs
end

function M.restart_state(r, previous, restore)
  local tabs = M.restart_tabs(r)
  assert(#tabs == #previous.tabs, 'Restarted tab count differs')

  local function key(path)
    return path:gsub('\\', '/'):lower()
  end

  local actual = {}
  for i, tab in ipairs(tabs) do
    local k = key(tab.path)
    assert(not actual[k], 'Duplicate restarted project path')
    assert(tab.dirty == 0 and tab.playState == 0, 'Restarted project is unsaved or playing')
    actual[k] = { tab = tab, proj = r.EnumProjects(i - 1, '') }
  end

  local selected
  for _, tab in ipairs(previous.tabs) do
    local found = assert(actual[key(tab.path)], 'Restarted project differs: ' .. tab.path)
    if restore then
      r.SetEditCurPos2(found.proj, tab.cursor, false, false)
      r.GetSet_ArrangeView2(found.proj, true, 0, 0, tab.viewStart, tab.viewEnd)
    end
    local a, b = r.GetSet_ArrangeView2(found.proj, false, 0, 0, 0, 0)
    assert(math.abs(r.GetCursorPositionEx(found.proj) - tab.cursor) < 1e-8, 'Restarted cursor readback differs')
    assert(
      math.abs(a - tab.viewStart) < 1e-8 and math.abs(b - tab.viewEnd) < 1e-8,
      'Restarted arrange view readback differs'
    )
    if key(tab.path) == key(previous.project) then
      selected = found.proj
    end
  end

  assert(selected, 'Previous current project missing')
  if restore then
    r.SelectProjectInstance(selected)
  end
  local proj, path, id = M.current(r)
  assert(proj == selected and key(path) == key(previous.project), 'Previous current project was not restored')
  return {
    project = path,
    projectId = id,
    tabs = M.restart_tabs(r),
    projectsRestored = true,
    cursorRestored = true,
    viewRestored = true,
    guiOperations = 0,
  }
end

function M.command_number(r, id)
  if type(id) ~= 'string' then return id end
  assert(id:match('^_[%w_&.%-]+$'), 'Named command ID expected: _NAME')
  local n = r.NamedCommandLookup(id)
  assert(n and n > 0, 'Named command not found: ' .. id)
  return n
end

function M.command_named(r, id)
  local named = id and r.ReverseNamedCommandLookup(id)
  if not named or named == '' then return nil end
  return named:sub(1, 1) == '_' and named or ('_' .. named)
end

function M.shortcut_owner(r, section, description)
  local sec = r.SectionFromUniqueID(section)
  assert(sec, 'Action section unavailable')
  local owners = {}
  local i = 0
  while true do
    local id, name = r.kbd_enumerateActions(sec, i)
    if not id or id <= 0 then break end
    for k = 0, r.CountActionShortcuts(sec, id) - 1 do
      local ok, s = r.GetActionShortcutDesc(sec, id, k, '')
      if ok and s:lower() == description:lower() then
        owners[#owners + 1] = { commandId = id, name = name, index = k, description = s }
      end
    end
    i = i + 1
  end
  return owners
end

function M.set_small_zoom(r)
  assert(r.set_config_var_string('vzoom3', '2', 0) ~= 0, 'Could not set Small project zoom')
end

function M.track_row(r, track, index)
  local _, name = r.GetTrackName(track)
  local row = {
    index = index,
    guid = r.GetTrackGUID(track),
    name = name,
    selected = r.IsTrackSelected(track),
    recordArm = r.GetMediaTrackInfo_Value(track, 'I_RECARM'),
    actualHeightPixels = r.GetMediaTrackInfo_Value(track, 'I_TCPH'),
  }
  for k, v in pairs(M.FIELDS) do
    if index ~= -1 or k == 'heightPixels' or k == 'heightLocked' then
      local value = r.GetMediaTrackInfo_Value(track, v)
      if k ~= 'heightPixels' then value = value ~= 0 end
      row[k] = value
    end
  end
  return row
end

function M.inspect(r)
  local proj, path, id = M.current(r)
  local tracks = {}
  for i = -1, r.CountTracks(proj) - 1 do
    local track = i == -1 and r.GetMasterTrack(proj) or r.GetTrack(proj, i)
    tracks[#tracks + 1] = M.track_row(r, track, i)
  end
  return {
    project = path,
    projectId = id,
    dirty = r.IsProjectDirty(proj),
    playState = r.GetPlayStateEx(proj),
    stateChangeCount = r.GetProjectStateChangeCount(proj),
    tracks = tracks,
  }
end

function M.config_number(r, key)
  local ok, value = r.get_config_var_string(key)
  assert(ok, 'Configuration not available: ' .. key)
  return assert(tonumber(value))
end

function M.ini_value(r, key)
  local f = assert(io.open(r.get_ini_file(), 'rb'))
  local text = f:read('*a')
  f:close()
  local section = ''
  for line in (text .. '\n'):gmatch('(.-)\r?\n') do
    local heading = line:match('^%[([^%]]+)%]')
    if heading then
      section = heading:lower()
    elseif section == 'reaper' then
      local k, v = line:match('^([^=]+)=(.*)$')
      if k == key then return v end
    end
  end
end

function M.preferences(r)
  return {
    newTrackAutoArm = (M.config_number(r, 'deftrackrecflags') & 2) ~= 0,
    newTrackHeightPreset = M.config_number(r, 'defvzoom'),
    newTrackInput = M.config_number(r, 'deftrackrecinput'),
    trackDoubleClickAction = r.GetMouseModifier('MM_CTX_TRACK_DBLCLK', 0, ''),
  }
end

function M.option_window(r, titles, wndClass, exact, controls, label)
  local required = {
    'JS_Window_ListFind', 'JS_Window_HandleFromAddress', 'JS_Window_AddressFromHandle',
    'JS_Window_GetParent', 'JS_Window_IsVisible', 'JS_Window_GetClassName',
    'JS_Window_GetTitle', 'JS_Window_FindChildByID', 'JS_WindowMessage_Send',
    'BR_Win32_GetPrivateProfileString',
  }
  for _, apiName in ipairs(required) do
    assert(r.APIExists(apiName), 'Window option requires ' .. apiName)
  end

  local main = r.GetMainHwnd()
  local found = {}
  for _, prefix in ipairs(titles) do
    local count, list = r.JS_Window_ListFind(prefix, exact)
    assert(count >= 0, 'Could not read REAPER windows')
    for address in list:gmatch('[^,]+') do
      local window = r.JS_Window_HandleFromAddress(address)
      if window and window ~= main and r.JS_Window_IsVisible(window)
        and r.JS_Window_GetClassName(window) == wndClass
        and r.JS_Window_GetTitle(window):sub(1, #prefix) == prefix
      then
        local parent = window
        for _ = 1, 16 do
          parent = r.JS_Window_GetParent(parent)
          if not parent then break end
          if parent == main then
            local matches = true
            for ctrlId, className in pairs(controls) do
              local child = r.JS_Window_FindChildByID(window, ctrlId)
              if not child or r.JS_Window_GetClassName(child) ~= className then
                matches = false
                break
              end
            end
            if matches then found[window] = true end
            break
          end
        end
      end
    end
  end

  local window = next(found)
  assert(window and not next(found, window), 'Open one unambiguous ' .. label .. ' before reading or changing its options')
  return window
end

function M.option_word(r, section, key, default)
  local _, value = r.BR_Win32_GetPrivateProfileString(section, key, default, r.get_ini_file())
  return assert(math.tointeger(tonumber(value)), 'Window setting is not an integer: ' .. key)
end

function M.fx_entries(r, obj, prefix, isMaster)
  local out, seen = {}, {}
  local function add(index, location, parent, depth)
    assert(depth <= 32 and #out < 4096, 'FX hierarchy exceeds limit')
    assert(not seen[index], 'Cyclic/duplicate FX address')
    seen[index] = true
    local guid = r[prefix .. '_GetFXGUID'](obj, index)
    local _, name = r[prefix .. '_GetFXName'](obj, index, '')
    local _, ident = r[prefix .. '_GetNamedConfigParm'](obj, index, 'fx_ident')
    out[#out + 1] = {
      fxGuid = guid,
      address = index,
      name = name,
      ident = ident,
      location = location,
      parentFxGuid = parent,
      parameterCount = r[prefix .. '_GetNumParams'](obj, index),
      enabled = r[prefix .. '_GetEnabled'](obj, index),
      offline = r[prefix .. '_GetOffline'](obj, index),
    }
    local ok, count = r[prefix .. '_GetNamedConfigParm'](obj, index, 'container_count')
    count = ok and tonumber(count) or 0
    for i = 0, (count or 0) - 1 do
      local valid, child = r[prefix .. '_GetNamedConfigParm'](obj, index, 'container_item.' .. i)
      assert(valid and tonumber(child), 'Container child address unavailable')
      add(tonumber(child), location, guid, depth + 1)
    end
  end

  for f = 0, r[prefix .. '_GetCount'](obj) - 1 do
    add(f, prefix == 'TrackFX' and 'track' or 'take', nil, 0)
  end
  if prefix == 'TrackFX' then
    for f = 0, r.TrackFX_GetRecCount(obj) - 1 do
      add(0x1000000 + f, isMaster and 'monitor' or 'input', nil, 0)
    end
  end
  return out
end

function M.fx_owner(r, p)
  local proj, path, id = M.current(r)
  assert(path == p.expectedProject and id == p.expectedProjectId, 'Project changed')
  assert(not (p.trackGuid and p.takeGuid), 'Choose track or take owner')
  if p.takeGuid then
    local take = assert(r.GetMediaItemTakeByGUID(proj, p.takeGuid), 'Take GUID missing')
    return proj, take, 'TakeFX', nil
  end
  for i = -1, r.CountTracks(proj) - 1 do
    local t = i == -1 and r.GetMasterTrack(proj) or r.GetTrack(proj, i)
    if r.GetTrackGUID(t) == p.trackGuid then
      return proj, t, 'TrackFX', i
    end
  end
  error('Track GUID missing')
end

function M.fx_target(r, p)
  local proj, obj, prefix, index = M.fx_owner(r, p)
  local found
  for _, fx in ipairs(M.fx_entries(r, obj, prefix, index == -1)) do
    if fx.fxGuid == p.fxGuid then
      assert(not found, 'Ambiguous FX GUID')
      found = fx.address
    end
  end
  assert(found, 'FX GUID missing')
  return proj, obj, found, index, prefix
end

function M.fx_read(r, p)
  local proj, t, f, index, prefix = M.fx_target(r, p)
  local _, name = r[prefix .. '_GetFXName'](t, f, '')
  local _, ident = r[prefix .. '_GetNamedConfigParm'](t, f, 'fx_ident')
  local n = r[prefix .. '_GetNumParams'](t, f)
  local params, found = {}, {}

  for i = 0, n - 1 do
    local _, pn = r[prefix .. '_GetParamName'](t, f, i, '')
    local include = not p.parameterNames
    if p.parameterNames then
      for _, want in ipairs(p.parameterNames) do
        if want == pn then
          include = true
          found[want] = (found[want] or 0) + 1
        end
      end
    end
    if include then
      local _, display = r[prefix .. '_GetFormattedParamValue'](t, f, i, '')
      local _, paramIdent = r[prefix .. '_GetParamIdent'](t, f, i, '')
      local value, lo, hi = r[prefix .. '_GetParam'](t, f, i)
      params[#params + 1] = {
        index = i,
        name = pn,
        ident = paramIdent,
        normalized = r[prefix .. '_GetParamNormalized'](t, f, i),
        value = value,
        minValue = lo,
        maxValue = hi,
        display = display,
      }
    end
  end

  if p.parameterNames then
    for _, pn in ipairs(p.parameterNames) do
      assert(found[pn] == 1, 'Parameter missing or ambiguous: ' .. pn)
    end
  end
  local presetOk, preset = r[prefix .. '_GetPreset'](t, f, '')
  local programIndex, programCount = r[prefix .. '_GetPresetIndex'](t, f)
  local data = {
    project = p.expectedProject,
    trackGuid = p.trackGuid,
    takeGuid = p.takeGuid,
    fxGuid = p.fxGuid,
    trackIndex = index,
    fxIndex = f,
    fxName = name,
    fxIdent = ident,
    preset = presetOk and preset or '',
    hostProgramIndex = programIndex,
    hostProgramCount = programCount,
    parameterCount = n,
    parameters = params,
    pluginVersion = 'not_exposed',
  }
  return data, proj, t, f
end

function M.sound_context(r, host, p, extension)
  assert(type(p.token) == 'string' and p.token:match('^[%w%-]+$') and #p.token <= 64, 'Invalid transfer token')
  local dir = r.GetResourcePath() .. '/Scripts/reaper-control/ipc/'
  local ctx = {
    plan = host.plan,
    dir = dir,
    read = function(path)
      local f = io.open(path, 'rb')
      if not f then return nil end
      local s = f:read('*a')
      f:close()
      return s
    end,
    write = function(path, s)
      local f, e = io.open(path, 'wb')
      if not f then return nil, e end
      f:write(s)
      f:close()
      return true
    end,
  }
  return dir .. 'fxstate_ops-' .. p.token .. '.' .. extension, ctx
end

function M.sound_target(r, p)
  local data, proj, t, f = M.fx_read(r, p)
  assert(r.GetAllProjectPlayStates(0) == 0, 'Stop all transports first')
  data.projectId = tostring(proj)
  data.stateChangeCount = r.GetProjectStateChangeCount(proj)
  if p.expectedStateChangeCount ~= nil then
    assert(p.expectedStateChangeCount == data.stateChangeCount, 'Project changed during sound recall')
  end
  assert(
    not p.takeGuid and f >= 0 and f < r.TrackFX_GetCount(t),
    'Whole-state recipes currently require a top-level track FX; other FX use direct parameter tools'
  )
  assert(data.fxName:match('^VST3'), 'Only VST3 is supported')
  if p.recipe then
    assert(
      data.fxName == p.recipe.fxName
        and data.fxIdent == p.recipe.fxIdent
        and data.parameterCount == p.recipe.parameterCount,
      'Plugin identity/layout differs'
    )
  end
  return data, proj, t, f
end

-- Keep REAPER's complete VST3 block verbatim (some plugins use multiple padded base64 segments).
function M.fx_block(chunk, plan, index)
  local lines = {}
  for line in (chunk .. '\n'):gmatch('(.-)\r?\n') do
    lines[#lines + 1] = line
  end
  if lines[#lines] == '' then
    table.remove(lines)
  end
  local cs, ce = plan.find_block(lines, 'FXCHAIN')
  assert(cs, 'FX chain missing')

  local depth, n, a, b, g = 1, -1
  for i = cs + 1, ce - 1 do
    local s = lines[i]:match('^%s*(.-)%s*$')
    if s:sub(1, 1) == '<' then
      if depth == 1 then
        local tag = s:match('^<([%w_]+)')
        assert(tag ~= 'CONTAINER', 'Containers are not supported')
        if tag == 'VST' or tag == 'JS' or tag == 'AU' or tag == 'CLAP'
          or tag == 'DX' or tag == 'VIDEO_EFFECT'
        then
          n = n + 1
          if n == index then a = i end
        end
      end
      depth = depth + 1
    elseif s == '>' then
      depth = depth - 1
      if depth == 1 and n == index then b = i end
    elseif depth == 1 and n == index and s:match('^FXID%s') then
      g = i
    end
  end

  assert(a and b and g, 'Target FX block incomplete')
  assert(lines[a]:match('^%s*<VST "VST3'), 'Only VST3 supported')
  return lines, a, b, g
end

return M
