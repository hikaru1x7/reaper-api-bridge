local function project(r, p, write)
  local proj, path = r.EnumProjects(-1, '')
  if p.expectedProject then
    assert(path == p.expectedProject and tostring(proj) == p.expectedProjectId, 'Project changed')
  end
  if write then
    assert(p.expectedProject ~= nil, 'Project identity required')
    assert(r.GetAllProjectPlayStates(0) == 0, 'Stop all transports before editing')
  end
  return proj, path
end

local function track(r, proj, value)
  if value == -1 or value == 'master' then return r.GetMasterTrack(proj), -1 end
  if type(value) == 'number' then
    assert(value % 1 == 0 and value >= 0 and value < r.CountTracks(proj), 'Track index out of range')
    return r.GetTrack(proj, value), value
  end
  local found, index
  for i = 0, r.CountTracks(proj) - 1 do
    local t = r.GetTrack(proj, i)
    local _, n = r.GetTrackName(t)
    if r.GetTrackGUID(t) == value or n == value then
      assert(not found, 'Ambiguous track name')
      found, index = t, i
    end
  end
  assert(found, 'Track not found')
  return found, index
end

local function trackrow(r, t, i)
  local _, name = r.GetTrackName(t)
  local row = {
    index = i,
    guid = r.GetTrackGUID(t),
    name = name,
    selected = r.IsTrackSelected(t),
    volume = r.GetMediaTrackInfo_Value(t, 'D_VOL'),
    pan = r.GetMediaTrackInfo_Value(t, 'D_PAN'),
    mute = r.GetMediaTrackInfo_Value(t, 'B_MUTE'),
    solo = r.GetMediaTrackInfo_Value(t, 'I_SOLO'),
    fxEnabled = r.GetMediaTrackInfo_Value(t, 'I_FXEN'),
    recordArm = r.GetMediaTrackInfo_Value(t, 'I_RECARM'),
    height = r.GetMediaTrackInfo_Value(t, 'I_TCPH'),
    items = r.CountTrackMediaItems(t),
    fx = {}
  }
  local ok, _, _, mode = r.GetTrackUIPan(t)
  if ok then
    row.panMode = mode
    if mode == 5 then
      row.width = r.GetMediaTrackInfo_Value(t, 'D_WIDTH')
    elseif mode == 6 then
      row.rightPan = r.GetMediaTrackInfo_Value(t, 'D_DUALPANR')
    end
  end
  for f = 0, r.TrackFX_GetCount(t) - 1 do
    local _, n = r.TrackFX_GetFXName(t, f, '')
    row.fx[#row.fx + 1] = {
      index = f,
      guid = r.TrackFX_GetFXGUID(t, f),
      name = n,
      enabled = r.TrackFX_GetEnabled(t, f),
      offline = r.TrackFX_GetOffline(t, f)
    }
  end
  return row
end

local sections = {
  main = 0,
  main_alt = 100,
  midi_editor = 32060,
  midi_event_list = 32061,
  midi_inline = 32062,
  media_explorer = 32063
}

-- Optional extension actions run only when their named ID is explicitly listed in ext-allowlist.json.
-- Extension numeric IDs are assigned dynamically at load time, so every lookup goes through the named ID.
local ext_allowlist_cache = nil

local function ext_allowlist(r, h, required)
  local f = io.open(r.GetResourcePath() .. '/Scripts/reaper-control/ext-allowlist.json', 'rb')
  if not f then
    assert(not required, 'Extension allowlist missing; reinstall owned modules')
    return { actions = {}, dialog = {}, libraries = {} }
  end
  local data = f:read('*a')
  f:close()
  -- The registry lists every extension action; decode it only when the file text changed.
  if ext_allowlist_cache and ext_allowlist_cache.data == data then
    return ext_allowlist_cache.list
  end
  local list = assert(h.json_decode(data), 'Extension allowlist unreadable')
  list.actions = list.actions or {}
  list.dialog = list.dialog or {}
  list.libraries = list.libraries or {}
  ext_allowlist_cache = { data = data, list = list }
  return list
end

-- Loaded = a named ID of the library resolves (or its API exists). dllBytes = size of the installed plug-in file (the version
-- fingerprint that needs no API); apiVersion = what the library reports, when it reports one.
local function ext_library_status(r, name, lib)
  local s = {
    library = name,
    expectedVersion = lib.version,
    expectedDllBytes = lib.dllBytes,
    expectedApiVersion = lib.apiVersion
  }
  local f = lib.file and io.open(r.GetResourcePath() .. '/UserPlugins/' .. lib.file, 'rb')
  if f then
    s.dllBytes = f:seek('end')
    f:close()
  end
  s.apiAvailable = lib.api ~= nil and r.APIExists(lib.api) or false
  if s.apiAvailable then
    local ok, v = pcall(r[lib.api])
    if ok and v ~= nil then
      s.apiVersion = tostring(v)
    end
  end
  s.loaded = (lib.sentinel ~= nil and r.NamedCommandLookup(lib.sentinel) > 0) or s.apiAvailable
  s.matches = s.loaded
    and s.dllBytes == lib.dllBytes
    and (lib.apiVersion == nil or s.apiVersion == lib.apiVersion)
  return s
end

local function ext_authorize(r, h, p, row)
  assert(
    type(p.action) == 'string' and p.action:sub(1, 1) == '_',
    'Extension actions are requested by named ID; their numeric IDs change between loads'
  )
  assert(r.NamedCommandLookup(row.namedId) == row.id, 'Named ID no longer maps to this action number')
  local list = ext_allowlist(r, h, true)
  local entry = list.actions[row.namedId]
  assert(
    entry,
    'Extension action is not listed in ext-allowlist.json'
  )
  -- trial entries are restricted to explicit verification calls and never run for normal callers.
  assert(
    not entry.trial or p.verifyExtension == true,
    'Extension action is only on trial (live check in progress), not verified'
  )
  -- Registered by kind, checked at use: open runs as is, ack needs acknowledgeRisk (the result carries what changed; undo if
  -- unwanted), blocked never runs here (its reason names the other route).
  local gate = entry.gate or 'open'
  assert(
    gate ~= 'blocked',
    'Extension action is registered as not runnable through run_action: ' .. tostring(entry.reason)
  )
  assert(
    gate == 'open' or p.acknowledgeRisk == true,
    'This extension action needs acknowledgeRisk:true ('
      .. tostring(entry.reason)
      .. '). Read observed in the result and undo if it is not what was wanted'
  )
  local inSection = false
  for _, sec in ipairs(entry.sections or {}) do
    if sec == row.section then
      inSection = true
    end
  end
  assert(inSection, 'Extension action is not verified for this action section')
  assert(
    entry.name == row.name,
    'Extension action name differs from the verified name'
  )
  local lib = assert(list.libraries[entry.library], 'Allowlist library entry missing')
  local st = ext_library_status(r, entry.library, lib)
  assert(st.loaded, 'Extension library is not loaded: ' .. entry.library)
  assert(st.matches, 'Extension library differs from the verified version: ' .. entry.library)
  return entry
end

-- Optional English action-name map (action-names-en.json, section -> numeric or named ID).
-- Used when REAPER runs with a localized UI so safety flags are classified consistently; falls back to the reported name.
local action_names = { size = nil, sections = {} }

local function load_action_names(h)
  local f = io.open(h.reaper.GetResourcePath() .. '/Scripts/reaper-control/action-names-en.json', 'rb')
  if not f then
    action_names = { size = nil, sections = {} }
    return
  end
  local size = f:seek('end')
  if action_names.size ~= size then
    f:seek('set', 0)
    local list = h.json_decode(f:read('*a'))
    action_names = { size = size, sections = list and list.sections or {} }
  end
  f:close()
end

local function action_english(section, key)
  local rows = action_names.sections[tostring(section)]
  if type(rows) == 'string' then
    rows = action_names.sections[rows]
  end
  return rows and rows[tostring(key)] or nil
end

local function actionrow(r, section, id, name, allow)
  local sec = r.SectionFromUniqueID(section)
  local keys = {}
  for i = 0, r.CountActionShortcuts(sec, id) - 1 do
    local ok, key = r.GetActionShortcutDesc(sec, id, i, '')
    if ok then
      keys[#keys + 1] = key
    end
  end

  local named = r.ReverseNamedCommandLookup(id)
  if named and named ~= '' then
    named = '_' .. named
  else
    named = nil
  end
  local english = action_english(section, named or id)
  local lower = (english or name):lower()

  local modalIDs = {
    [42397] = true, [40015] = true, [40016] = true, [40021] = true, [40022] = true,
    [40025] = true, [40017] = true, [40098] = true, [40185] = true, [40849] = true,
    [40760] = true, [43466] = true, [43795] = true, [42355] = true, [43656] = true,
    [43654] = true, [41373] = true, [42460] = true, [43778] = true, [43356] = true,
    [43357] = true, [43358] = true, [43359] = true, [43360] = true, [43361] = true,
    [43362] = true, [40071] = true, [40277] = true, [40363] = true, [40619] = true,
    [1528] = true, [43342] = true, [43343] = true
  }
  -- The numbers above are Main actions. Another section reuses the same numbers for unrelated commands (Media Explorer 40021 is "Tempo match: /2").
  local mainSection = section == 0 or section == 100
  -- "no prompting" names the variant without a dialog, and "prompt before ..." is an option toggle.
  local prompts = lower:find('prompt')
    and not lower:find('no prompting', 1, true)
    and not lower:find('prompt before', 1, true)
  -- "(only valid within custom actions)": these prompts appear only while a custom action runs; run alone they do nothing.
  if lower:find('only valid within custom actions', 1, true) then
    prompts = nil
  end
  local dialog = (mainSection and modalIDs[id])
    or lower:find('%.%.%.')
    or lower:find('\226\128\166', 1, true)
    or prompts
    or lower:match(': show.*dialog$')
    or lower:match(': open.*dialog$')
    or lower:match(': [^:]*properties$')
    or lower:match(': [^:]*preferences$')
  if id == 40259 then
    dialog = false
  end

  local contextDependent = lower:find('mouse', 1, true)
    or lower:find('focused', 1, true)
    or lower:find('last touched', 1, true)
  -- "MIDI CC/mousewheel" names the kind of input value a custom action receives, not the pointer location.
  if lower:find('^action: %a+ midi cc/mousewheel') then
    contextDependent = false
  end
  -- Opens the Preferences page of the mouse modifiers. It does not use the pointer location.
  if section == 0 and id == 41356 and lower == 'options: mouse modifier preferences...' then
    contextDependent = false
  end
  -- This selected-item command configures whether future mouse clicks may
  -- switch takes; its target is not the item under the current mouse position.
  if section == 0
    and id == 41339
    and lower == 'item properties: toggle lock to active take (toggle mouse click changes active take)'
  then
    contextDependent = false
  end
  -- Crossfade Editor's auto-center-after-mouse-edit option changes a preference. It does not use the pointer location.
  if section == 0 and (
    (id == 40914 and lower == 'track: set first selected track as last touched track')
    or (id == 40294 and lower == 'track: toggle record arming for current/last touched track')
  ) then
    contextDependent = false
  end
  if section == 32065 and id == 43455 then
    contextDependent = false
  end
  -- Allow last-touched track/FX parameter commands whose target can be inspected via get_action.lastTouched.
  if section == 0 and (
    (((id >= 814 and id <= 817) or id == 30101) and lower:find('for last touched track', 1, true))
    or (id == 41145 and lower == 'fx: set alias for last touched fx parameter')
  ) then
    contextDependent = false
  end
  -- Commands configuring the persistent mouse override operate on the arrangement mode, not the pointer position.
  if section == 0
    and ((id >= 42615 and id <= 42621) or id == 42632 or id == 42633)
    and (
      lower:match('^mouse modifiers: [a-z]+ arrange view override mouse modifiers [abcd]$')
      or lower == 'mouse modifiers: clear arrange view override mouse modifiers'
    )
  then
    contextDependent = false
  end

  local extension = named ~= nil and not named:match('^_RS') and not named:match('^_%x+$')
  local entry = extension and allow and allow.actions[named] or nil
  if entry and entry.trial then
    entry = nil
  end
  local allowClass = entry and entry.class
    or (extension and allow and allow.dialog[named] and 'dialog')
    or nil
  local gate = entry and (entry.gate or 'open') or nil

  -- Media Explorer "Options: Open projects in ..." configures open behavior rather than opening a project.
  local opensProject = lower:find('open project')
    and not (section == 32063 and lower:match('^options: open projects in '))
  -- "Open/close ... window (project notes)" toggles a window rather than closing the project.
  local closesProject = lower:find('%f[%w]close%f[%W].*project')
    and not (lower:find('open/close', 1, true) and lower:find('window', 1, true))
  local lifecycle = lower:find('new project')
    or opensProject
    or closesProject
    or lower:find('quit')
  if entry and entry.sourceNonLifecycle and entry.name == name then
    lifecycle = false
  end

  return {
    id = id,
    section = section,
    name = name,
    english = english,
    namedId = named,
    contextDependent = contextDependent and true or false,
    extension = extension and true or false,
    allowlisted = entry ~= nil,
    extensionClass = allowClass,
    extensionGate = gate,
    extensionDispatch = entry and entry.dispatch or nil,
    valueInput = entry and entry.valueInput or nil,
    extensionGateReason = entry and entry.reason or nil,
    affectsSound = entry ~= nil and entry.affectsSound == true,
    shortcuts = keys,
    toggle = r.GetToggleCommandStateEx(section, id),
    dialog = dialog and true or false,
    lifecycle = lifecycle and true or false,
    script = named and named:match('^_RS') ~= nil or false,
    custom = named and named:match('^_%x+$') ~= nil or false
  }
end

local function find_action(r, p, allow)
  local section = type(p.section) == 'number' and p.section or sections[p.section or 'main']
  assert(section, 'Unknown action section')
  local sec = r.SectionFromUniqueID(section)
  assert(sec, 'Action section unavailable')
  local wanted = p.action
  local id = type(wanted) == 'number' and wanted
    or (type(wanted) == 'string' and wanted:sub(1, 1) == '_' and r.NamedCommandLookup(wanted) or nil)
  if id and id > 0 then
    local name = r.kbd_getTextFromCmd(id, sec)
    assert(name and name ~= '', 'Action missing in section')
    return actionrow(r, section, id, name, allow)
  end
  for i = 0, 20000 do
    local cid, name = r.kbd_enumerateActions(sec, i)
    if not cid or cid <= 0 then break end
    if name == wanted then
      return actionrow(r, section, cid, name, allow)
    end
  end
  error('Action not found; search_actions first')
end

local M = {}

M.get_project_info = function(p, h)
  local r = h.reaper
  local proj, path = project(r, p, false)
  local bpm = r.GetProjectTimeSignature2(proj)
  return {
    project = path,
    projectId = tostring(proj),
    dirty = r.IsProjectDirty(proj),
    stateChangeCount = r.GetProjectStateChangeCount(proj),
    tracks = r.CountTracks(proj),
    tempo = bpm,
    playState = r.GetPlayStateEx(proj),
    cursor = r.GetCursorPositionEx(proj),
    projectSampleRate = r.GetSetProjectInfo(proj, 'PROJECT_SRATE', 0, false),
    forceProjectSampleRate = r.GetSetProjectInfo(proj, 'PROJECT_SRATE_USE', 0, false) ~= 0,
    version = r.GetAppVersion()
  }
end

M.list_tracks = function(p, h)
  local r = h.reaper
  local proj = project(r, p, false)
  local out = {}
  for i = 0, r.CountTracks(proj) - 1 do
    out[#out + 1] = trackrow(r, r.GetTrack(proj, i), i)
  end
  return {
    tracks = out,
    master = trackrow(r, r.GetMasterTrack(proj), -1)
  }
end

M.get_track_properties = function(p, h)
  local r = h.reaper
  local proj = project(r, p, false)
  local t, i = track(r, proj, p.track or p.trackIndex)
  return trackrow(r, t, i)
end

M.list_available_fx = function(_, h)
  local r = h.reaper
  local out = {}
  for i = 0, 50000 do
    local ok, name, ident = r.EnumInstalledFX(i)
    if not ok then break end
    local kind = name:match('^(%w+):') or 'JS'
    kind = kind:gsub('i$', '')
    if kind ~= 'VST3' and kind ~= 'VST' and kind ~= 'CLAP' and kind ~= 'AU' and kind ~= 'LV2' then
      kind = 'JS'
    end
    out[#out + 1] = { name = name, path = ident, type = kind }
  end
  return { source = 'reaper', fxList = out, total = #out }
end

M.search_actions = function(p, h)
  local r = h.reaper
  local sid = type(p.section) == 'number' and p.section or sections[p.section or 'main']
  local sec = r.SectionFromUniqueID(sid)
  assert(sec, 'Action section unavailable')
  local allow = ext_allowlist(r, h, false)
  local words = {}
  for s in (p.query or ''):lower():gmatch('%S+') do
    words[#words + 1] = s
  end
  local out, total = {}, 0
  for i = 0, 20000 do
    local id, name = r.kbd_enumerateActions(sec, i)
    if not id or id <= 0 then break end
    local match = true
    for _, word in ipairs(words) do
      if not name:lower():find(word, 1, true) then
        match = false
        break
      end
    end
    if match then
      total = total + 1
      if total > (p.offset or 0) and #out < (p.limit or 30) then
        out[#out + 1] = actionrow(r, sid, id, name, allow)
      end
    end
  end
  return { section = sid, total = total, offset = p.offset or 0, actions = out }
end

local function action_context(r, proj)
  local ctx = {
    tracks = {},
    items = {},
    cursor = r.GetCursorPositionEx(proj),
    editorTakeGuid = ''
  }
  ctx.timeStart, ctx.timeEnd = r.GetSet_LoopTimeRange2(proj, false, false, 0, 0, false)
  for i = 0, r.CountSelectedTracks2(proj, true) - 1 do
    ctx.tracks[#ctx.tracks + 1] = r.GetTrackGUID(r.GetSelectedTrack2(proj, i, true))
  end
  for i = 0, r.CountSelectedMediaItems(proj) - 1 do
    local _, g = r.GetSetMediaItemInfo_String(r.GetSelectedMediaItem(proj, i), 'GUID', '', false)
    ctx.items[#ctx.items + 1] = g
  end
  local editor = r.MIDIEditor_GetActive()
  if editor then
    local take = r.MIDIEditor_GetTake(editor)
    if take then
      local _, g = r.GetSetMediaItemTakeInfo_String(take, 'GUID', '', false)
      ctx.editorTakeGuid = g
    end
  end
  return ctx
end

local function touched_track(r, proj)
  local tr = r.GetLastTouchedTrack()
  if not tr or not r.ValidatePtr2(proj, tr, 'MediaTrack*') or tr == r.GetMasterTrack(proj) then
    return nil
  end
  return {
    guid = r.GetTrackGUID(tr),
    recordArm = r.GetMediaTrackInfo_Value(tr, 'I_RECARM'),
    monitor = r.GetMediaTrackInfo_Value(tr, 'I_RECMON')
  }
end

-- These controller commands depend on the selection, master, or last-touched track at dispatch time.
local function controller_targets(r, proj, row)
  if row.section ~= 0 or row.extension then return nil end
  local first, scope
  if row.id >= 4 and row.id <= 11 then
    first, scope = 4, 'selected'
  elseif row.id >= 12 and row.id <= 19 then
    first, scope = 12, 'master'
  elseif row.id >= 812 and row.id <= 819 then
    first, scope = 812, 'lastTouched'
  else
    return nil
  end
  local properties = { [0] = 'D_VOL', [1] = 'D_PAN', [6] = 'B_MUTE', [7] = 'I_SOLO' }
  local property = properties[row.id - first]
  if not property or not row.name:find('MIDI CC/OSC only', 1, true) then return nil end
  local values = {}
  local function add(tr)
    if tr and r.ValidatePtr2(proj, tr, 'MediaTrack*') then
      values[#values + 1] = {
        guid = r.GetTrackGUID(tr),
        value = r.GetMediaTrackInfo_Value(tr, property)
      }
    end
  end
  if scope == 'selected' then
    for i = 0, r.CountSelectedTracks2(proj, true) - 1 do
      add(r.GetSelectedTrack2(proj, i, true))
    end
  elseif scope == 'master' then
    add(r.GetMasterTrack(proj))
  else
    add(r.GetLastTouchedTrack())
  end
  return values, scope, property
end

local function numbered_send_control(r, proj, row)
  if row.section ~= 0 or row.extension then return nil end
  local slot, field, label
  if row.id >= 901 and row.id <= 908 then
    slot, field, label = row.id - 901, 'D_VOL', 'volume'
  elseif row.id >= 911 and row.id <= 918 then
    slot, field, label = row.id - 911, 'D_PAN', 'pan'
  else
    return nil
  end
  if not row.name:find('Adjust track send ' .. (slot + 1) .. ' ' .. label .. ' (MIDI CC/OSC only)', 1, true) then
    return nil
  end
  local target
  if r.CountSelectedTracks2(proj, true) == 1 then
    local src = r.GetSelectedTrack2(proj, 0, true)
    if src and src == r.GetLastTouchedTrack() and src ~= r.GetMasterTrack(proj) and slot < r.GetTrackNumSends(src, 0) then
      local dest = r.GetTrackSendInfo_Value(src, 0, slot, 'P_DESTTRACK')
      if type(dest) == 'userdata' and r.ValidatePtr2(proj, dest, 'MediaTrack*') then
        target = {
          sourceGuid = r.GetTrackGUID(src),
          destinationGuid = r.GetTrackGUID(dest),
          sendIndex = slot,
          field = field,
          value = r.GetTrackSendInfo_Value(src, 0, slot, field)
        }
      end
    end
  end
  return slot, target
end

local function inspected_action(r, proj, query, allow)
  local row = find_action(r, query, allow)
  row.controllerTargets, row.controllerScope, row.controllerProperty = controller_targets(r, proj, row)
  row.controllerSendIndex, row.controllerSend = numbered_send_control(r, proj, row)
  if row.section == 0 and (row.id == 40294 or row.id == 40914) then
    row.lastTouched = touched_track(r, proj)
    if row.id == 40294 and row.lastTouched and row.lastTouched.monitor ~= 0 then
      row.affectsSound = true
    end
  end
  return row
end

M.get_action = function(p, h)
  local r = h.reaper
  local proj, path = r.EnumProjects(-1, '')
  local row = inspected_action(r, proj, p, ext_allowlist(r, h, false))
  row.project = path
  row.projectId = tostring(proj)
  row.context = action_context(r, proj)
  row.stateChangeCount = r.GetProjectStateChangeCount(proj)
  return row
end

M.action_info = function(p, h)
  local r = h.reaper
  local sec = r.SectionFromUniqueID(0)
  local rows = {}
  for _, id in ipairs(p.ids) do
    local name = r.kbd_getTextFromCmd(id, sec)
    if name and name ~= '' then
      rows[#rows + 1] = actionrow(r, 0, id, name)
    else
      rows[#rows + 1] = { id = id, notInMainActionList = true }
    end
  end
  return { actions = rows, version = r.GetAppVersion() }
end

M.extension_status = function(_, h)
  local r = h.reaper
  local list = ext_allowlist(r, h, false)
  local libs, count = {}, { actions = 0, dialog = 0 }
  for name, lib in pairs(list.libraries) do
    libs[#libs + 1] = ext_library_status(r, name, lib)
  end
  table.sort(libs, function(a, b) return a.library < b.library end)
  count.trial = 0
  for _, e in pairs(list.actions) do
    if e.trial then
      count.trial = count.trial + 1
    else
      count.actions = count.actions + 1
    end
  end
  for _ in pairs(list.dialog) do
    count.dialog = count.dialog + 1
  end
  return {
    libraries = libs,
    allowlist = count,
    allowlistVersion = list.version,
    version = r.GetAppVersion()
  }
end

-- ===== Live check of one optional extension action on trial =====
-- One call reads a fingerprint of the project, runs the action, reads the fingerprint again and reports only what differs: the
-- categories that changed (with the first differing rows), the undo entries, the toggle state of every toggle action (a docked
-- window shows up there), new top-level windows (js_ReaScriptAPI; they are closed here), whether the main window got disabled
-- (a modal dialog), the REAPER/SWS settings files and the resource and project folder listings. mode post puts the command number
-- into the main window's message queue (JS_WindowMessage_Post) instead of calling it, so a window that waits for input cannot
-- stop the bridge; the check is then finished by a second call (phase finish).
local trial_pending, trial_toggle_ids = {}, nil
local TRIAL_INIS = { 'S&M.ini', 'BR.ini', 'reaper-extstate.ini', 'reaper.ini' }
local TRIAL_RESTORE = { ['S&M.ini'] = true, ['BR.ini'] = true, ['reaper-extstate.ini'] = true }

local function trial_f(x)
  return string.format('%.9g', x or 0)
end

local function trial_sum(s)
  local h = 5381
  for i = 1, #s do
    h = (h * 33 + s:byte(i)) % 4294967296
  end
  return string.format('%08x:%d', h, #s)
end

local function trial_guid(r, item)
  local _, g = r.GetSetMediaItemInfo_String(item, 'GUID', '', false)
  return g
end

-- The track's own state text (GetTrackStateChunk): FX on/off/offline and order, take volume, fades, sends, envelope points. Selection and
-- display-only lines are left out, so a changed line is a real change; the differing lines are what the check records as read-back.
local TRIAL_CHUNK_SKIP = {
  SEL = true,
  LASTSEL = true,
  PEAKCOL = true,
  TRACKHEIGHT = true,
  TRACKPEAKS = true
}

local function trial_chunk(r, tr)
  local ok, chunk = r.GetTrackStateChunk(tr, '', false)
  if not ok then return '(state unreadable)' end
  local lines = {}
  for line in chunk:gmatch('[^\r\n]+') do
    local word = line:match('^%s*([%w_]+)')
    if not TRIAL_CHUNK_SKIP[word] then
      lines[#lines + 1] = line
    end
  end
  return table.concat(lines, '\n')
end

local function trial_fingerprint(r, proj)
  local tracks, items, sel, markers, tempo, chunks = {}, {}, {}, {}, {}, {}
  for i = -1, r.CountTracks(proj) - 1 do
    local tr = i == -1 and r.GetMasterTrack(proj) or r.GetTrack(proj, i)
    local guid = r.GetTrackGUID(tr)
    local _, name = r.GetTrackName(tr)
    local row = { guid, name }
    for _, k in ipairs({
      'D_VOL', 'D_PAN', 'B_MUTE', 'I_SOLO', 'I_RECARM', 'I_FOLDERDEPTH',
      'I_FOLDERCOMPACT', 'B_PHASE', 'I_NCHAN', 'B_SHOWINTCP', 'B_SHOWINMIXER', 'I_CUSTOMCOLOR'
    }) do
      row[#row + 1] = trial_f(r.GetMediaTrackInfo_Value(tr, k))
    end
    row[#row + 1] = tostring(r.TrackFX_GetCount(tr))
    row[#row + 1] = r.GetTrackNumSends(tr, 0) .. '/' .. r.GetTrackNumSends(tr, -1) .. '/' .. r.GetTrackNumSends(tr, 1)
    row[#row + 1] = tostring(r.CountTrackEnvelopes(tr))
    tracks[#tracks + 1] = table.concat(row, '|')
    chunks[#chunks + 1] = '## ' .. guid .. '\n' .. trial_chunk(r, tr)
    if r.IsTrackSelected(tr) then
      sel[#sel + 1] = 'T:' .. guid
    end
    if i >= 0 then
      for k = 0, r.CountTrackMediaItems(tr) - 1 do
        local item = r.GetTrackMediaItem(tr, k)
        local ig = trial_guid(r, item)
        local irow = { guid, ig }
        for _, key in ipairs({
          'D_POSITION', 'D_LENGTH', 'B_MUTE', 'C_LOCK', 'D_VOL',
          'D_FADEINLEN', 'D_FADEOUTLEN', 'D_SNAPOFFSET', 'I_CUSTOMCOLOR'
        }) do
          irow[#irow + 1] = trial_f(r.GetMediaItemInfo_Value(item, key))
        end
        for t = 0, r.CountTakes(item) - 1 do
          local take = r.GetTake(item, t)
          local src = take and r.GetMediaItemTake_Source(take)
          irow[#irow + 1] = (take and select(2, r.GetSetMediaItemTakeInfo_String(take, 'P_NAME', '', false)) or '')
            .. '@' .. (src and r.GetMediaSourceFileName(src, '') or '')
            .. '@' .. trial_f(take and r.GetMediaItemTakeInfo_Value(take, 'D_STARTOFFS'))
            .. '@' .. trial_f(take and r.GetMediaItemTakeInfo_Value(take, 'D_PLAYRATE'))
            .. '@' .. trial_f(take and r.GetMediaItemTakeInfo_Value(take, 'D_PITCH'))
        end
        items[#items + 1] = table.concat(irow, '|')
        if r.IsMediaItemSelected(item) then
          sel[#sel + 1] = 'I:' .. ig
        end
      end
    end
  end
  for i = 0, r.CountProjectMarkers(proj) - 1 do
    local _, isrgn, pos, rgnend, name, idx, color = r.EnumProjectMarkers3(proj, i)
    markers[#markers + 1] = table.concat({
      tostring(isrgn), trial_f(pos), trial_f(rgnend), name, tostring(idx), tostring(color)
    }, '|')
  end
  for i = 0, r.CountTempoTimeSigMarkers(proj) - 1 do
    local _, pos, mp, bp, bpm, num, den, lin = r.GetTempoTimeSigMarker(proj, i)
    tempo[#tempo + 1] = table.concat({
      trial_f(pos), tostring(mp), trial_f(bp), trial_f(bpm), tostring(num), tostring(den), tostring(lin)
    }, '|')
  end
  local ts, te = r.GetSet_LoopTimeRange2(proj, false, false, 0, 0, false)
  local ls, le = r.GetSet_LoopTimeRange2(proj, false, true, 0, 0, false)
  local vs, ve = r.GetSet_ArrangeView2(proj, false, 0, 0, 0, 0)
  return {
    tracks = table.concat(tracks, '\n'),
    trackstate = table.concat(chunks, '\n'),
    items = table.concat(items, '\n'),
    selection = table.concat(sel, '\n'),
    markers = table.concat(markers, '\n'),
    tempo = table.concat(tempo, '\n'),
    timeline = table.concat({
      trial_f(r.GetCursorPositionEx(proj)),
      trial_f(ts),
      trial_f(te),
      trial_f(ls),
      trial_f(le)
    }, '|'),
    view = trial_f(vs) .. '|' .. trial_f(ve),
    project = table.concat({
      trial_f(r.GetProjectLength(proj)),
      trial_f(r.GetSetProjectInfo(proj, 'PROJECT_SRATE', 0, false))
    }, '|')
  }
end

local TRIAL_CATEGORIES = {
  'tracks', 'trackstate', 'items', 'selection', 'markers', 'tempo', 'timeline', 'view', 'project'
}

local function trial_sums(fp)
  local out = {}
  for _, k in ipairs(TRIAL_CATEGORIES) do
    out[k] = trial_sum(fp[k])
  end
  return out
end

local function trial_rows(s)
  local t = {}
  for line in (s .. '\n'):gmatch('(.-)\n') do
    t[#t + 1] = line
  end
  return t
end

local function trial_diff(before, after)
  local a, b, out = trial_rows(before), trial_rows(after), {}
  for i = 1, math.max(#a, #b) do
    if a[i] ~= b[i] then
      out[#out + 1] = {
        row = i,
        before = (a[i] or ''):sub(1, 300),
        after = (b[i] or ''):sub(1, 300)
      }
      if #out >= 3 then break end
    end
  end
  return out
end

local function trial_undo(r, proj)
  local u = { label = r.Undo_CanUndo2(proj) }
  if r.APIExists('Undo_GetNumEntries') then
    u.count = r.Undo_GetNumEntries(proj)
    u.current = r.Undo_GetCurEntry(proj)
    if r.APIExists('Undo_GetEntryTime') and u.current and u.current >= 0 then
      u.time = r.Undo_GetEntryTime(proj, u.current)
    end
  end
  return u
end

M.get_action_snapshot = function(p, h)
  local r = h.reaper
  local proj, path = project(r, p, false)
  local out = {
    project = path,
    projectId = tostring(proj),
    stateChangeCount = r.GetProjectStateChangeCount(proj),
    context = action_context(r, proj),
    actions = {}
  }
  local allow = ext_allowlist(r, h, false)
  for _, id in ipairs(p.actions) do
    out.actions[#out.actions + 1] = inspected_action(r, proj, { section = p.section, action = id }, allow)
  end
  if p.includeLoop then
    local first, last = r.GetSet_LoopTimeRange2(proj, false, true, 0, 0, false)
    out.loopRange = { start = first, ["end"] = last }
  end
  if p.integerSettings and #p.integerSettings > 0 then
    local data = h.module('ops').settings({ action = 'probe', names = p.integerSettings }, h)
    out.integerSettings = {}
    for _, field in ipairs(data.found) do
      if field.intOk then
        out.integerSettings[field.name] = field.int
      end
    end
  end
  if p.trackFields then
    out.tracks = {}
    for i = -1, r.CountTracks(proj) - 1 do
      local tr = i == -1 and r.GetMasterTrack(proj) or r.GetTrack(proj, i)
      local item = { guid = r.GetTrackGUID(tr), index = i, values = {} }
      for _, field in ipairs(p.trackFields) do
        item.values[field] = r.GetMediaTrackInfo_Value(tr, field)
      end
      out.tracks[#out.tracks + 1] = item
    end
  end
  if p.itemFields then
    out.items = {}
    for i = 0, r.CountMediaItems(proj) - 1 do
      local item = r.GetMediaItem(proj, i)
      local ok, g = r.GetSetMediaItemInfo_String(item, 'GUID', '', false)
      assert(ok and g ~= '', 'Could not identify media item')
      local row = {
        guid = g,
        trackGuid = r.GetTrackGUID(r.GetMediaItemTrack(item)),
        values = {}
      }
      for _, field in ipairs(p.itemFields) do
        row.values[field] = r.GetMediaItemInfo_Value(item, field)
      end
      out.items[#out.items + 1] = row
    end
  end
  if p.observationSettings then
    out.fingerprint = trial_sums(trial_fingerprint(r, proj))
    out.undo = trial_undo(r, proj)
    out.numericConfiguration = {}
    for _, key in ipairs(p.observationSettings) do
      local ok, value = r.get_config_var_string(key)
      if ok and tonumber(value) then
        out.numericConfiguration[key] = value
      end
    end
  end
  return out
end

local function trial_main_disabled(r)
  if not (r.APIExists('JS_Window_GetLong') and r.GetMainHwnd) then return nil end
  local style = r.JS_Window_GetLong(r.GetMainHwnd(), 'STYLE')
  if type(style) ~= 'number' then return nil end
  return (math.floor(style) & 0x08000000) ~= 0
end

local function trial_toggles(r)
  local sec = r.SectionFromUniqueID(0)
  if not trial_toggle_ids then
    trial_toggle_ids = {}
    for i = 0, 20000 do
      local id = r.kbd_enumerateActions(sec, i)
      if not id or id <= 0 then break end
      if r.GetToggleCommandStateEx(0, id) >= 0 then
        trial_toggle_ids[#trial_toggle_ids + 1] = id
      end
    end
  end
  local state = {}
  for _, id in ipairs(trial_toggle_ids) do
    state[id] = r.GetToggleCommandStateEx(0, id)
  end
  return state
end

local function trial_toggle_sum(states)
  local values = {}
  for _, id in ipairs(trial_toggle_ids) do
    values[#values + 1] = tostring(states[id])
  end
  return trial_sum(table.concat(values, ','))
end

local function trial_read(path)
  local f = io.open(path, 'rb')
  if not f then return nil end
  local s = f:read('*a')
  f:close()
  return s
end

local function trial_inis(r)
  local base = r.GetResourcePath() .. '/'
  local out = {}
  for _, name in ipairs(TRIAL_INIS) do
    out[name] = trial_read(base .. name)
  end
  return out
end

local function trial_dirs(r, proj)
  local out = {}
  local function list(dir)
    local names = {}
    for i = 0, 100000 do
      local n = r.EnumerateFiles(dir, i)
      if not n then break end
      names[#names + 1] = n
    end
    for i = 0, 100000 do
      local n = r.EnumerateSubdirectories(dir, i)
      if not n then break end
      names[#names + 1] = n .. '/'
    end
    table.sort(names)
    return names
  end
  out.resource = list(r.GetResourcePath())
  local _, path = r.EnumProjects(-1, '')
  local dir = path and path:match('^(.*)[/\\][^/\\]*$')
  if dir then
    out.project = list(dir)
  end
  return out
end

local function trial_finish(r, h, proj, token)
  local st = assert(
    trial_pending[token],
    'Unknown trial token (the check was already finished or the bridge was reloaded)'
  )
  trial_pending[token] = nil
  local fp = trial_fingerprint(r, proj)
  local before, after, changed, details = {}, {}, {}, {}
  for _, k in ipairs(TRIAL_CATEGORIES) do
    if fp[k] ~= st.fp[k] then
      changed[#changed + 1] = k
      details[k] = trial_diff(st.fp[k], fp[k])
    end
  end
  local result = {
    action = st.action,
    mode = st.mode,
    changed = #changed > 0,
    categories = changed,
    details = details,
    fingerprintBefore = trial_sums(st.fp),
    fingerprintAfter = trial_sums(fp),
    contextBefore = st.ctx,
    undoBefore = st.undo,
    undoAfter = trial_undo(r, proj),
    toggleBefore = st.toggle,
    toggleAfter = r.GetToggleCommandStateEx(0, st.id),
    stateChangeBefore = st.sc,
    stateChangeCount = r.GetProjectStateChangeCount(proj),
    mainDisabled = trial_main_disabled(r)
  }
  local u0, u1 = result.undoBefore, result.undoAfter
  result.newUndoPoint = (u0.count ~= nil and (u1.count ~= u0.count or u1.current ~= u0.current or u1.time ~= u0.time))
    or (u0.count == nil and (u1.label ~= u0.label or result.stateChangeCount ~= st.sc))
  local now = trial_toggles(r)
  result.toggleSnapshot = trial_toggle_sum(now)
  local diff = {}
  for id, v in pairs(now) do
    if st.tg[id] ~= v and id ~= st.id then
      diff[#diff + 1] = id
    end
  end
  table.sort(diff)
  result.toggleChanged = {
    count = #diff,
    ids = { table.unpack(diff, 1, math.min(#diff, 20)) }
  }
  -- The verifier checks Windows ownership by PID outside REAPER; JS_Window_ListAllTop includes other apps.
  result.windowDetection = 'external_pid'
  result.newWindows = {}
  local inis = trial_inis(r)
  result.iniChanged = {}
  result.iniRestored = {}
  for _, name in ipairs(TRIAL_INIS) do
    if inis[name] ~= st.ini[name] then
      local rows = {}
      local old = {}
      for line in (st.ini[name] or ''):gmatch('[^\r\n]+') do
        old[line] = true
      end
      for line in (inis[name] or ''):gmatch('[^\r\n]+') do
        if not old[line] then
          rows[#rows + 1] = line:sub(1, 200)
          if #rows >= 5 then break end
        end
      end
      result.iniChanged[#result.iniChanged + 1] = { file = name, newLines = rows }
      if TRIAL_RESTORE[name] and st.ini[name] then
        local f = io.open(r.GetResourcePath() .. '/' .. name, 'wb')
        if f then
          f:write(st.ini[name])
          f:close()
          result.iniRestored[#result.iniRestored + 1] = name
        end
      end
    end
  end
  local dirs = trial_dirs(r, proj)
  result.dirChanged = {}
  for where, names in pairs(dirs) do
    local old = {}
    for _, n in ipairs(st.dirs[where] or {}) do
      old[n] = true
    end
    local now2 = {}
    for _, n in ipairs(names) do
      now2[n] = true
      if not old[n] then
        result.dirChanged[#result.dirChanged + 1] = { where = where, added = n }
      end
    end
    for n in pairs(old) do
      if not now2[n] then
        result.dirChanged[#result.dirChanged + 1] = { where = where, removed = n }
      end
    end
  end
  return result
end

-- Checked at use: every ordinary run_action reads the same fingerprint before and after the command and returns what differs,
-- so an action registered by kind is confirmed on the real target of the real request.
local function observe_begin(r, proj)
  return {
    fp = trial_fingerprint(r, proj),
    undo = trial_undo(r, proj),
    sc = r.GetProjectStateChangeCount(proj),
    tg = trial_toggles(r)
  }
end

local function observe_end(r, proj, st, id)
  local fp = trial_fingerprint(r, proj)
  local changed, details = {}, {}
  for _, k in ipairs(TRIAL_CATEGORIES) do
    if fp[k] ~= st.fp[k] then
      changed[#changed + 1] = k
      details[k] = trial_diff(st.fp[k], fp[k])
    end
  end
  local u0, u1 = st.undo, trial_undo(r, proj)
  local sc = r.GetProjectStateChangeCount(proj)
  local newUndo = (u0.count ~= nil and (u1.count ~= u0.count or u1.current ~= u0.current or u1.time ~= u0.time))
    or (u0.count == nil and (u1.label ~= u0.label or sc ~= st.sc))
  local now = trial_toggles(r)
  local diff = {}
  for tid, v in pairs(now) do
    if st.tg[tid] ~= v and tid ~= id then
      diff[#diff + 1] = tid
    end
  end
  table.sort(diff)
  return {
    changed = #changed > 0,
    categories = changed,
    details = details,
    newUndoPoint = newUndo and true or false,
    undoLabel = newUndo and u1.label or nil,
    otherToggles = {
      count = #diff,
      ids = { table.unpack(diff, 1, math.min(#diff, 20)) }
    }
  }
end

-- An extension action whose source can show a prompt, a message or a window is put into the main window's message queue instead
-- of being called, so a window that waits for input never stops the bridge; action_finish then reads what changed.
local action_pending = {}

M.action_finish = function(p, h)
  local r = h.reaper
  local proj = project(r, p, true)
  local st = assert(
    action_pending[p.token],
    'Unknown action token (already finished or the bridge was reloaded)'
  )
  if not p.peek then
    action_pending[p.token] = nil
  end
  return {
    action = st.row,
    posted = true,
    toggleBefore = st.row.toggle,
    toggleAfter = r.GetToggleCommandStateEx(st.row.section, st.row.id),
    observed = observe_end(r, proj, st, st.row.id),
    dialogOpen = trial_main_disabled(r),
    contextAfter = action_context(r, proj),
    extension = st.extension,
    stateChangeCount = r.GetProjectStateChangeCount(proj),
    guiOperations = 0
  }
end

M.extension_trial = function(p, h)
  local r = h.reaper
  if p.phase == 'fingerprint' then
    local proj = project(r, p, false)
    return {
      fingerprint = trial_sums(trial_fingerprint(r, proj)),
      context = action_context(r, proj),
      stateChangeCount = r.GetProjectStateChangeCount(proj),
      toggleSnapshot = p.includeToggles and trial_toggle_sum(trial_toggles(r)) or nil
    }
  end
  if p.phase == 'finish' then
    local proj = project(r, p, true)
    return trial_finish(r, h, proj, p.token)
  end
  assert(p.phase == 'begin', 'phase must be begin, finish or fingerprint')
  local proj = project(r, p, true)
  assert(type(p.action) == 'string' and p.action:sub(1, 1) == '_', 'Named ID required')
  local row = find_action(r, { action = p.action, section = 0 }, ext_allowlist(r, h, true))
  assert(row.extension, 'Not an extension action')
  local entry = ext_authorize(r, h, { action = p.action, verifyExtension = true }, row)
  assert(entry.trial == true, 'Only an action on trial is checked this way')
  if row.dialog or row.contextDependent or row.script or row.custom or row.lifecycle then
    return {
      refused = 'flagged',
      flags = {
        dialog = row.dialog,
        contextDependent = row.contextDependent,
        script = row.script,
        custom = row.custom,
        lifecycle = row.lifecycle
      }
    }
  end
  local mode = p.mode or 'direct'
  local st = {
    action = p.action,
    id = row.id,
    mode = mode,
    fp = trial_fingerprint(r, proj),
    ctx = action_context(r, proj),
    toggle = row.toggle,
    undo = trial_undo(r, proj),
    sc = r.GetProjectStateChangeCount(proj),
    tg = trial_toggles(r),
    ini = trial_inis(r),
    dirs = trial_dirs(r, proj)
  }
  local token = string.format('%s-%d', tostring(r.time_precise()), row.id)
  trial_pending[token] = st
  if mode == 'post' then
    assert(r.APIExists('JS_WindowMessage_Post') and r.GetMainHwnd, 'js_ReaScriptAPI is needed to post the command')
    assert(r.JS_WindowMessage_Post(r.GetMainHwnd(), 'WM_COMMAND', row.id, 0, 0, 0), 'Posting the command failed')
    return {
      token = token,
      posted = true,
      fingerprintBefore = trial_sums(st.fp),
      contextBefore = st.ctx,
      toggleBefore = st.toggle,
      undoBefore = st.undo,
      stateChangeBefore = st.sc
    }
  end
  r.Main_OnCommandEx(row.id, 0, proj)
  return trial_finish(r, h, proj, token)
end

M.run_action = function(p, h)
  local r = h.reaper
  local proj = project(r, p, p.regionSeek == nil)
  local row = find_action(r, p, ext_allowlist(r, h, false))
  -- A server-side sound classification may reuse a just-inspected built-in command.
  -- Recheck its identity in the same REAPER call that checks the context and dispatches it.
  if p.inspectedNativeName then
    assert(
      row.section == 0
        and row.id == p.action
        and row.id ~= 40294
        and not row.namedId
        and not row.extension
        and not row.script
        and not row.custom
        and row.name == p.inspectedNativeName,
      'Inspected native action changed'
    )
  end
  assert(p.expectedStateChangeCount == r.GetProjectStateChangeCount(proj), 'Action project state changed')
  local actual = action_context(r, proj)
  assert(type(p.expectedContext) == 'table', 'Inspected action context required')
  for _, k in ipairs({ 'cursor', 'timeStart', 'timeEnd', 'editorTakeGuid' }) do
    assert(actual[k] == p.expectedContext[k], 'Action context changed: ' .. k)
  end
  for _, k in ipairs({ 'tracks', 'items' }) do
    assert(type(p.expectedContext[k]) == 'table' and #actual[k] == #p.expectedContext[k], 'Action selection changed')
    for i, v in ipairs(actual[k]) do
      assert(v == p.expectedContext[k][i], 'Action selection identity changed')
    end
  end
  assert(not row.lifecycle, 'Use project tool for project lifecycle')
  assert(not row.script and not row.custom, 'Uninspected scripts/custom macros need a separately registered operation')
  local entry = nil
  if row.extension then
    entry = ext_authorize(r, h, p, row)
  end
  -- The owner's decision (2026-11-25): actions that act on what is under the mouse pointer, has focus or was last touched are registered too.
  -- The caller sets the target first and states that with acknowledgeRisk:true.
  assert(
    not row.contextDependent or entry or p.acknowledgeRisk == true,
    'This action acts on what is under the mouse pointer, has focus or was last touched: set that target first (JS_Mouse_SetPosition, JS_Window_SetFocus) and pass acknowledgeRisk:true'
  )
  if p.expectedToggle ~= nil then
    assert(row.toggle == p.expectedToggle, 'Action toggle changed')
  end
  if p.regionSeek ~= nil then
    assert(type(p.regionSeek) == 'table', 'Region seek must be an object')
    local seek = p.regionSeek
    assert(type(p.expectedProject) == 'string' and type(p.expectedProjectId) == 'string', 'Project identity required')
    assert(
      row.section == 0 and not row.namedId and row.id >= 41761 and row.id <= 41800,
      'Region seek requires a numbered Main region action'
    )
    assert(type(seek.source) == 'table' and type(seek.target) == 'table', 'Source and target regions required')
    local source, target = seek.source, seek.target
    assert(
      type(target.number) == 'number'
        and target.number % 1 == 0
        and target.number >= 1
        and target.number <= 40
        and row.id == 41760 + target.number,
      'Region action and target number differ'
    )
    local english = row.name
    assert(
      english == string.format('Regions: Go to region %02d after current region finishes playing (smooth seek)', target.number),
      'Region action name changed'
    )
    assert(
      not row.dialog and not row.extension and not row.script and not row.custom and not row.lifecycle,
      'Unexpected region action type'
    )
    assert(
      p.rulerLane == nil and p.controlValue == nil and p.expectedTrackGuid == nil and not p.prepareWindowSection,
      'Incompatible region seek arguments'
    )
    assert(r.GetPlayStateEx(proj) == 1, 'Region seek requires normal playback, not stopped, paused or recording')
    assert(r.GetAllProjectPlayStates(proj) == 0, 'Other project tabs must be stopped')
    local function region(expected)
      assert(
        type(expected.guid) == 'string'
          and expected.guid ~= ''
          and type(expected.number) == 'number'
          and type(expected.start) == 'number'
          and type(expected['end']) == 'number'
          and expected.start < expected['end'],
        'Region identity and bounds required'
      )
      local obj = r.GetRegionOrMarker(proj, -1, expected.guid)
      assert(obj, 'Region GUID not found')
      local ok, guid = r.GetSetRegionOrMarkerInfo_String(proj, obj, 'GUID', '', false)
      local number = r.GetRegionOrMarkerInfo_Value(proj, obj, 'I_NUMBER')
      local start = r.GetRegionOrMarkerInfo_Value(proj, obj, 'D_STARTPOS')
      local finish = r.GetRegionOrMarkerInfo_Value(proj, obj, 'D_ENDPOS')
      assert(
        ok and guid == expected.guid and r.GetRegionOrMarkerInfo_Value(proj, obj, 'B_ISREGION') == 1,
        'Region GUID does not identify a region'
      )
      assert(
        number == expected.number
          and math.abs(start - expected.start) < 1e-8
          and math.abs(finish - expected['end']) < 1e-8,
        'Region number or bounds changed'
      )
      return { guid = guid, number = number, start = start, ['end'] = finish }
    end
    local src, dst = region(source), region(target)
    local function currentSource()
      local pos = r.GetPlayPosition2Ex(proj)
      local _, index = r.GetLastMarkerAndCurRegion(proj, pos)
      assert(index and index >= 0, 'Playback is outside a region')
      local cur = r.GetRegionOrMarker(proj, index, '')
      assert(cur, 'Current region unavailable')
      local ok, guid = r.GetSetRegionOrMarkerInfo_String(proj, cur, 'GUID', '', false)
      assert(
        ok and guid == src.guid and pos >= src.start and pos < src['end'],
        'Playback source region changed'
      )
      return pos
    end
    assert(r.GetPlayStateEx(proj) == 1 and r.GetAllProjectPlayStates(proj) == 0, 'Playback state changed')
    local before = currentSource()
    r.Main_OnCommandEx(row.id, 0, proj)
    return {
      action = row,
      regionSeek = {
        requested = true,
        source = src,
        target = dst,
        processingPositionBefore = before,
        processingPositionAfter = r.GetPlayPosition2Ex(proj),
        audiblePositionAfter = r.GetPlayPositionEx(proj),
        transitionVerified = false
      },
      contextAfter = action_context(r, proj),
      stateChangeCount = r.GetProjectStateChangeCount(proj),
      guiOperations = 0
    }
  end
  -- These numbered commands open a rename dialog. Use the project API only after
  -- checking both the exact action name and the current identity of the lane.
  if (row.section == 0 or row.section == 100) and row.id >= 43492 and row.id <= 43507 then
    local number = row.id - 43491
    local english = row.name
    assert(not row.namedId and english == 'Ruler: Rename ruler lane ' .. number, 'Ruler lane action name changed')
    local lane = p.rulerLane
    assert(
      type(lane) == 'table'
        and type(lane.expectedGuid) == 'string'
        and lane.expectedGuid ~= ''
        and type(lane.expectedName) == 'string'
        and type(lane.newName) == 'string',
      'Ruler lane rename requires expectedGuid, expectedName and newName'
    )
    assert(not lane.expectedName:find('%z') and not lane.newName:find('%z'), 'Ruler lane names cannot contain NUL')
    local index = number - 1
    local count = r.GetSetProjectInfo(proj, 'RULER_LANE_COUNT', 0, false)
    assert(index < count, 'Ruler lane does not exist')
    local guidKey = 'RULER_LANE_GUID:' .. index
    local nameKey = 'RULER_LANE_NAME:' .. index
    local guidOk, guid = r.GetSetProjectInfo_String(proj, guidKey, '', false)
    local nameOk, before = r.GetSetProjectInfo_String(proj, nameKey, '', false)
    assert(guidOk and guid ~= '' and guid == lane.expectedGuid, 'Ruler lane identity changed')
    assert(nameOk and before == lane.expectedName, 'Ruler lane name changed')
    if before ~= lane.newName then
      r.Undo_BeginBlock2(proj)
      local ok, err = pcall(function()
        assert(r.GetSetProjectInfo_String(proj, nameKey, lane.newName, true), 'Ruler lane rename failed')
        local readOk, after = r.GetSetProjectInfo_String(proj, nameKey, '', false)
        local currentGuidOk, currentGuid = r.GetSetProjectInfo_String(proj, guidKey, '', false)
        assert(
          readOk
            and after == lane.newName
            and currentGuidOk
            and currentGuid == guid
            and r.GetSetProjectInfo(proj, 'RULER_LANE_COUNT', 0, false) == count,
          'Ruler lane rename readback failed'
        )
      end)
      if not ok then
        local restored, restoreErr = pcall(function()
          local currentGuidOk, currentGuid = r.GetSetProjectInfo_String(proj, guidKey, '', false)
          assert(
            currentGuidOk
              and currentGuid == guid
              and r.GetSetProjectInfo(proj, 'RULER_LANE_COUNT', 0, false) == count,
            'Ruler lane rollback target changed'
          )
          assert(r.GetSetProjectInfo_String(proj, nameKey, before, true), 'Ruler lane rollback failed')
          local readOk, restoredName = r.GetSetProjectInfo_String(proj, nameKey, '', false)
          assert(readOk and restoredName == before, 'Ruler lane rollback readback failed')
        end)
        r.Undo_EndBlock2(proj, 'MCP: failed ruler lane rename', -1)
        if not restored then error(tostring(err) .. '; ' .. tostring(restoreErr)) end
        error(err)
      end
      r.Undo_EndBlock2(proj, 'MCP: rename ruler lane', -1)
    end
    return {
      action = row,
      nativeEquivalent = 'GetSetProjectInfo_String',
      laneNumber = number,
      laneGuid = guid,
      nameBefore = before,
      nameAfter = lane.newName,
      contextAfter = action_context(r, proj),
      stateChangeCount = r.GetProjectStateChangeCount(proj),
      guiOperations = 0
    }
  end
  assert(p.rulerLane == nil, 'rulerLane requires a numbered Main ruler-lane rename action')
  assert(
    not row.dialog or (entry and entry.dispatch == 'post'),
    'Parameterized dialog requires a direct API/data operation, not run_action'
  )
  assert(
    row.id ~= 1013
      and row.id ~= 40004
      and row.id ~= 40022
      and row.id ~= 40025
      and row.id ~= 40023
      and row.id ~= 40026
      and row.id ~= 40897,
    'Use the dedicated transport/project/save tool'
  )
  if row.section == 0 and row.id == 40294 then
    local t = touched_track(r, proj)
    assert(t and t.guid == p.expectedTrackGuid and t.recordArm == p.expectedRecordArm, 'Last touched recording target changed')
    r.Main_OnCommandEx(row.id, 0, proj)
    local after = touched_track(r, proj)
    assert(after and after.guid == t.guid and after.recordArm ~= t.recordArm, 'Record arming was not confirmed; command not repeated')
    return {
      action = row,
      targetBefore = t,
      targetAfter = after,
      contextAfter = action_context(r, proj),
      stateChangeCount = r.GetProjectStateChangeCount(proj),
      guiOperations = 0
    }
  end
  if row.section == 0 and row.id == 40914 then
    local first = r.GetSelectedTrack(proj, 0)
    assert(first and r.GetTrackGUID(first) == p.expectedTrackGuid, 'First selected track changed')
    r.Main_OnCommandEx(row.id, 0, proj)
    local after = touched_track(r, proj)
    assert(after and after.guid == p.expectedTrackGuid, 'Last touched track did not read back as selected')
    return {
      action = row,
      targetAfter = after,
      contextAfter = action_context(r, proj),
      stateChangeCount = r.GetProjectStateChangeCount(proj),
      guiOperations = 0
    }
  end
  if p.prepareWindowSection then
    local window = p.prepareWindowSection
    assert(row.section == 32063 or row.section == 32065, 'Window command unavailable')
    assert(r.GetToggleCommandStateEx(0, window.mainAction) == 1, 'Open the target window before changing its options')
    assert(r.APIExists('JS_Window_AddressFromHandle') and r.APIExists('JS_Localize'), 'Window identity API unavailable')
    return {
      action = row,
      mainHwnd = r.JS_Window_AddressFromHandle(r.GetMainHwnd()),
      title = r.JS_Localize(window.title, window.localization),
      toggleBefore = row.toggle
    }
  end
  local sendIndex, send = numbered_send_control(r, proj, row)
  if sendIndex ~= nil then
    assert(send, 'Inspect one selected last-touched track with the requested send slot')
    assert(type(p.controlValue) == 'number' and p.controlValue >= 0 and p.controlValue <= 1, 'Controller value out of range')
    assert(type(p.expectedControllerSend) == 'table', 'Inspected send reference required')
    for _, field in ipairs({ 'sourceGuid', 'destinationGuid', 'sendIndex', 'field', 'value' }) do
      assert(p.expectedControllerSend[field] == send[field], 'Send target or previous value changed: ' .. field)
    end
    assert(r.EnumProjects(-1, '') == proj, 'OSC destination project changed')
    r.OscLocalMessageToHost('/action/' .. row.id .. '/cc', p.controlValue)
    local _, after = numbered_send_control(r, proj, row)
    return {
      action = row,
      sendBefore = send,
      sendAfter = after,
      controlValue = p.controlValue,
      contextAfter = action_context(r, proj),
      stateChangeCount = r.GetProjectStateChangeCount(proj),
      guiOperations = 0
    }
  end
  assert(p.expectedControllerSend == nil, 'A numbered send controller is required')
  local targets, scope, property = controller_targets(r, proj, row)
  if targets then
    assert(type(p.controlValue) == 'number' and p.controlValue >= 0 and p.controlValue <= 1, 'Controller value out of range')
    assert(
      type(p.expectedControllerTargets) == 'table' and #targets > 0 and #targets == #p.expectedControllerTargets,
      'Inspect current controller targets before dispatch'
    )
    for i, target in ipairs(targets) do
      local expected = p.expectedControllerTargets[i]
      assert(expected.guid == target.guid and expected.value == target.value, 'Controller target or value changed')
    end
    assert(r.EnumProjects(-1, '') == proj, 'OSC destination project changed')
    r.OscLocalMessageToHost('/action/' .. row.id .. '/cc', p.controlValue)
    local after = controller_targets(r, proj, row)
    return {
      action = row,
      controllerScope = scope,
      controllerProperty = property,
      controlValue = p.controlValue,
      targetsBefore = targets,
      targetsAfter = after,
      contextAfter = action_context(r, proj),
      stateChangeCount = r.GetProjectStateChangeCount(proj),
      guiOperations = 0
    }
  end
  assert(
    p.expectedControllerTargets == nil,
    'Controller target list applies only to selected/master/last-touched track controllers'
  )
  if p.controlValue ~= nil then
    local fields = {
      [0] = { 'volume', 'D_VOL', 'expectedTrackVolume' },
      [1] = { 'pan', 'D_PAN', 'expectedTrackPan' },
      [6] = { 'mute', 'B_MUTE', 'expectedTrackMute' },
      [7] = { 'solo', 'I_SOLO', 'expectedTrackSolo' }
    }
    local number, control
    if row.id >= 20 and row.id <= 811 then
      number = (row.id - 20) // 8 + 1
      control = fields[(row.id - 20) % 8]
    elseif row.id >= 30002 and row.id <= 30100 then
      number = row.id - 30001
      control = { 'width', 'D_WIDTH', 'expectedTrackWidth' }
    end
    assert(row.section == 0, 'A Main controller action is required')
    assert(
      row.extension and entry and entry.valueInput or row.name:find('MIDI CC/OSC only', 1, true),
      'Numbered controller action label changed'
    )
    if not control or row.extension then
      -- Registered by kind: any other value-bearing action gets the absolute value and reports what changed.
      assert(type(p.controlValue) == 'number' and p.controlValue >= 0 and p.controlValue <= 1, 'Controller value out of range')
      assert(r.EnumProjects(-1, '') == proj, 'OSC destination project changed')
      local st = observe_begin(r, proj)
      r.OscLocalMessageToHost('/action/' .. row.id .. '/cc', p.controlValue)
      return {
        action = row,
        controlValue = p.controlValue,
        observed = observe_end(r, proj, st, row.id),
        contextAfter = action_context(r, proj),
        stateChangeCount = r.GetProjectStateChangeCount(proj),
        guiOperations = 0
      }
    end
    local tr = r.GetTrack(proj, number - 1)
    assert(tr and r.GetTrackGUID(tr) == p.expectedTrackGuid, 'Numbered track identity changed')
    local field, prop = control[1], control[2]
    if field == 'width' then
      local ok, _, _, mode = r.GetTrackUIPan(tr)
      assert(
        ok and mode == p.expectedPanMode and (mode == 5 or mode == 6),
        'Width action requires the inspected stereo or dual pan mode'
      )
      if mode == 6 then prop = 'D_DUALPANR' end
    end
    local before = r.GetMediaTrackInfo_Value(tr, prop)
    assert(before == p[control[3]], 'Numbered track value changed')
    assert(type(p.controlValue) == 'number' and p.controlValue >= 0 and p.controlValue <= 1, 'Controller value out of range')
    local current = r.EnumProjects(-1, '')
    assert(current == proj, 'OSC destination project changed')
    r.OscLocalMessageToHost('/action/' .. row.id .. '/cc', p.controlValue)
    return {
      action = row,
      trackGuid = p.expectedTrackGuid,
      trackNumber = number,
      controlValue = p.controlValue,
      [field .. 'Before'] = before,
      [field .. 'After'] = r.GetMediaTrackInfo_Value(tr, prop),
      contextAfter = action_context(r, proj),
      stateChangeCount = r.GetProjectStateChangeCount(proj),
      guiOperations = 0
    }
  end
  assert(
    not row.name:find('MIDI CC/OSC only', 1, true) and not (entry and entry.valueInput),
    'A value-bearing action requires controlValue (0 to 1)'
  )
  -- A numbered toggle acts on the current track order. Recheck the bound track before dispatch.
  if p.expectedTrackGuid and (row.section == 0 or row.section == 100) and row.id >= 22 and row.id <= 809 then
    local offset = (row.id - 22) % 8
    if offset < 4 then
      local track = r.GetTrack(proj, math.floor((row.id - 22) / 8))
      assert(track and r.GetTrackGUID(track) == p.expectedTrackGuid, 'Numbered toggle target changed')
      local property = ({ 'B_MUTE', 'I_SOLO', 'I_FXEN', 'I_RECARM' })[offset + 1]
      local expected = ({
        [0] = p.expectedTrackMute,
        [1] = p.expectedTrackSolo,
        [2] = p.expectedTrackFxEnabled,
        [3] = p.expectedRecordArm
      })[offset]
      if expected ~= nil then
        assert(r.GetMediaTrackInfo_Value(track, property) == expected, 'Numbered toggle state changed')
      end
    end
  end
  local oldTracks = {}
  for i = 0, r.CountTracks(proj) - 1 do
    oldTracks[r.GetTrackGUID(r.GetTrack(proj, i))] = true
  end
  local undoBefore = r.Undo_CanUndo2(proj)
  local watch = p.observe ~= false and observe_begin(r, proj) or nil
  if entry and entry.dispatch == 'post' and row.section == 0 and not entry.trial then
    assert(
      r.APIExists('JS_WindowMessage_Post') and r.GetMainHwnd,
      'js_ReaScriptAPI is needed to send this action without waiting'
    )
    local st = watch or observe_begin(r, proj)
    st.row = row
    st.extension = {
      library = entry.library,
      class = entry.class,
      gate = entry.gate or 'open',
      dispatch = 'post'
    }
    local token = string.format('%s-%d', tostring(r.time_precise()), row.id)
    action_pending[token] = st
    assert(r.JS_WindowMessage_Post(r.GetMainHwnd(), 'WM_COMMAND', row.id, 0, 0, 0), 'Posting the command failed')
    return { action = row, posted = true, token = token }
  end
  -- The native action records its own undo point, exactly as when pressed by the user.
  -- A forced wrapper (-1 flags) marked projects dirty even for view-only actions.
  if row.section == 0 or row.section == 100 then
    r.Main_OnCommandEx(row.id, 0, proj)
  elseif row.section == 32060 or row.section == 32061 then
    local editor = r.MIDIEditor_GetActive()
    assert(editor, 'No MIDI editor open. Use native MIDI APIs without opening a window.')
    local take = r.MIDIEditor_GetTake(editor)
    assert(take and r.ValidatePtr2(proj, take, 'MediaItem_Take*'), 'MIDI editor belongs to another project')
    r.MIDIEditor_OnCommand(editor, row.id)
  else
    error('This action section has no headless dispatch; use its native API equivalent')
  end
  local added = {}
  for i = 0, r.CountTracks(proj) - 1 do
    local tr = r.GetTrack(proj, i)
    if not oldTracks[r.GetTrackGUID(tr)] then
      added[#added + 1] = tr
    end
  end
  if #added > 0 then
    r.Undo_BeginBlock2(proj)
    local ok, err = pcall(function()
      assert(r.set_config_var_string('vzoom3', '2', 0) ~= 0, 'Small zoom failed')
      for _, tr in ipairs(added) do
        r.SetMediaTrackInfo_Value(tr, 'I_HEIGHTOVERRIDE', 0)
        r.SetMediaTrackInfo_Value(tr, 'B_HEIGHTLOCK', 0)
      end
      r.TrackList_AdjustWindows(false)
    end)
    r.Undo_EndBlock2(proj, 'MCP: Small view for new tracks', 1)
    if not ok then error(err) end
  end
  -- The read-back an extension action is judged by: undo point (label before/after), toggle before/after, selection/cursor/time range.
  local observed = watch and observe_end(r, proj, watch, row.id) or nil
  return {
    action = row,
    toggleBefore = row.toggle,
    toggleAfter = r.GetToggleCommandStateEx(row.section, row.id),
    undoBefore = undoBefore,
    undoAfter = r.Undo_CanUndo2(proj),
    observed = observed,
    contextAfter = action_context(r, proj),
    extension = entry and {
      library = entry.library,
      class = entry.class,
      gate = entry.gate or 'open',
      trial = entry.trial == true
    } or nil,
    stateChangeCount = r.GetProjectStateChangeCount(proj),
    guiOperations = 0
  }
end

-- Explicit experimental batch: only previously verified, sound-neutral display toggles.
-- Every execution, including restoration, goes through the ordinary guarded action path.
local DISPLAY_TOGGLE_BATCH = {
  [40258] = { 'View: Toggle displaying labels above/within media items', 'labelitems2', 8 },
  [40651] = { 'View: Toggle show/hide item labels', 'itemtexthide', 1 },
  [40691] = { 'View: Toggle show media cues in items', 'cueitems', 1 },
  [43642] = { 'View: Toggle show/hide media item timebase buttons', 'itemicons', 4194304 },
  [43643] = { 'View: Toggle show/hide media item timebase buttons if overridden for the track or item', 'itemicons', 8388608 },
}

local function batch_equal(a, b)
  if type(a) ~= type(b) then return false end
  if type(a) ~= 'table' then return a == b end
  for k, v in pairs(a) do
    if not batch_equal(v, b[k]) then return false end
  end
  for k in pairs(b) do
    if a[k] == nil then return false end
  end
  return true
end

local function batch_diff(a, b)
  local out = {}
  for k, v in pairs(a) do
    if not batch_equal(v, b[k]) then
      out[k] = { before = v, after = b[k] }
    end
  end
  for k, v in pairs(b) do
    if a[k] == nil then
      out[k] = { after = v }
    end
  end
  return out
end

M.run_display_toggle_batch = function(p, h)
  local r = h.reaper
  local proj = project(r, p, true)
  assert(
    type(p.actions) == 'table' and #p.actions >= 1 and #p.actions <= 5,
    'Expected one to five approved display switches'
  )
  assert(
    type(p.observationSettings) == 'table' and #p.observationSettings > 50,
    'Observed numeric settings required'
  )
  local ids, seen = {}, {}
  for _, request in ipairs(p.actions) do
    assert(
      type(request) == 'table'
        and type(request.id) == 'number'
        and DISPLAY_TOGGLE_BATCH[request.id]
        and not seen[request.id],
      'Unapproved or duplicate display switch'
    )
    local policy = DISPLAY_TOGGLE_BATCH[request.id]
    seen[request.id] = true
    ids[#ids + 1] = request.id
    assert(
      request.name == policy[1]
        and (request.expectedToggle == 0 or request.expectedToggle == 1)
        and type(request.expectedSetting) == 'string',
      'Expected identity, toggle and setting required'
    )
    local keyFound = false
    for _, key in ipairs(p.observationSettings) do
      if key == policy[2] then
        keyFound = true
      end
    end
    assert(keyFound, 'Required configuration key is not monitored')
  end
  local function snap()
    return M.get_action_snapshot({
      expectedProject = p.expectedProject,
      expectedProjectId = p.expectedProjectId,
      section = 'main',
      actions = ids,
      observationSettings = p.observationSettings,
      includeLoop = true
    }, h)
  end
  local function stable(s)
    return {
      fingerprint = s.fingerprint,
      config = s.numericConfiguration,
      context = s.context,
      loop = s.loopRange
    }
  end
  local initial = snap()
  assert(
    initial.stateChangeCount == p.expectedStateChangeCount and batch_equal(initial.context, p.expectedContext),
    'Initial action state or context changed'
  )
  for i, request in ipairs(p.actions) do
    local action, policy = initial.actions[i], DISPLAY_TOGGLE_BATCH[request.id]
    assert(
      action.id == request.id
        and action.section == 0
        and action.name == policy[1]
        and not action.namedId
        and not action.extension
        and not action.script
        and not action.custom
        and not action.dialog
        and not action.lifecycle
        and not action.contextDependent,
      'Action identity or safety changed'
    )
    assert(
      action.toggle == request.expectedToggle and initial.numericConfiguration[policy[2]] == request.expectedSetting,
      'Action toggle or setting changed'
    )
    assert(math.tointeger(tonumber(request.expectedSetting)), 'Configuration value is not an integer')
  end
  local results = {}
  local aborted = false
  local executed = 0
  for i, request in ipairs(p.actions) do
    local policy = DISPLAY_TOGGLE_BATCH[request.id]
    local before = snap()
    local current = before.actions[i]
    if current.toggle ~= request.expectedToggle
      or before.numericConfiguration[policy[2]] ~= request.expectedSetting
      or not batch_equal(stable(initial), stable(before))
    then
      results[#results + 1] = {
        action = request.id,
        name = request.name,
        notExecuted = true,
        reason = 'State changed before action'
      }
      aborted = true
      break
    end
    local function invoke(s)
      local row = s.actions[i]
      return M.run_action({
        expectedProject = p.expectedProject,
        expectedProjectId = p.expectedProjectId,
        section = 'main',
        action = request.id,
        expectedStateChangeCount = s.stateChangeCount,
        expectedContext = s.context,
        expectedToggle = row.toggle,
        inspectedNativeName = row.name
      }, h)
    end
    executed = executed + 1
    local ok, err = pcall(invoke, before)
    local readOk, after = pcall(snap)
    if not readOk then
      results[#results + 1] = {
        action = request.id,
        name = request.name,
        reason = 'Readback failed after action: ' .. tostring(after),
        actionError = not ok and tostring(err) or nil
      }
      aborted = true
      break
    end
    local restoreOk, restoreErr = true, nil
    if after.actions[i].toggle ~= request.expectedToggle then
      restoreOk, restoreErr = pcall(invoke, after)
    end
    local finalOk, restored = pcall(snap)
    if not finalOk then
      results[#results + 1] = {
        action = request.id,
        name = request.name,
        before = before,
        after = after,
        reason = 'Readback failed after restoration: ' .. tostring(restored),
        actionError = not ok and tostring(err) or nil,
        restoreError = not restoreOk and tostring(restoreErr) or nil
      }
      aborted = true
      break
    end
    local changes = batch_diff(before.numericConfiguration, after.numericConfiguration)
    local others = true
    for j, a in ipairs(before.actions) do
      if j ~= i and a.toggle ~= after.actions[j].toggle then
        others = false
      end
    end
    local rawAfter = after.numericConfiguration[policy[2]]
    local afterNumber = rawAfter and tonumber(rawAfter)
    local afterInt = afterNumber and math.tointeger(afterNumber)
    local settingMatched = afterInt ~= nil and (math.tointeger(tonumber(request.expectedSetting)) ~ afterInt) == policy[3]
    for key in pairs(changes) do
      if key ~= policy[2] then
        settingMatched = false
      end
    end
    local unchanged = batch_equal(before.fingerprint, after.fingerprint)
      and batch_equal(before.context, after.context)
      and batch_equal(before.loopRange, after.loopRange)
      and others
    local returned = batch_equal(stable(before), stable(restored))
      and restored.actions[i].toggle == request.expectedToggle
    for j, a in ipairs(before.actions) do
      if a.toggle ~= restored.actions[j].toggle then
        returned = false
      end
    end
    local expected = {
      toggled = 1 - request.expectedToggle,
      settingMatched = true,
      projectPreserved = true,
      restored = true
    }
    local actual = {
      toggled = after.actions[i].toggle,
      settingMatched = settingMatched and true or false,
      projectPreserved = unchanged,
      restored = returned
    }
    local passed = ok and restoreOk and batch_equal(expected, actual)
    results[#results + 1] = {
      action = request.id,
      name = request.name,
      expected = expected,
      actual = actual,
      settings = changes,
      projectDiff = batch_diff(before.fingerprint, after.fingerprint),
      before = before,
      after = after,
      restored = restored,
      verified = passed,
      actionError = not ok and tostring(err) or nil,
      restoreError = not restoreOk and tostring(restoreErr) or nil
    }
    if not passed then
      aborted = true
      break
    end
  end
  return {
    results = results,
    aborted = aborted,
    requested = #p.actions,
    executed = executed,
    guiOperations = 0
  }
end

M.get_transport_state = function(p, h)
  local r = h.reaper
  local proj = project(r, p, false)
  return {
    playState = r.GetPlayStateEx(proj),
    cursor = r.GetCursorPositionEx(proj),
    playPosition = r.GetPlayPositionEx(proj)
  }
end

local function recording_stop_action(r)
  local section = assert(r.SectionFromUniqueID(0), 'Main action section unavailable')
  local name = r.kbd_getTextFromCmd(40667, section)
  local english = type(name) == 'string' and name or ''
  assert(english == 'Transport: Stop (save all recorded media)', 'Safe recording stop action missing or changed')
  return 40667
end

M.transport = function(p, h)
  local r = h.reaper
  local proj = project(r, p, false)
  assert(p.expectedProject, 'Project identity required')
  local recordingStop = false
  if p.action == 'stop' then
    if (r.GetPlayStateEx(proj) & 4) ~= 0 then
      r.Main_OnCommandEx(recording_stop_action(r), 0, proj)
      recordingStop = true
    else
      r.OnStopButtonEx(proj)
    end
  elseif p.action == 'pause' then
    r.OnPauseButtonEx(proj)
  elseif p.action == 'play' then
    r.OnPlayButtonEx(proj)
  elseif p.action == 'record' then
    assert(r.GetAllProjectPlayStates(0) == 0, 'Stop before recording')
    recording_stop_action(r)
    local armed = false
    for i = 0, r.CountTracks(proj) - 1 do
      if r.GetMediaTrackInfo_Value(r.GetTrack(proj, i), 'I_RECARM') == 1 then
        armed = true
      end
    end
    assert(armed, 'No armed tracks')
    r.CSurf_OnRecord()
  end
  local result = M.get_transport_state(p, h)
  if recordingStop then
    assert((result.playState & 4) == 0, 'Recording did not stop')
    result.recordingStopped = true
    result.recordedMedia = 'save all'
    result.projectSaved = false
  end
  return result
end

M.set_cursor_position = function(p, h)
  local r = h.reaper
  local proj = project(r, p, false)
  assert(p.expectedProject, 'Project identity required')
  r.SetEditCurPos2(proj, p.position, false, false)
  return { position = r.GetCursorPositionEx(proj) }
end

M.save_project = function(p, h)
  local r = h.reaper
  local proj, path = project(r, p, true)
  assert(path ~= '', 'Use project save_as for a new project')
  r.Main_SaveProject(proj, false)
  assert(r.IsProjectDirty(proj) == 0, 'Project remains unsaved')
  return { project = path, saved = true }
end

M.undo_project = function(p, h)
  local r = h.reaper
  local proj = project(r, p, true)
  local label = r.Undo_CanUndo2(proj)
  assert(label, 'Nothing to undo')
  assert(
    p.expectedStateChangeCount == r.GetProjectStateChangeCount(proj) and label == p.expectedLabel,
    'Undo history changed'
  )
  r.Undo_DoUndo2(proj)
  return {
    undone = label,
    next = r.Undo_CanUndo2(proj),
    redo = r.Undo_CanRedo2(proj)
  }
end

M.redo_project = function(p, h)
  local r = h.reaper
  local proj = project(r, p, true)
  local label = r.Undo_CanRedo2(proj)
  assert(label, 'Nothing to redo')
  assert(
    p.expectedStateChangeCount == r.GetProjectStateChangeCount(proj) and label == p.expectedLabel,
    'Redo history changed'
  )
  r.Undo_DoRedo2(proj)
  return {
    redone = label,
    next = r.Undo_CanRedo2(proj)
  }
end

M.add_track = function(p, h)
  local r = h.reaper
  local proj = project(r, p, true)
  local index = p.index or r.CountTracks(proj)
  assert(index >= 0 and index <= r.CountTracks(proj), 'Track index out of range')
  r.Undo_BeginBlock2(proj)
  r.InsertTrackInProject(proj, index, 1)
  local t = r.GetTrack(proj, index)
  if p.name then
    r.GetSetMediaTrackInfo_String(t, 'P_NAME', p.name, true)
  end
  r.SetMediaTrackInfo_Value(t, 'I_HEIGHTOVERRIDE', 0)
  r.SetMediaTrackInfo_Value(t, 'B_HEIGHTLOCK', 0)
  assert(r.set_config_var_string('vzoom3', '2', 0) ~= 0, 'Small zoom failed')
  r.TrackList_AdjustWindows(false)
  r.Undo_EndBlock2(proj, 'MCP: add track', -1)
  return trackrow(r, t, index)
end

M.delete_track = function(p, h)
  local r = h.reaper
  local proj = project(r, p, true)
  local t, index = track(r, proj, p.track)
  assert(index >= 0, 'Cannot delete master')
  assert(r.GetTrackGUID(t) == p.expectedGuid, 'Track GUID changed')
  r.Undo_BeginBlock2(proj)
  r.DeleteTrack(t)
  r.Undo_EndBlock2(proj, 'MCP: delete track', -1)
  return { deleted = p.expectedGuid, remaining = r.CountTracks(proj) }
end

M.set_track_property = function(p, h)
  local r = h.reaper
  local proj = project(r, p, true)
  local t, index = track(r, proj, p.track)
  assert(r.GetTrackGUID(t) == p.expectedGuid, 'Track GUID changed')
  local keys = {
    volume = 'D_VOL',
    pan = 'D_PAN',
    mute = 'B_MUTE',
    solo = 'I_SOLO',
    recordArm = 'I_RECARM',
    input = 'I_RECINPUT',
    phase = 'B_PHASE'
  }
  local key = assert(keys[p.property], 'Unsupported property')
  local before = r.GetMediaTrackInfo_Value(t, key)
  assert(p.expected == nil or p.expected == before, 'Property changed')
  local v = p.property == 'volume' and 10 ^ (p.value / 20) or p.value
  if p.property == 'pan' then
    assert(v >= -1 and v <= 1, 'Pan out of range')
  elseif p.property == 'volume' then
    assert(p.value >= -150 and p.value <= 24, 'Volume out of range')
  end
  r.Undo_BeginBlock2(proj)
  assert(r.SetMediaTrackInfo_Value(t, key, v), 'Track write failed')
  r.Undo_EndBlock2(proj, 'MCP: track ' .. p.property, -1)
  return {
    before = before,
    after = r.GetMediaTrackInfo_Value(t, key),
    unit = p.property == 'volume' and 'linear gain; input was dB' or 'native',
    track = trackrow(r, t, index)
  }
end

M.list_media_items = function(p, h)
  local r = h.reaper
  local proj = project(r, p, false)
  local t = track(r, proj, p.track)
  local items = {}
  for i = 0, r.CountTrackMediaItems(t) - 1 do
    local item = r.GetTrackMediaItem(t, i)
    local _, guid = r.GetSetMediaItemInfo_String(item, 'GUID', '', false)
    local take = r.GetActiveTake(item)
    local tg, name
    if take then
      _, tg = r.GetSetMediaItemTakeInfo_String(take, 'GUID', '', false)
      name = r.GetTakeName(take)
    end
    items[#items + 1] = {
      index = i,
      guid = guid,
      position = r.GetMediaItemInfo_Value(item, 'D_POSITION'),
      length = r.GetMediaItemInfo_Value(item, 'D_LENGTH'),
      selected = r.IsMediaItemSelected(item),
      takeGuid = tg,
      name = name,
      isMIDI = take and r.TakeIsMIDI(take) or false
    }
  end
  return { items = items }
end

M.get_selected_tracks = function(p, h)
  local r = h.reaper
  local proj = project(r, p, false)
  local tracks = {}
  for i = 0, r.CountSelectedTracks2(proj, true) - 1 do
    local t = r.GetSelectedTrack2(proj, i, true)
    tracks[#tracks + 1] = { guid = r.GetTrackGUID(t) }
  end
  return { tracks = tracks }
end

M.set_selected_tracks = function(p, h)
  local r = h.reaper
  local proj = project(r, p, false)
  assert(p.expectedProject, 'Project identity required')
  local targets = {}
  for _, value in ipairs(p.tracks) do
    targets[#targets + 1] = track(r, proj, value)
  end
  for i = -1, r.CountTracks(proj) - 1 do
    r.SetTrackSelected(i == -1 and r.GetMasterTrack(proj) or r.GetTrack(proj, i), false)
  end
  for _, t in ipairs(targets) do
    r.SetTrackSelected(t, true)
  end
  return M.get_selected_tracks(p, h)
end

M.get_time_selection = function(p, h)
  local r = h.reaper
  local proj = project(r, p, false)
  local a, b = r.GetSet_LoopTimeRange2(proj, false, p.loop or false, 0, 0, false)
  return { start = a, ['end'] = b }
end

M.set_time_selection = function(p, h)
  local r = h.reaper
  local proj = project(r, p, false)
  assert(p.expectedProject, 'Project identity required')
  assert(p.start >= 0 and p['end'] >= p.start, 'Invalid range')
  r.GetSet_LoopTimeRange2(proj, true, p.loop or false, p.start, p['end'], false)
  return M.get_time_selection(p, h)
end

M.get_project_settings = function(p, h)
  local r = h.reaper
  local proj = project(r, p, false)
  local _, title = r.GetSetProjectInfo_String(proj, 'PROJECT_TITLE', '', false)
  local _, author = r.GetSetProjectInfo_String(proj, 'PROJECT_AUTHOR', '', false)
  return {
    sampleRate = r.GetSetProjectInfo(proj, 'PROJECT_SRATE', 0, false),
    useProjectSampleRate = r.GetSetProjectInfo(proj, 'PROJECT_SRATE_USE', 0, false) ~= 0,
    title = title,
    author = author,
    notes = r.GetSetProjectNotes(proj, false, ''),
    repeatEnabled = r.GetSetRepeatEx(proj, -1) == 1,
    tempo = (r.GetProjectTimeSignature2(proj))
  }
end

M.get_tempo_map = function(p, h)
  local r = h.reaper
  local proj = project(r, p, false)
  local markers = {}
  for i = 0, r.CountTempoTimeSigMarkers(proj) - 1 do
    local ok, time, measure, beat, bpm, num, den, linear = r.GetTempoTimeSigMarker(proj, i)
    assert(ok, 'Tempo marker disappeared')
    markers[#markers + 1] = {
      index = i,
      time = time,
      measure = measure,
      beat = beat,
      bpm = bpm,
      numerator = num,
      denominator = den,
      linear = linear
    }
  end
  return {
    baseTempo = (r.GetProjectTimeSignature2(proj)),
    markers = markers
  }
end

local function midi_target(r, p, write)
  local proj = project(r, p, write)
  local take = r.GetMediaItemTakeByGUID(proj, p.takeGuid)
  assert(take and r.TakeIsMIDI(take), 'MIDI take GUID missing or not MIDI')
  local item = r.GetMediaItemTake_Item(take)
  local baseQN = r.TimeMap2_timeToQN(proj, r.GetMediaItemInfo_Value(item, 'D_POSITION'))
  if write then
    assert(p.expectedStateChangeCount == r.GetProjectStateChangeCount(proj), 'Project changed since MIDI inspection')
  end
  return proj, take, item, baseQN
end

local function midi_notes(r, take, baseQN, offset, limit)
  local _, count = r.MIDI_CountEvts(take)
  local notes = {}
  for i = offset, math.min(count - 1, offset + limit - 1) do
    local ok, selected, muted, a, b, channel, pitch, velocity = r.MIDI_GetNote(take, i)
    assert(ok, 'MIDI note disappeared')
    local start = r.MIDI_GetProjQNFromPPQPos(take, a) - baseQN
    local finish = r.MIDI_GetProjQNFromPPQPos(take, b) - baseQN
    notes[#notes + 1] = {
      index = i,
      start = start,
      length = finish - start,
      pitch = pitch,
      velocity = velocity,
      channel = channel,
      selected = selected,
      muted = muted,
      startPPQ = a,
      endPPQ = b
    }
  end
  return {
    total = count,
    offset = offset,
    notes = notes,
    units = 'Quarter-note beats relative to item start; source offsets and play rate are included'
  }
end

M.get_midi_notes = function(p, h)
  local r = h.reaper
  local proj, take, item, base = midi_target(r, p, false)
  local out = midi_notes(r, take, base, p.offset or 0, p.limit or 1000)
  out.stateChangeCount = r.GetProjectStateChangeCount(proj)
  out.takeGuid = p.takeGuid
  return out
end

M.get_midi_item_properties = function(p, h)
  local r = h.reaper
  local proj, take, item, base = midi_target(r, p, false)
  local _, guid = r.GetSetMediaItemInfo_String(item, 'GUID', '', false)
  local _, notes, cc, text = r.MIDI_CountEvts(take)
  return {
    itemGuid = guid,
    takeGuid = p.takeGuid,
    name = r.GetTakeName(take),
    position = r.GetMediaItemInfo_Value(item, 'D_POSITION'),
    length = r.GetMediaItemInfo_Value(item, 'D_LENGTH'),
    loopSource = r.GetMediaItemInfo_Value(item, 'B_LOOPSRC') ~= 0,
    playRate = r.GetMediaItemTakeInfo_Value(take, 'D_PLAYRATE'),
    startQN = base,
    noteCount = notes,
    ccCount = cc,
    textSysexCount = text,
    stateChangeCount = r.GetProjectStateChangeCount(proj)
  }
end

M.create_midi_item = function(p, h)
  local r = h.reaper
  local proj = project(r, p, true)
  assert(p.expectedStateChangeCount == r.GetProjectStateChangeCount(proj), 'Project changed')
  local t, index = track(r, proj, p.trackGuid)
  assert(index >= 0, 'Cannot create MIDI on master')
  assert(p.length > 0 and p.position >= 0, 'Invalid item bounds')
  r.Undo_BeginBlock2(proj)
  local item = r.CreateNewMIDIItemInProj(t, p.position, p.position + p.length, false)
  assert(item, 'MIDI creation failed')
  local take = r.GetActiveTake(item)
  if p.name then
    r.GetSetMediaItemTakeInfo_String(take, 'P_NAME', p.name, true)
  end
  local _, guid = r.GetSetMediaItemTakeInfo_String(take, 'GUID', '', false)
  r.Undo_EndBlock2(proj, 'MCP: create MIDI item', -1)
  return M.get_midi_item_properties({ takeGuid = guid }, h)
end

local function midi_write(p, h, mode)
  local r = h.reaper
  local proj, take, item, base = midi_target(r, p, true)
  local tasks, seen = {}, {}
  for _, input in ipairs(p.notes) do
    local n = {}
    if mode == 'edit' then
      assert(
        type(input.index) == 'number' and input.index % 1 == 0 and not seen[input.index],
        'Invalid/duplicate note index'
      )
      seen[input.index] = true
      local current = midi_notes(r, take, base, input.index, 1).notes[1]
      assert(current, 'Note index missing')
      for k, v in pairs(current) do
        n[k] = v
      end
    end
    for k, v in pairs(input) do
      n[k] = v
    end
    assert(type(n.start) == 'number' and type(n.length) == 'number' and n.length > 0, 'Note start/positive length required')
    assert(type(n.pitch) == 'number' and n.pitch % 1 == 0 and n.pitch >= 0 and n.pitch <= 127, 'MIDI pitch out of range')
    assert(type(n.velocity) == 'number' and n.velocity % 1 == 0 and n.velocity >= 1 and n.velocity <= 127, 'Velocity out of range')
    n.channel = n.channel or 0
    assert(n.channel % 1 == 0 and n.channel >= 0 and n.channel <= 15, 'MIDI channel out of range')
    n.a = (mode == 'edit' and input.start == nil) and n.startPPQ or r.MIDI_GetPPQPosFromProjQN(take, base + n.start)
    n.b = (mode == 'edit' and input.start == nil and input.length == nil)
      and n.endPPQ
      or r.MIDI_GetPPQPosFromProjQN(take, base + n.start + n.length)
    tasks[#tasks + 1] = n
  end
  local label = 'MCP: MIDI ' .. mode .. ' ' .. tostring(r.time_precise())
  r.Undo_BeginBlock2(proj)
  local ok, err = pcall(function()
    for _, n in ipairs(tasks) do
      if mode == 'insert' then
        assert(
          r.MIDI_InsertNote(take, n.selected or false, n.muted or false, n.a, n.b, n.channel, n.pitch, n.velocity, true),
          'Insert note failed'
        )
      else
        assert(
          r.MIDI_SetNote(take, n.index, n.selected or false, n.muted or false, n.a, n.b, n.channel, n.pitch, n.velocity, true),
          'Edit note failed'
        )
      end
    end
    r.MIDI_Sort(take)
  end)
  r.Undo_EndBlock2(proj, label, -1)
  if not ok then
    if r.Undo_CanUndo2(proj) == label then
      r.Undo_DoUndo2(proj)
    end
    local restored = r.GetMediaItemTakeByGUID(proj, p.takeGuid)
    if restored then
      r.MIDI_Sort(restored)
    end
    error(err)
  end
  return {
    changed = #tasks,
    mode = mode,
    takeGuid = p.takeGuid,
    stateChangeCount = r.GetProjectStateChangeCount(proj),
    readback = midi_notes(r, take, base, 0, math.min(1000, #tasks + 100))
  }
end

M.insert_midi_notes = function(p, h)
  return midi_write(p, h, 'insert')
end

M.edit_midi_notes = function(p, h)
  return midi_write(p, h, 'edit')
end

M.delete_midi_note = function(p, h)
  local r = h.reaper
  local proj, take = midi_target(r, p, true)
  local _, count = r.MIDI_CountEvts(take)
  assert(p.index >= 0 and p.index < count, 'Note missing')
  r.Undo_BeginBlock2(proj)
  assert(r.MIDI_DeleteNote(take, p.index), 'Note delete failed')
  r.MIDI_Sort(take)
  r.Undo_EndBlock2(proj, 'MCP: delete MIDI note', -1)
  return {
    deleted = p.index,
    noteCount = count - 1,
    stateChangeCount = r.GetProjectStateChangeCount(proj)
  }
end

-- Load optional English action-name map once per call (cached while file size is unchanged).
for key, handler in pairs(M) do
  M[key] = function(p, h)
    load_action_names(h)
    return handler(p, h)
  end
end

return M
