-- Post-call readback verification, return serialization, and deferred sorting for native_api.

local M = {}

local NUMERIC_GETTERS = {
  SetMediaTrackInfo_Value = 'GetMediaTrackInfo_Value',
  SetMediaItemInfo_Value = 'GetMediaItemInfo_Value',
  SetMediaItemTakeInfo_Value = 'GetMediaItemTakeInfo_Value',
  SetTrackSendInfo_Value = 'GetTrackSendInfo_Value',
  SetRegionOrMarkerInfo_Value = 'GetRegionOrMarkerInfo_Value',
}

local NEGATIVE_FAILURE_APIS = {
  TrackFX_AddByName = true,
  TakeFX_AddByName = true,
  CreateTrackSend = true,
  InsertAutomationItem = true,
  SetTakeStretchMarker = true,
  AddProjectMarker = true,
  AddProjectMarker2 = true,
  SetTrackUIInputMonitor = true,
  SetTrackUIMute = true,
  SetTrackUIPolarity = true,
  SetTrackUIRecArm = true,
  SetTrackUISolo = true,
}

local OBJECT_RETURN_TYPES = {
  MediaTrack = true,
  MediaItem = true,
  MediaItem_Take = true,
  TrackEnvelope = true,
  ProjectMarker = true,
}

function M.track_deferred_ops(r, definition, args, callWrites, post)
  if not callWrites then return end
  local name = definition.name

  if name == 'SetMediaTrackInfo_Value' and args[2] == 'I_FREEMODE' then
    post.timelineRefresh = true
  end
  if name == 'MIDI_DisableSort' then
    post.midiSort[args[1]] = true
  elseif name == 'MIDI_Sort' then
    post.midiSort[args[1]] = nil
  end

  for k, param in ipairs(definition.parameters) do
    local lower = param.name:lower()
    if (lower == 'nosortin' or lower == 'nosort') and args[k] == true then
      if name:match('^MIDI_') then
        post.midiSort[args[1]] = true
      elseif name:find('EnvelopePoint', 1, true) then
        local ai = name:match('Ex$') and args[2] or -1
        post.envelopeSort[args[1]] = post.envelopeSort[args[1]] or {}
        post.envelopeSort[args[1]][ai] = true
      end
    end
  end

  if name == 'SetProjectMarkerByIndex2' and (args[9] & 2) ~= 0 then
    post.markerSort = args[2] >= 0
  end
  if (name == 'GetMediaItemTakeInfo_Value' or name == 'SetMediaItemTakeInfo_Value')
    and args[2]:find('SPECEDIT:', 1, true)
  then
    post.spectralSort[args[1]] = args[2] ~= 'IP_SPECEDIT:SORT'
  end
  if name == 'TrackFX_SetNamedConfigParm' or name == 'TakeFX_SetNamedConfigParm' then
    local key = args[3]
    local prefix = name:match('^(.-)_')
    local id = tostring(args[1]) .. ':' .. args[2] .. ':' .. prefix
    if key == 'DONE' then
      post.fxDone[id] = nil
    elseif key:match('^ITEM%d+$') or key == 'FILE' or key:match('^[+%-]?FILE%d*$') or key == '-FILE*' then
      post.fxDone[id] = {
        prefix = prefix,
        object = args[1],
        fx = args[2],
        guid = r[prefix .. '_GetFXGUID'](args[1], args[2]),
      }
    end
  end
end

function M.verify_write_result(r, proj, common, call, definition, args, values, callWrites, post)
  local readback
  if callWrites then
    local getter = NUMERIC_GETTERS[definition.name]
    if getter then
      local readArgs = { table.unpack(args, 1, #call.args - 1) }
      readback = r[getter](table.unpack(readArgs))
      local wanted = args[#call.args]
      if not (definition.name == 'SetRegionOrMarkerInfo_Value' and args[3] == 'I_LANENUMBER') then
        assert(
          type(readback) == 'number'
            and math.abs(readback - wanted) <= 1e-7 * math.max(1, math.abs(wanted)),
          'Numeric field readback differs for ' .. definition.name
        )
      end
    end
  end

  local surface = common.SURFACE_CHANGES[definition.name]
  if surface then
    readback = r.GetMediaTrackInfo_Value(args[1], surface.field)
    local checked = definition.name == 'CSurf_OnSoloChangeEx' and (readback ~= 0 and 1 or 0) or readback
    assert(
      math.abs(checked - args[2]) <= 1e-6 * math.max(1, math.abs(args[2])),
      'Track control surface readback differs'
    )
  end

  if callWrites and not surface
    and definition.name ~= 'Loop_OnArrow'
    and definition.name ~= 'UpdateItemLanes'
    and definition.returns[1] and definition.returns[1].type == 'boolean'
  then
    assert(values[1] ~= false, 'Official API rejected ' .. definition.name)
  end

  if callWrites then
    if NEGATIVE_FAILURE_APIS[definition.name] then
      assert(type(values[1]) == 'number' and values[1] >= 0, 'Official API failed ' .. definition.name)
    end
    local first = definition.returns[1]
    if first and OBJECT_RETURN_TYPES[first.type] then
      assert(values[1], 'Official API returned no object: ' .. definition.name)
    end
    if definition.name == 'InsertTrackAtIndex' or definition.name == 'InsertTrackInProject' then
      local index = definition.name == 'InsertTrackAtIndex' and args[1] or args[2]
      local tr = assert(r.GetTrack(proj, index), 'Added track missing')
      post.zoomTouched = true
      common.set_small_zoom(r)
      r.SetMediaTrackInfo_Value(tr, 'I_HEIGHTOVERRIDE', 0)
      r.SetMediaTrackInfo_Value(tr, 'B_HEIGHTLOCK', 0)
    end
  end

  return readback
end

function M.serialize_returns(r, proj, common, resolve, call, definition, args, values, callIndex, handles)
  local out = {}
  for n = 1, values.n do
    local value = values[n]
    local meta = definition.returns[n] or {}
    local row = { index = n, name = meta.name or '', type = meta.type or type(value) }

    if type(value) == 'userdata' then
      if meta.type == 'number' or meta.type == 'integer' then
        local actual
        for _, kind in ipairs({ 'MediaTrack', 'MediaItem', 'MediaItem_Take', 'TrackEnvelope' }) do
          if r.ValidatePtr2(proj, value, kind .. '*') then
            actual = kind
            break
          end
        end
        assert(actual, 'Unsupported pointer-valued numeric field')
        meta = { type = actual, name = meta.name }
        row.type = actual
      end

      if resolve.HANDLE_TYPES[meta.type] then
        handles[callIndex] = handles[callIndex] or {}
        handles[callIndex][n] = { value = value, kind = meta.handleType or meta.type }
        row.value = { type = 'handle', call = callIndex, index = n }
        row.type = 'handle'
        row.handleType = meta.handleType or meta.type
      elseif meta.type == 'HWND' then
        assert(r.APIExists('JS_Window_AddressFromHandle'), 'js_ReaScriptAPI is not available')
        row.value = r.JS_Window_AddressFromHandle(value)
        row.type = 'HWND'
      elseif meta.type == 'ReaProject' then
        assert(value == proj, 'API returned another project; select projects with ops.project')
        row.value = { type = 'ReaProject' }
      else
        assert(OBJECT_RETURN_TYPES[meta.type], 'Unsupported returned handle')
        row.value = { type = meta.type, guid = resolve.guid(r, proj, meta.type, value) }
        if meta.type == 'TrackEnvelope'
          and definition.name == 'GetTrackSendInfo_Value'
          and resolve.SEND_ENVELOPE_KEYS[args[4]]
        then
          row.value.send = {
            trackGuid = r.GetTrackGUID(args[1]),
            category = args[2],
            index = args[3],
            field = args[4],
            peer = resolve.send_peer(r, proj, args[1], args[2], args[3]),
          }
        end
      end
    elseif type(value) == 'string'
      and ((definition.name:match('^MIDI_') and (meta.name == 'buf' or meta.name == 'msg' or meta.name == 'bytestr'))
        or utf8.len(value) == nil)
    then
      row.value = { encoding = 'base64', data = common.b64encode(value) }
    elseif value == nil then
      row.isNull = true
    elseif type(value) == 'number' then
      if value == value and math.abs(value) < math.huge then
        row.value = value
      else
        row.nonFinite = tostring(value)
      end
    else
      row.value = value
    end

    out[#out + 1] = row
  end

  if call.arrays then
    for k, entry in pairs(call.arrays) do
      out[#out + 1] = { index = values.n + k, name = entry.name, type = 'array', value = entry.array.table() }
    end
    call.arrays = nil
  end

  if call.expectedReturns then
    for n, expected in ipairs(call.expectedReturns) do
      assert(values[n] == expected, 'Readback differs for ' .. definition.name .. ' return ' .. n)
    end
  end

  return out
end

function M.flush_deferred_ops(r, proj, post)
  for take in pairs(post.midiSort) do
    if r.ValidatePtr2(proj, take, 'MediaItem_Take*') then
      r.MIDI_Sort(take)
    end
  end
  for env, items in pairs(post.envelopeSort) do
    if r.ValidatePtr2(proj, env, 'TrackEnvelope*') then
      for ai in pairs(items) do
        r.Envelope_SortPointsEx(env, ai)
      end
    end
  end
  if post.timelineRefresh then
    r.UpdateTimeline()
  end
  if post.markerSort then
    r.SetProjectMarkerByIndex2(proj, -1, false, 0, 0, 0, '', 0, 2)
  end
  for take, pending in pairs(post.spectralSort) do
    if pending and r.ValidatePtr2(proj, take, 'MediaItem_Take*') then
      r.GetMediaItemTakeInfo_Value(take, 'IP_SPECEDIT:SORT')
    end
  end
  for _, fx in pairs(post.fxDone) do
    assert(r[fx.prefix .. '_GetFXGUID'](fx.object, fx.fx) == fx.guid, 'FX order changed before DONE; split this batch')
    assert(r[fx.prefix .. '_SetNamedConfigParm'](fx.object, fx.fx, 'DONE', ''), 'Plugin commit failed')
  end
end

return M
