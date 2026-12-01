-- Object reference resolution and typed argument coercion for native_api.

local M = {}

M.SEND_ENVELOPE_KEYS = {
  ['P_ENV:<VOLENV'] = true,
  ['P_ENV:<PANENV'] = true,
  ['P_ENV:<MUTEENV'] = true,
}

M.HANDLE_TYPES = {
  handle = true,
  PCM_source = true,
  AudioAccessor = true,
  joystick_device = true,
}

function M.guid(r, proj, kind, ptr)
  if kind == 'MediaTrack' then
    return r.GetTrackGUID(ptr)
  elseif kind == 'MediaItem' then
    local _, v = r.GetSetMediaItemInfo_String(ptr, 'GUID', '', false)
    return v
  elseif kind == 'MediaItem_Take' then
    local _, v = r.GetSetMediaItemTakeInfo_String(ptr, 'GUID', '', false)
    return v
  elseif kind == 'ProjectMarker' then
    local _, v = r.GetSetRegionOrMarkerInfo_String(proj, ptr, 'GUID', '', false)
    return v
  elseif kind == 'TrackEnvelope' then
    local _, v = r.GetSetEnvelopeInfo_String(ptr, 'GUID', '', false)
    return v
  end
end

function M.send_peer(r, proj, track, category, index)
  if category == 1 then
    return tostring(r.GetTrackSendInfo_Value(track, category, index, 'I_DSTCHAN'))
  end
  local key = category == 0 and 'P_DESTTRACK' or 'P_SRCTRACK'
  local peer = r.GetTrackSendInfo_Value(track, category, index, key)
  assert(type(peer) == 'userdata' and r.ValidatePtr2(proj, peer, 'MediaTrack*'), 'Send endpoint no longer exists')
  return r.GetTrackGUID(peer)
end

function M.resolve_ref(r, proj, kind, v)
  assert(type(v) == 'table' and v.type == kind, 'Expected typed ' .. kind .. ' reference')
  if kind == 'ReaProject' then
    assert(v.guid == nil, 'ReaProject means the explicitly expected current project, not a GUID')
    return proj
  end
  assert(type(v.guid) == 'string' and v.guid ~= '', 'Stable GUID required')

  if v.send then
    local locator = v.send
    assert(kind == 'TrackEnvelope' and M.SEND_ENVELOPE_KEYS[locator.field], 'Invalid send envelope reference')
    assert(locator.category == -1 or locator.category == 0 or locator.category == 1, 'Invalid send category')
    local owner = M.resolve_ref(r, proj, 'MediaTrack', { type = 'MediaTrack', guid = locator.trackGuid })
    assert(
      locator.index >= 0
        and locator.index < r.GetTrackNumSends(owner, locator.category)
        and M.send_peer(r, proj, owner, locator.category, locator.index) == locator.peer,
      'Send endpoint or index changed'
    )
    local env = r.GetTrackSendInfo_Value(owner, locator.category, locator.index, locator.field)
    assert(
      type(env) == 'userdata'
        and r.ValidatePtr2(proj, env, 'TrackEnvelope*')
        and M.guid(r, proj, kind, env) == v.guid,
      'Send envelope GUID changed'
    )
    return env
  end

  if kind == 'ProjectMarker' then
    return assert(r.GetRegionOrMarker(proj, -1, v.guid), 'Marker GUID no longer exists')
  end

  for t = -1, r.CountTracks(proj) - 1 do
    local track = t == -1 and r.GetMasterTrack(proj) or r.GetTrack(proj, t)
    if kind == 'MediaTrack' and r.GetTrackGUID(track) == v.guid then
      return track
    end
    if kind == 'TrackEnvelope' then
      for e = 0, r.CountTrackEnvelopes(track) - 1 do
        local env = r.GetTrackEnvelope(track, e)
        if M.guid(r, proj, kind, env) == v.guid then return env end
      end
    end
    if t >= 0 and kind ~= 'MediaTrack' then
      for i = 0, r.CountTrackMediaItems(track) - 1 do
        local item = r.GetTrackMediaItem(track, i)
        if kind == 'MediaItem' and M.guid(r, proj, kind, item) == v.guid then
          return item
        end
        for k = 0, r.CountTakes(item) - 1 do
          local take = r.GetTake(item, k)
          if kind == 'MediaItem_Take' and M.guid(r, proj, kind, take) == v.guid then
            return take
          end
          if kind == 'TrackEnvelope' then
            for e = 0, r.CountTakeEnvelopes(take) - 1 do
              local env = r.GetTakeEnvelope(take, e)
              if M.guid(r, proj, kind, env) == v.guid then return env end
            end
          end
        end
      end
    end
  end

  error('Target GUID no longer exists: ' .. v.guid)
end

local function resolve_fx_address(r, proj, common, definition, args, param, idx, v)
  assert(
    (definition.name:match('^TrackFX_') or definition.name:match('^TakeFX_'))
      and (idx == 2 or param.name == 'dest_fx'),
    'FX GUID reference only applies to a documented FX address'
  )
  local ownerIndex = param.name == 'dest_fx' and 3 or 1
  local obj = args[ownerIndex]
  local ownerType = definition.parameters[ownerIndex].type
  assert(obj and (ownerType == 'MediaTrack' or ownerType == 'MediaItem_Take'), 'FX owner missing')
  local prefix = ownerType == 'MediaTrack' and 'TrackFX' or 'TakeFX'
  local address
  for _, fx in ipairs(common.fx_entries(r, obj, prefix, obj == r.GetMasterTrack(proj))) do
    if fx.fxGuid == v.guid then
      assert(address == nil, 'Duplicate FX GUID')
      address = fx.address
    end
  end
  assert(address ~= nil, 'FX GUID no longer exists: ' .. v.guid)
  return address
end

local function validate_midi_events(raw)
  local pos = 1
  while pos <= #raw do
    assert(#raw - pos + 1 >= 9, 'Truncated MIDI event header')
    local _, _, len, nextPos = string.unpack('<i4BI4', raw, pos)
    assert(len <= #raw - nextPos + 1, 'Truncated MIDI event message')
    pos = nextPos + len
  end
end

function M.coerce_args(r, proj, common, call, definition, handles, executing)
  assert(
    call['function'] == definition.name
      and definition.route == 'typed_headless'
      and definition.tier ~= 'denied',
    'Invalid native registration'
  )
  assert(r.APIExists(definition.name), 'API unavailable in this REAPER version')
  assert(#call.args <= #definition.parameters, 'Too many API arguments')

  local args = {}
  for i, param in ipairs(definition.parameters) do
    local v = call.args[i]
    local kind = param.type
    if type(v) == 'table' and getmetatable(v) and getmetatable(v).__json_null then
      v = nil
    end

    if v == nil then
      local nullable = (definition.name == 'CreateTrackSend' and i == 2)
        or (definition.name == 'GetAllProjectPlayStates' and i == 1)
      assert(param.optional or nullable, 'Missing argument: ' .. param.name)
      if definition.name == 'GetAllProjectPlayStates' and i == 1 then
        args[i] = 0
      end
    elseif kind == 'integer' or kind == 'number' then
      if type(v) == 'table' and v.type == 'FX' then
        args[i] = resolve_fx_address(r, proj, common, definition, args, param, i, v)
      else
        assert(type(v) == 'number' and v == v and math.abs(v) < math.huge, 'Finite number required: ' .. param.name)
        if kind == 'integer' then
          assert(v % 1 == 0 and math.abs(v) <= 9007199254740991, 'Integer required')
        end
        args[i] = v
      end
    elseif kind == 'string' then
      if type(v) == 'table' and v.encoding == 'base64' then
        assert(
          param.name == 'bytestr'
            or definition.library == 'js_ReaScriptAPI'
            or (definition.name:match('^MIDI_') and (param.name == 'buf' or param.name == 'msg')),
          'Binary input is only accepted for documented MIDI byte buffers and js_ReaScriptAPI buffers'
        )
        args[i] = common.b64decode(v.data)
        if definition.name == 'MIDI_SetAllEvts' then
          validate_midi_events(args[i])
        end
      else
        assert(
          type(v) == 'string' and not v:find('%z'),
          'NUL-free string required; use documented binary MIDI encoding for byte buffers: ' .. param.name
        )
        args[i] = v
      end
    elseif kind == 'boolean' then
      assert(type(v) == 'boolean', 'Boolean required: ' .. param.name)
      args[i] = v
    elseif kind == 'HWND' then
      if type(v) == 'string' and v:match('^0x%x+$') then
        v = tonumber(v)
      end
      assert(type(v) == 'number' and v > 0 and v % 1 == 0, 'Window address (number) required: ' .. param.name)
      assert(
        r.APIExists('JS_Window_HandleFromAddress') and r.APIExists('JS_Window_IsWindow'),
        'js_ReaScriptAPI is not available'
      )
      local handle = r.JS_Window_HandleFromAddress(v)
      assert(handle and r.JS_Window_IsWindow(handle), 'Window no longer exists: list the windows again')
      args[i] = handle
    elseif M.HANDLE_TYPES[kind] then
      assert(
        type(v) == 'table' and v.type == 'handle' and math.type(v.call) == 'integer' and v.call >= 1,
        'Pass the handle an earlier call of this batch returned, as {type:"handle",call:N,index:M}: ' .. param.name
      )
      if executing then
        local h = handles[v.call] and handles[v.call][v.index or 1]
        assert(h, 'No handle was returned by call ' .. v.call .. ' at return ' .. (v.index or 1))
        local want = param.handleType or kind
        assert(
          want == 'void' or h.kind == 'void' or h.kind == want,
          'This handle is a ' .. h.kind .. ', but ' .. param.name .. ' takes a ' .. want
        )
        args[i] = h.value
      end
    elseif kind == 'array' then
      assert(
        type(v) == 'table' and v.type == 'array',
        'Pass a number array as {type:"array",size:N} (zeros) or {type:"array",values:[...]}: ' .. param.name
      )
      local arr
      if v.values then
        assert(type(v.values) == 'table' and #v.values >= 1 and #v.values <= 65536, '1 to 65536 values')
        arr = r.new_array(v.values)
      else
        assert(math.type(v.size) == 'integer' and v.size >= 1 and v.size <= 65536, 'size 1 to 65536')
        arr = r.new_array(v.size)
        arr.clear()
      end
      args[i] = arr
      call.arrays = call.arrays or {}
      call.arrays[i] = { name = param.name, array = arr }
    elseif kind == 'identifier' then
      error('This argument only accepts null: ' .. param.name)
    else
      args[i] = M.resolve_ref(r, proj, kind, v)
    end
  end

  return args
end

return M
