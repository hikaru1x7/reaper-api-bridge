-- Lua-side bridge handlers for native-bridge.py (Windows x64 C++ SDK, local OSC, audio/peaks/preview).

return function(common)
  local M = {}
  local NATIVE_NS = 'reaper_control_native'

  local function native_script(r, slot)
    local enabled, value = r.get_config_var_string('reascript')
    assert(
      enabled and tonumber(value) and (tonumber(value) & 1) == 1,
      'Enable Python in REAPER ReaScript preferences (C++ SDK bridge requires REAPER Python)'
    )
    local script = r.GetResourcePath() .. '/Scripts/reaper-control/native-bridge' .. (slot == 'a' and '' or '-' .. slot) .. '.py'
    assert(r.file_exists(script), 'native-bridge.py is not installed (run the REAPER API Bridge installer)')
    local id = r.AddRemoveReaScript(true, 0, script, false)
    assert(id > 0, 'Cannot register native-bridge.py')
    return id
  end

  local function native_slot(r)
    for _, slot in ipairs({ 'a', 'b' }) do
      if r.GetExtState(NATIVE_NS, 'busy_' .. slot) == '' then return slot end
    end
    return 'c'
  end

  local function native_call(r, kind, payload)
    local nonce = r.genGuid()
    r.DeleteExtState(NATIVE_NS, 'reply', false)
    r.SetExtState(NATIVE_NS, 'request', nonce .. '\n' .. kind .. '\n' .. (payload or ''), false)
    local ok, err = pcall(r.Main_OnCommand, native_script(r, native_slot(r)), 0)
    local reply = r.GetExtState(NATIVE_NS, 'reply')
    r.DeleteExtState(NATIVE_NS, 'reply', false)
    r.DeleteExtState(NATIVE_NS, 'request', false)
    assert(ok, err)
    assert(reply:sub(1, #nonce + 1) == nonce .. '\n', 'REAPER Python did not respond: ' .. r.GetExtState(NATIVE_NS, 'error'))
    local status, body = reply:sub(#nonce + 2):match('^(%a+)\n(.*)$')
    assert(status == 'ok', body or 'native-bridge.py failed')
    return body
  end

  function M.alternate_raw(p, host)
    local r = host.reaper
    local _, path, id = common.current(r)
    assert(path == p.expectedProject and id == p.expectedProjectId and r.GetAppVersion() == p.version, 'Project or REAPER version changed')
    local names = {}
    for _, key in ipairs(p.keys) do
      assert(type(key) == 'string' and key:match('^[%w_]+$') and #key <= 64, 'Invalid setting name')
      names[#names + 1] = key
    end
    local values = {}
    for line in (native_call(r, 'cfg_get', table.concat(names, '\t')) .. '\n'):gmatch('([^\n]*)\n') do
      local scope, raw = line:match('^(%a+)\t(%x*)$')
      values[#values + 1] = { scope = scope, raw = raw }
    end
    assert(#values == #names, 'Setting count mismatch')
    return { values = values }
  end

  function M.c_call(p, host)
    local r = host.reaper
    local proj, path, id = common.current(r)
    assert(path == p.expectedProject and id == p.expectedProjectId, 'Project changed')
    if p.expectedStateChangeCount then
      assert(r.GetProjectStateChangeCount(proj) == p.expectedStateChangeCount, 'Project changed since it was read')
    end
    local function address(ptr) return assert(tostring(ptr):match('(%x+)$'), 'Pointer address unavailable') end
    local function encode_object(a)
      if a.object == 'ReaProject' then return 'P:ReaProject*:' .. address(proj) end
      if a.object == 'PCM_source' then
        local take = assert(r.GetMediaItemTakeByGUID(proj, a.takeGuid), 'Take GUID missing')
        return 'P:PCM_source*:' .. address(assert(r.GetMediaItemTake_Source(take), 'Take has no source'))
      end
      if a.object == 'MediaItem_Take' then
        return 'P:MediaItem_Take*:' .. address(assert(r.GetMediaItemTakeByGUID(proj, a.guid), 'Take GUID missing'))
      end
      if a.object == 'MediaItem' then
        for i = 0, r.CountMediaItems(proj) - 1 do
          local item = r.GetMediaItem(proj, i)
          local _, g = r.GetSetMediaItemInfo_String(item, 'GUID', '', false)
          if g == a.guid then return 'P:MediaItem*:' .. address(item) end
        end
        error('Item GUID missing')
      end
      if a.object == 'MediaTrack' then
        for t = -1, r.CountTracks(proj) - 1 do
          local track = t == -1 and r.GetMasterTrack(proj) or r.GetTrack(proj, t)
          if r.GetTrackGUID(track) == a.guid then return 'P:MediaTrack*:' .. address(track) end
        end
        error('Track GUID missing')
      end
      error('Unsupported object')
    end

    local lines = {}
    for _, call in ipairs(p.calls) do
      local fields = { call.name, call.ret }
      for _, a in ipairs(call.args) do
        if type(a) == 'string' then
          fields[#fields + 1] = a
        elseif a.object then
          fields[#fields + 1] = encode_object(a)
        else
          error('Unsupported argument')
        end
      end
      lines[#lines + 1] = table.concat(fields, '\t')
    end

    local request = table.concat(lines, '\n')
    local before = r.GetProjectStateChangeCount(proj)
    local status, output = native_call(r, 'ccall', request):match('^(%-?%d+)\n(.*)$')
    status = tonumber(status)
    if p.write then r.UpdateArrange() end
    return {
      status = status,
      output = output,
      stateChangeCountBefore = before,
      stateChangeCount = r.GetProjectStateChangeCount(proj),
    }
  end

  function M.osc_local(p, host)
    local r = host.reaper
    local proj, path, id = common.current(r)
    assert(path == p.expectedProject and id == p.expectedProjectId, 'Project changed')
    local wait = math.floor(tonumber(p.waitMs) or 600)
    assert(wait >= 0 and wait <= 3000, 'waitMs out of range')
    local fields = { p.send and '0' or '1', tostring(wait) }
    if p.send then
      assert(r.GetProjectStateChangeCount(proj) == p.expectedStateChangeCount, 'Project changed since it was read')
      assert(type(p.send.address) == 'string' and p.send.address:match('^/[%w_/%+%.%-]+$') and #p.send.address <= 200, 'Invalid OSC address')
      assert(type(p.send.tags) == 'string' and p.send.tags:match('^[ifs]$') and type(p.send.value) == 'string' and not p.send.value:find('[\t\r\n]'), 'One typed OSC value required')
      fields[#fields + 1] = p.send.address
      fields[#fields + 1] = p.send.tags
      fields[#fields + 1] = p.send.value
    end
    local sent, output = native_call(r, 'osc', table.concat(fields, '\t')):match('^(%d*)\n(.*)$')
    if p.send then r.UpdateArrange() end
    return {
      output = output,
      sentStateChangeCount = tonumber(sent),
      stateChangeCount = r.GetProjectStateChangeCount(proj),
    }
  end

  function M.bridge_request(p, host)
    local r = host.reaper
    local _, path, id = common.current(r)
    assert(path == p.expectedProject and id == p.expectedProjectId, 'Project changed')
    assert(type(p.request) == 'string' and #p.request < 4096 and not p.request:find('[\r\n]'), 'Invalid request')
    local kind = ({
      MCP_Preview = 'preview',
      MCP_Peaks = 'peaks',
      MCP_AudioHook = 'audio',
      MCP_Internal = 'internal',
    })[p.api]
    assert(kind, 'Unknown bridge request')
    local status, output = native_call(r, kind, p.request):match('^(%-?%d+)\n(.*)$')
    return { status = tonumber(status), output = output }
  end

  return M
end
