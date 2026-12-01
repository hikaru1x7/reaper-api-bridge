-- Narrow native metadata edits. Formats verified on REAPER 7.x projects.

local M = {}

local function current(r, p, write)
  local proj, path = r.EnumProjects(-1, '')
  assert(path == p.expectedProject and tostring(proj) == p.expectedProjectId, 'Project changed')
  assert(r.GetAllProjectPlayStates(0) == 0, 'Stop all transports first')
  if write or p.expectedStateChangeCount ~= nil then
    assert(p.expectedStateChangeCount == r.GetProjectStateChangeCount(proj), 'Project changed since inspection')
  end
  if write then
    assert(
      r.GetAppVersion():match('^7%.'),
      'REAPER 7.x is required for native metadata encoding'
    )
  end
  return proj, path
end

local function item(r, proj, guid)
  for i = 0, r.CountMediaItems(proj) - 1 do
    local it = r.GetMediaItem(proj, i)
    local _, g = r.GetSetMediaItemInfo_String(it, 'GUID', '', false)
    if g == guid then return it end
  end
  error('Item GUID missing')
end

local function track(r, proj, guid)
  for i = 0, r.CountTracks(proj) - 1 do
    local t = r.GetTrack(proj, i)
    if r.GetTrackGUID(t) == guid then return t end
  end
  error('Regular track GUID missing')
end

local function chunk(r, obj, kind)
  local ok, s
  if kind == 'item' then
    ok, s = r.GetItemStateChunk(obj, '', false)
  else
    ok, s = r.GetTrackStateChunk(obj, '', false)
  end
  assert(ok, 'Cannot read native state')
  return s
end

local function noTakeFX(r, it)
  for k = 0, r.CountTakes(it) - 1 do
    local t = r.GetTake(it, k)
    assert(
      not t or r.TakeFX_GetCount(t) == 0,
      'Live metadata edits with take FX are not supported; use project_metadata update_file while closed'
    )
  end
end

local function setchunk(r, obj, kind, s)
  if kind == 'item' then
    return r.SetItemStateChunk(obj, s, false)
  else
    return r.SetTrackStateChunk(obj, s, false)
  end
end

local function quote(s)
  assert(type(s) == 'string' and not s:find('[\r\n%z]'), 'Invalid native string')
  for _, q in ipairs({ '"', "'", '`' }) do
    if not s:find(q, 1, true) then
      return q .. s .. q
    end
  end
  error('String contains every native quote delimiter')
end

local function unquote(s)
  s = s:match('^%s*(.-)%s*$')
  local q = s:sub(1, 1)
  if q == '"' or q == "'" or q == '`' then
    assert(s:sub(-1) == q, 'Malformed native quoted value')
    return s:sub(2, -2)
  end
  assert(not s:find('%s'), 'Malformed unquoted value')
  return s
end

local function rows(s)
  local out = {}
  local depth = 0
  local pos = 1
  while pos <= #s do
    local at = s:find('\n', pos, true)
    local finish = at or #s
    local raw = s:sub(pos, finish)
    local text = raw:gsub('[\r\n]+$', ''):match('^%s*(.-)%s*$')
    out[#out + 1] = { raw = raw, text = text, depth = depth }
    if text:sub(1, 1) == '<' then
      depth = depth + 1
    elseif text == '>' then
      depth = depth - 1
    end
    assert(depth >= 0, 'Malformed state nesting')
    pos = finish + 1
  end
  assert(depth == 0, 'Unbalanced native state')
  return out
end

local function editrow(s, predicate, replacement)
  local list = rows(s)
  local out = {}
  local found = 0
  local eol = s:find('\r\n', 1, true) and '\r\n' or '\n'
  local indent = ''
  for _, row in ipairs(list) do
    if row.depth == 1 and row.text ~= '>' and row.text ~= '' then
      indent = row.raw:match('^([ \t]*)') or ''
      break
    end
  end
  for _, row in ipairs(list) do
    if row.depth == 1 and predicate(row.text) then
      found = found + 1
      if replacement then
        out[#out + 1] = indent .. replacement .. eol
      end
    else
      out[#out + 1] = row.raw
    end
  end
  assert(found <= 1, 'Ambiguous duplicate native field')
  if found == 0 and replacement then
    table.insert(out, 2, indent .. replacement .. eol)
  end
  return table.concat(out)
end

local function ruler(s)
  local result = { mode = 0, numerator = 0, denominator = 0 }
  local count = 0
  for _, row in ipairs(rows(s)) do
    if row.depth == 1 and row.text:match('^ITEMRULER%s') then
      local a, b, c = row.text:match('^ITEMRULER%s+(%d+)%s+(%d+)%s+(%d+)$')
      assert(a, 'Unknown ITEMRULER format')
      count = count + 1
      result = {
        mode = tonumber(a),
        numerator = tonumber(b),
        denominator = tonumber(c)
      }
    end
  end
  assert(count <= 1, 'Duplicate ruler state')
  return result
end

local controls = {
  volume = 0,
  pan = 1,
  mute = 2,
  solo = 3,
  fx_bypass = 4,
  record_arm = 5,
  width = 6
}

local function learns(s)
  local out = {}
  for _, row in ipairs(rows(s)) do
    if row.depth == 1 and row.text:match('^LEARN%s') then
      local a, b, c, d = row.text:match('^LEARN%s+(%d+)%s+(%d+)%s+(%d+)%s+(.+)$')
      assert(a, 'Unknown track LEARN format')
      a = tonumber(a)
      assert(not out[a], 'Duplicate track learn control')
      local packed = tonumber(b)
      local flags = tonumber(c)
      local osc = unquote(d)
      out[a] = {
        controlId = a,
        packed = packed,
        midi1 = packed & 255,
        midi2 = (packed >> 8) & 255,
        mode = packed >> 16,
        flags = flags,
        selectedTrackOnly = flags & 1 ~= 0,
        softTakeover = flags & 2 ~= 0,
        osc = osc,
        unassigned = (packed & 65535) == 0 and osc == ''
      }
    end
  end
  return out
end

local function apply(r, proj, obj, kind, before, after, label, check)
  if before == after then return false end
  local undoLabel = label .. ' ' .. r.time_precise()
  r.Undo_BeginBlock2(proj)
  local ok, err = pcall(function()
    assert(setchunk(r, obj, kind, after), 'Native state write rejected')
    check(chunk(r, obj, kind))
  end)

  local restored = true
  if not ok then
    local success, result = pcall(setchunk, r, obj, kind, before)
    restored = success and result == true and chunk(r, obj, kind) == before
  end
  r.UpdateArrange()
  r.Undo_EndBlock2(proj, undoLabel, -1)
  if not ok then
    error(tostring(err) .. '; originalStateReapplied=' .. tostring(restored))
  end
  return true
end

M.parent_time_display = function(p, h)
  local r = h.reaper
  local proj = current(r, p, p.action == 'set')
  local ok, raw = r.get_config_var_string('projtimemodeflags')
  assert(ok and tonumber(raw), 'Project time flags unavailable')
  local flags = math.tointeger(tonumber(raw))
  local enabled = (flags & 1) ~= 0
  if p.action == 'get' then
    return {
      enabled = enabled,
      flags = flags,
      nativeToggle = r.GetToggleCommandStateEx(0, 43699),
      stateChangeCount = r.GetProjectStateChangeCount(proj)
    }
  end

  assert(p.expected == enabled, 'Parent time display changed')
  local next = p.enabled and (flags | 1) or (flags & (~1))
  if next == flags then
    return { changed = false, enabled = enabled, flags = flags }
  end

  local changed, err = pcall(function()
    assert(r.set_config_var_string('projtimemodeflags', tostring(next), 0) ~= 0, 'Native project flags write failed')
    local valid, value = r.get_config_var_string('projtimemodeflags')
    assert(valid and tonumber(value) == next, 'Project flags readback differs')
    r.MarkProjectDirty(proj)
    r.UpdateTimeline()
    assert(r.GetToggleCommandStateEx(0, 43699) == (p.enabled and 1 or 0), 'Native parent-time toggle differs')
  end)

  if not changed then
    local restoreOK, restoreError = pcall(function()
      assert(r.set_config_var_string('projtimemodeflags', raw, 0) ~= 0, 'Flag restore write rejected')
      r.UpdateTimeline()
    end)
    local readOK, valid, value = pcall(r.get_config_var_string, 'projtimemodeflags')
    local toggleOK, toggle = pcall(r.GetToggleCommandStateEx, 0, 43699)
    local restored = readOK
      and valid
      and tonumber(value) == flags
      and toggleOK
      and toggle == (enabled and 1 or 0)
    error(
      tostring(err)
        .. '; flagsRestored=' .. tostring(restored)
        .. '; actualFlags=' .. tostring(readOK and valid and value or '<unavailable>')
        .. '; nativeToggle=' .. tostring(toggleOK and toggle or '<unavailable>')
        .. (restoreOK and '' or '; restoreError=' .. tostring(restoreError))
    )
  end

  return {
    changed = true,
    enabled = p.enabled,
    flags = next,
    stateChangeCount = r.GetProjectStateChangeCount(proj),
    guiInputOperations = 0
  }
end

M.item_ruler = function(p, h)
  local r = h.reaper
  local proj = current(r, p, p.action == 'set')
  local it = item(r, proj, p.itemGuid)
  local before = chunk(r, it, 'item')
  local old = ruler(before)
  if p.action == 'get' then
    return { ruler = old, stateChangeCount = r.GetProjectStateChangeCount(proj) }
  end

  noTakeFX(r, it)
  local value = {
    mode = p.mode or old.mode,
    numerator = old.numerator,
    denominator = old.denominator
  }
  if p.useProjectTimeSignature then
    value.numerator = 0
    value.denominator = 0
  elseif p.timeSignature then
    value.numerator = p.timeSignature.numerator
    value.denominator = p.timeSignature.denominator
  end

  assert(value.mode >= 0 and value.mode <= 8, 'Unsupported ruler mode')
  if p.dryRun then
    return { before = old, after = value, dryRun = true }
  end

  local predicate = function(line)
    return line:match('^ITEMRULER%s') ~= nil
  end
  local after = before
  if old.mode ~= value.mode or old.numerator ~= value.numerator or old.denominator ~= value.denominator then
    after = editrow(before, predicate, ('ITEMRULER %d %d %d'):format(value.mode, value.numerator, value.denominator))
  end

  local changed = apply(r, proj, it, 'item', before, after, 'MCP: native item ruler', function(s)
    local v = ruler(s)
    assert(
      v.mode == value.mode and v.numerator == value.numerator and v.denominator == value.denominator,
      'Ruler readback differs'
    )
    assert(editrow(s, predicate, nil) == editrow(before, predicate, nil), 'Unrelated item state changed')
  end)

  return {
    changed = changed,
    ruler = ruler(chunk(r, it, 'item')),
    stateChangeCount = r.GetProjectStateChangeCount(proj),
    guiInputOperations = 0
  }
end

M.track_midi_learn = function(p, h)
  local r = h.reaper
  local proj = current(r, p, p.action ~= 'get')
  local tr = track(r, proj, p.trackGuid)
  local before = chunk(r, tr, 'track')
  local all = learns(before)
  if p.action == 'get' then
    local result = {}
    for name, id in pairs(controls) do
      result[name] = all[id] or {
        controlId = id,
        unassigned = true,
        midi1 = 0,
        midi2 = 0,
        mode = 0,
        flags = 0,
        osc = ''
      }
    end
    return { controls = result, stateChangeCount = r.GetProjectStateChangeCount(proj) }
  end

  assert(
    r.TrackFX_GetCount(tr) == 0 and r.TrackFX_GetRecCount(tr) == 0,
    'Live track learn edits with FX are not supported; use project_metadata update_file while closed'
  )
  for i = 0, r.CountTrackMediaItems(tr) - 1 do
    noTakeFX(r, r.GetTrackMediaItem(tr, i))
  end

  local control = assert(controls[p.control], 'Control required')
  local old = all[control] or { packed = 0, mode = 0, flags = 0, osc = '' }
  local packed, mode, flags, osc = old.packed, old.mode, old.flags, old.osc
  if p.action == 'clear' then
    packed = 0
    mode = 0
    flags = 0
    osc = ''
  else
    if p.binding then
      if p.binding.kind == 'midi' then
        packed = (p.binding.midi2 << 8) | p.binding.midi1
        osc = ''
      else
        packed = 0
        osc = p.binding.address
        mode = 0
      end
    end
    if p.mode ~= nil then
      mode = p.mode
    end
    packed = (packed & 65535) | (mode << 16)
    for name, mask in pairs({ selectedTrackOnly = 1, softTakeover = 2 }) do
      if p[name] ~= nil then
        if p[name] then
          flags = flags | mask
        else
          flags = flags & (~mask)
        end
      end
    end
  end

  local predicate = function(line)
    return tonumber(line:match('^LEARN%s+(%d+)%s')) == control
  end
  local replacement = ('LEARN %d %d %d %s'):format(control, packed, flags, quote(osc))
  local after = before
  if packed ~= old.packed or flags ~= old.flags or osc ~= old.osc then
    after = editrow(before, predicate, replacement)
  end
  if p.dryRun then
    return {
      dryRun = true,
      before = old,
      after = { controlId = control, packed = packed, flags = flags, osc = osc }
    }
  end

  local changed = apply(r, proj, tr, 'track', before, after, 'MCP: native track MIDI/OSC learn', function(s)
    local v = learns(s)[control] or { packed = 0, flags = 0, osc = '' }
    assert(v.packed == packed and v.flags == flags and v.osc == osc, 'Learn binding readback differs')
    local a, b = editrow(s, predicate, nil), editrow(before, predicate, nil)
    if a ~= b then
      local n = 1
      while n <= math.min(#a, #b) and a:sub(n, n) == b:sub(n, n) do
        n = n + 1
      end
      error('Unrelated track state changed at byte ' .. n .. '; before=' .. b:sub(n, n + 120) .. '; after=' .. a:sub(n, n + 120))
    end
  end)

  return {
    changed = changed,
    control = p.control,
    binding = learns(chunk(r, tr, 'track'))[control] or { unassigned = true },
    stateChangeCount = r.GetProjectStateChangeCount(proj),
    guiInputOperations = 0
  }
end

M.snapshot_metadata = function(p, h)
  local r = h.reaper
  local proj, path = current(r, p, false)
  assert(path ~= '', 'Save the unnamed project before reading native metadata')
  assert(type(p.token) == 'string' and p.token:match('^[%x%-]+$'), 'Invalid token')

  local file = r.GetResourcePath() .. '/Scripts/reaper-control/ipc/metadata-' .. p.token .. '.rpp'
  assert(not r.file_exists(file), 'Snapshot collision')
  local dirty = r.IsProjectDirty(proj)
  r.Main_SaveProjectEx(proj, file, 0)
  if r.IsProjectDirty(proj) ~= dirty then
    r.GetSetProjectInfo(proj, 'DIRTY', dirty, true)
  end

  local now, nowPath = r.EnumProjects(-1, '')
  assert(now == proj and nowPath == path and r.file_exists(file), 'Metadata snapshot changed source identity')
  return {
    file = file,
    project = path,
    projectId = tostring(proj),
    stateChangeCount = r.GetProjectStateChangeCount(proj),
    dirty = r.IsProjectDirty(proj)
  }
end

M.assert_file_closed = function(p, h)
  local r = h.reaper
  local key = p.path:gsub('\\', '/'):lower()
  for i = 0, 1000 do
    local proj, path = r.EnumProjects(i, '')
    if not proj then break end
    assert(path:gsub('\\', '/'):lower() ~= key, 'Close the target project before changing its saved metadata')
    for j = 0, r.CountMediaItems(proj) - 1 do
      local it = r.GetMediaItem(proj, j)
      for k = 0, r.CountTakes(it) - 1 do
        local tk = r.GetTake(it, k)
        local src = tk and r.GetMediaItemTake_Source(tk)
        while src do
          assert(
            r.GetMediaSourceFileName(src, ''):gsub('\\', '/'):lower() ~= key,
            'Project is referenced by an open parent; close that parent first'
          )
          src = r.GetMediaSourceParent(src)
        end
      end
    end
  end
  return { closed = true }
end

M.apply_comp = function(p, h)
  local r = h.reaper
  local proj = current(r, p, true)
  local tasks = {}
  local audioEdit = false
  for _, m in ipairs(p.members) do
    local it = item(r, proj, m.itemGuid)
    local t = assert(r.GetTake(it, m.takeIndex), 'Saved comp take no longer exists')
    local _, guid = r.GetSetMediaItemTakeInfo_String(t, 'GUID', '', false)
    assert(guid == m.takeGuid, 'Comp take identity changed')
    local old = r.GetActiveTake(it)
    audioEdit = audioEdit
      or not r.TakeIsMIDI(t)
      or (old and not r.TakeIsMIDI(old))
      or r.TakeFX_GetCount(t) > 0
      or (old and r.TakeFX_GetCount(old) > 0)
    tasks[#tasks + 1] = {
      item = it,
      take = t,
      old = old,
      mute = m.muted,
      oldMute = r.GetMediaItemInfo_Value(it, 'B_MUTE'),
      guid = m.itemGuid
    }
  end

  if p.dryRun then
    return { dryRun = true, audioEdit = audioEdit, items = #tasks }
  end

  local label = 'MCP: apply native take comp ' .. r.time_precise()
  r.Undo_BeginBlock2(proj)
  local ok, err = pcall(function()
    for _, t in ipairs(tasks) do
      r.SetActiveTake(t.take)
      r.SetMediaItemInfo_Value(t.item, 'B_MUTE', t.mute and 1 or 0)
      assert(
        r.GetActiveTake(t.item) == t.take and (r.GetMediaItemInfo_Value(t.item, 'B_MUTE') ~= 0) == t.mute,
        'Comp application readback differs'
      )
    end
  end)

  local restored = true
  if not ok then
    for _, t in ipairs(tasks) do
      if t.old then
        r.SetActiveTake(t.old)
      end
      r.SetMediaItemInfo_Value(t.item, 'B_MUTE', t.oldMute)
      restored = restored
        and r.GetActiveTake(t.item) == t.old
        and r.GetMediaItemInfo_Value(t.item, 'B_MUTE') == t.oldMute
    end
  end

  r.UpdateArrange()
  r.Undo_EndBlock2(proj, label, -1)
  if not ok then
    error(tostring(err) .. '; originalStateRestored=' .. tostring(restored))
  end

  return {
    compId = p.compId,
    appliedItems = #tasks,
    audioEdit = audioEdit,
    stateChangeCount = r.GetProjectStateChangeCount(proj),
    guiInputOperations = 0
  }
end

return M
