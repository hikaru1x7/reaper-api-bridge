-- Safety guards, write-mode detection, and audio-edit classification for native_api.

local M = {}

local BLOCKED_MAIN_MESSAGES = {
  { 'WM_CLOSE', 0x0010 },
  { 'WM_DESTROY', 0x0002 },
  { 'WM_QUIT', 0x0012 },
  { 'WM_SYSCOMMAND', 0x0112 },
  { 'WM_QUERYENDSESSION', 0x0011 },
  { 'WM_ENDSESSION', 0x0016 },
  { 'WM_NCDESTROY', 0x0082 },
}

local CONDITIONAL_WRITE_FLAGS = {
  set = true,
  isset = true,
  is_set = true,
  setnewvalue = true,
  create = true,
  instantiate = true,
  forwrite = true,
  createifneeded = true,
}

local function check_window_message_guard(r, host, args)
  local main = r.GetMainHwnd()
  local h = args[1]
  local own = false
  for _ = 1, 32 do
    if h == main then
      own = true
      break
    end
    local parent = r.JS_Window_GetParent(h)
    if not parent then break end
    h = parent
  end
  if not own then
    local proc = r.JS_Window_GetLong(args[1], 'WNDPROC')
    own = proc ~= nil and proc ~= 0
  end
  assert(
    own,
    'Only a window of this REAPER can receive a message: pass the main window, one of its dialogs or a control inside them'
  )

  if args[1] ~= main then return end

  local message = tostring(args[2]):upper()
  local code = tonumber(args[2])
  for _, blocked in ipairs(BLOCKED_MAIN_MESSAGES) do
    assert(
      message ~= blocked[1] and code ~= blocked[2],
      'The main window does not take close or quit messages through this API'
    )
  end

  if message == 'WM_COMMAND' or code == 0x0111 then
    local cmd = math.tointeger(args[3])
    assert(cmd and cmd > 0, 'WM_COMMAND to the main window needs a command number in wParam')
    local ok, info = pcall(function()
      return host.module('core').action_info({ ids = { cmd } }, host).actions[1]
    end)
    local lower = (r.kbd_getTextFromCmd(cmd, r.SectionFromUniqueID(0)) or ''):lower()
    assert(
      not (ok and info and info.lifecycle) and not (lower:find('save', 1, true) and lower:find('project', 1, true)),
      'Project files have their own commands (core.save_project, ops.project); quitting REAPER is not done through this API'
    )
  end
end

function M.classify_write(call, definition, args)
  local write = definition.mode == 'write'
  local screen = definition.mode == 'screen'

  if definition.mode == 'conditional' then
    for i, param in ipairs(definition.parameters) do
      local v = call.args[i]
      if type(v) == 'table' and getmetatable(v) and getmetatable(v).__json_null then
        v = nil
      end
      local lower = param.name:lower()
      if CONDITIONAL_WRITE_FLAGS[lower] then
        if v == true or (lower == 'instantiate' and type(v) == 'number' and v ~= 0) then
          write = true
        end
      elseif lower == 'filename' and definition.name == 'GetSetTrackMIDISupportFile' then
        if v ~= nil then write = true end
      elseif lower == 'setmask' then
        if v and v ~= 0 then write = true end
      elseif lower == 'val' and definition.name:match('^GetSetRepeat') then
        if v and v >= 0 then write = true end
      end
    end
  end

  if definition.name == 'TrackFX_GetNamedConfigParm' or definition.name == 'TakeFX_GetNamedConfigParm' then
    local key = args[3]
    if key == 'container_map.add'
      or key:match('^container_map%.add%.')
      or key:match('^param%.%d+%.container_map%.delete$')
    then
      write = true
    end
  end

  if definition.name == 'Track_GetPeakHoldDB' and args[3] == true then
    write = true
  end
  if definition.name == 'TimeMap_GetMetronomePattern'
    and type(args[3]) == 'string'
    and args[3]:sub(1, 4) == 'SET:'
  then
    write = true
  end
  if definition.name == 'GetMediaItemTakeInfo_Value' and type(call.args[2]) == 'string' then
    local field = call.args[2]
    if field == 'IP_SPECEDIT:ADD'
      or field == 'IP_SPECEDIT:SORT'
      or field:match('^IP_SPECEDIT:DELETE:')
      or field:match('^I_SPECEDIT:%d+:TOPFREQ_ADD:')
      or field:match('^I_SPECEDIT:%d+:TOPFREQ_DEL:')
      or field:match('^I_SPECEDIT:%d+:BOTFREQ_ADD:')
      or field:match('^I_SPECEDIT:%d+:BOTFREQ_DEL:')
    then
      write = true
    end
  end

  return write, screen
end

function M.validate_safety(r, proj, host, common, call, definition, args, write)
  if definition.name == 'ReaScriptError' then
    assert(not tostring(args[1]):match('^!'), 'ReaScriptError with a leading ! would stop the bridge')
  end

  if definition.name == 'JS_WindowMessage_Post' or definition.name == 'JS_WindowMessage_Send' then
    check_window_message_guard(r, host, args)
  end

  local surface = common.SURFACE_CHANGES[definition.name]
  if surface then
    assert(args[1] ~= r.GetMasterTrack(proj), 'Normal track GUID required')
    assert(
      args[#call.args] == false and (not surface.continuous or args[3] == false),
      'Use absolute mode and disable selection ganging'
    )
    assert(
      args[2] >= (surface.min or 0) and (not surface.max or args[2] <= surface.max),
      'Invalid control surface value'
    )
  end

  if definition.name == 'TrackFX_AddByName' or definition.name == 'TakeFX_AddByName' then
    assert(
      args[2]:upper() ~= 'FXADD' and not args[2]:upper():match('^FXADD:'),
      'FX browser selection is not an explicit plugin identity'
    )
  end

  if definition.name == 'GetSetProjectInfo_String' then
    assert(
      call.args[2] ~= 'RENDER_STATS' and call.args[2] ~= 'RENDER_STATS_SUMMARY',
      'Unguarded render statistics can open a prompt; use files.get_render_statistics, files.measure_render_loudness or files.render_start with collectStatistics'
    )
  end

  if definition.name == 'CalcMediaSrcLoudness' then
    error(
      'Unguarded CalcMediaSrcLoudness opens a modal dry-run statistics window; use files.analyze_audio_file or files.measure_render_loudness'
    )
  end

  if not write then return end

  if definition.name:match('^TrackFX_') or definition.name == 'TakeFX_CopyToTrack' then
    local master = r.GetMasterTrack(proj)
    local function is_monitor(track, fxIdx)
      return track == master and type(fxIdx) == 'number' and (fxIdx & 0x1000000) ~= 0
    end
    local sourceMutation = is_monitor(args[1], args[2])
      and not (definition.name:find('_CopyTo', 1, true) and args[5] == false)
    local destMutation = (definition.name == 'TrackFX_CopyToTrack' or definition.name == 'TakeFX_CopyToTrack')
      and is_monitor(args[3], args[4])
    assert(
      not (definition.name == 'TrackFX_AddByName' and args[1] == master and args[3] == true)
        and not sourceMutation
        and not destMutation,
      'Global monitoring FX need a dedicated restore-capable operation; project undo does not cover them'
    )
  end

  if definition.name == 'TrackFX_SetNamedConfigParm' or definition.name == 'TakeFX_SetNamedConfigParm' then
    assert(
      args[3] ~= 'vst_chunk' and args[3] ~= 'vst_chunk_program' and args[3] ~= 'clap_chunk',
      'Raw plugin state requires an inspected dedicated recall operation'
    )
  end

  if definition.name == 'SetMediaTrackInfo_Value' then
    local key = args[2]
    assert(
      args[1] ~= r.GetMasterTrack(proj) or (key ~= 'B_SHOWINTCP' and key ~= 'B_SHOWINMIXER'),
      'Use SetMasterTrackVisibility for the master'
    )
    if key == 'I_NCHAN' then
      assert(args[3] % 2 == 0 and args[3] >= 2 and args[3] <= 128, 'Track channel count must be even, 2..128')
    end
  end

  if definition.name == 'GetSetProjectInfo' then
    local field = args[2]
    assert(
      field ~= 'PROJECT_TIMEBASE'
        and field ~= 'PROJECT_TIMEBASE_FLAGS'
        and not field:match('^ARRANGE_')
        and not field:match('^RULER_LANE_VISIBLE:'),
      'Read-only project field; use its specific setting/view operation'
    )
  end

  for i, param in ipairs(definition.parameters) do
    if (param.name == 'parmname' or param.name == 'desc' or param.name == 'parameterName')
      and type(call.args[i]) == 'string'
    then
      local field = call.args[i]
      assert(
        field ~= 'GUID'
          and field ~= 'DIRTY'
          and field ~= 'READONLY'
          and not field:match('^P_SOURCE')
          and not field:match('^P_TRACK')
          and not field:match('^P_ITEM'),
        'Pointer/identity fields cannot be written'
      )
      if definition.name:match('^Set.*Info_Value$') then
        assert(not field:match('^P_'), 'Pointer-valued fields cannot be set as numeric data')
      end
    end
  end
end

function M.is_audio_edit(r, common, definition, args, write)
  if not write then return false end
  local name = definition.name
  local audio = (definition.audioEdit or common.SURFACE_CHANGES[name]) and true or false
  if name == 'SetActiveTake' then
    local old = r.GetActiveTake(r.GetMediaItemTake_Item(args[1]))
    audio = not r.TakeIsMIDI(args[1]) or r.TakeFX_GetCount(args[1]) > 0
      or (old ~= nil and (not r.TakeIsMIDI(old) or r.TakeFX_GetCount(old) > 0))
  elseif name == 'SetTakeStretchMarker'
    or name == 'SetTakeStretchMarkerSlope'
    or name == 'DeleteTakeStretchMarkers'
  then
    audio = not r.TakeIsMIDI(args[1])
  elseif name == 'SetMediaItemTakeInfo_Value' and args[2] == 'D_STARTOFFS' then
    audio = not r.TakeIsMIDI(args[1]) or r.TakeFX_GetCount(args[1]) > 0
  end
  return audio
end

return M
