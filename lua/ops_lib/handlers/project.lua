-- Project, track view, playrate, automation override, restart, and diagnostics handlers.

return function(common)
  local M = {}

  function M.inspect(_, host)
    return common.inspect(host.reaper)
  end

  function M.application_state(_, host)
    local r = host.reaper
    local _, path, id = common.current(r)
    return {
      project = path,
      projectId = id,
      tabs = common.restart_tabs(r),
      version = r.GetAppVersion(),
    }
  end

  function M.self_diagnostics(_, host)
    local r = host.reaper
    local base = r.GetResourcePath() .. '/Scripts/reaper-api-bridge/'
    local modules = {
      'bridge', 'json', 'core', 'files', 'processing', 'metadata', 'ops',
      'render-jobs', 'render-engine', 'safe-files', 'project-open', 'fx-parameters',
      'ops_lib/common',
      'ops_lib/native_api/init',
      'ops_lib/native_api/resolve',
      'ops_lib/native_api/guards',
      'ops_lib/native_api/postprocess',
      'ops_lib/handlers/project',
      'ops_lib/handlers/settings',
      'ops_lib/handlers/media_fx',
      'ops_lib/handlers/native_bridge',
    }
    local rows = {}
    for _, name in ipairs(modules) do
      local fn, err = loadfile(base .. name .. '.lua')
      rows[#rows + 1] = { module = name, syntaxValid = fn ~= nil, error = err }
    end
    return {
      version = r.GetAppVersion(),
      modules = rows,
      officialSettingsAPI = r.APIExists('set_config_var_string'),
      project = common.inspect(r),
    }
  end

  function M.project(p, host)
    local r = host.reaper
    local proj, path, id = common.current(r)
    local tabs = {}
    for i = 0, 1000 do
      local ptr, name = r.EnumProjects(i, '')
      if not ptr then break end
      tabs[#tabs + 1] = {
        project = name,
        projectId = tostring(ptr),
        dirty = r.IsProjectDirty(ptr),
        playState = r.GetPlayStateEx(ptr),
      }
    end

    if p.action == 'list' then
      return { tabs = tabs, active = id }
    end
    if p.expectedProject ~= path or p.expectedProjectId ~= id then
      return nil, 'Project changed; inspect again'
    end
    for _, tab in ipairs(tabs) do
      if tab.playState ~= 0 then
        return nil, 'Stop all project tabs first'
      end
    end

    if p.action == 'select' then
      for i = 0, #tabs - 1 do
        local ptr = r.EnumProjects(i, '')
        if tostring(ptr) == p.targetProjectId then
          r.SelectProjectInstance(ptr)
          return { selected = true, state = common.inspect(r) }
        end
      end
      return nil, 'Target project tab no longer exists'
    end

    local needsPath = p.action == 'open' or p.action == 'open_or_select' or p.action == 'open_template'
      or p.action == 'save_as' or p.action == 'save_copy' or p.action == 'duplicate'
    if needsPath then
      if type(p.path) ~= 'string'
        or not p.path:match('^[A-Za-z]:[/\\]')
        or p.path:lower():sub(-4) ~= '.rpp'
        or p.path:find('[\r\n%z]')
      then
        return nil, 'Absolute Windows .rpp path required'
      end
      if (p.action == 'open' or p.action == 'open_or_select' or p.action == 'open_template')
        and not r.file_exists(p.path)
      then
        return nil, 'Project file missing'
      end
    end

    if p.action == 'open_or_select' then
      assert(r.GetProjectStateChangeCount(proj) == p.expectedStateChangeCount, 'Project changed since inspection')
      local function key(value) return value:gsub('\\', '/'):lower() end
      local found
      for i = 0, #tabs - 1 do
        local ptr, file = r.EnumProjects(i, '')
        if key(file) == key(p.path) then
          assert(not found, 'Multiple project tabs have this path')
          found = ptr
        end
      end
      if found then
        r.SelectProjectInstance(found)
        assert(r.EnumProjects(-1, '') == found, 'Could not select existing tab')
        return { selected = true, state = common.inspect(r) }
      end
      local opener = dofile(r.GetResourcePath() .. '/Scripts/reaper-api-bridge/project-open.lua')
      if p.newTab ~= false then
        local ok, why = opener.open(r, p.path, proj)
        assert(ok, why)
        return { opened = true, newTab = true, state = common.inspect(r) }
      end
      assert(
        path ~= '' and r.file_exists(path) and common.config_number(r, 'undomaxmem') > 0 and r.IsProjectDirty(proj) == 0,
        'Current tab must be clean and saved before replacement'
      )
      local ok, why = opener.validate(p.path)
      assert(ok, why)
      r.Main_openProject('noprompt:' .. p.path)
      local active, loaded = r.EnumProjects(-1, '')
      assert(active and key(loaded) == key(p.path), 'Replacement project was not loaded; inspect tabs')
      for i = 0, #tabs - 1 do
        local ptr = r.EnumProjects(i, '')
        local expected = tabs[i + 1].projectId
        assert(
          ptr and ((expected == id and ptr == active) or (expected ~= id and tostring(ptr) == expected)),
          'Project tab order or identity changed'
        )
      end
      assert(not r.EnumProjects(#tabs, ''), 'Unexpected additional project tab')
      return { opened = true, newTab = false, previousProject = path, state = common.inspect(r) }
    end

    local function new_tab()
      r.Main_OnCommand(p.ignoreDefaultTemplate and 41929 or 40859, 0)
      local fresh, freshPath = r.EnumProjects(-1, '')
      assert(fresh, 'New project tab did not open')
      for _, tab in ipairs(tabs) do
        assert(tostring(fresh) ~= tab.projectId, 'New project tab did not open; existing tab preserved')
      end
      assert(freshPath == '' and r.IsProjectDirty(fresh) == 0, 'New tab has content or a filename; refusing to replace it')
      return fresh
    end

    if p.action == 'new' or p.action == 'open' or p.action == 'open_template' then
      if p.action == 'new' then
        new_tab()
      else
        local opener = dofile(r.GetResourcePath() .. '/Scripts/reaper-api-bridge/project-open.lua')
        local ok, why = opener.open(r, p.path, proj, p.action == 'open_template')
        if not ok then return nil, 'Project open failed: ' .. why end
      end
      common.set_small_zoom(r)
      r.TrackList_AdjustWindows(false)
      return { created = true, state = common.inspect(r), previousProjectId = id }
    elseif p.action == 'save_copy' or p.action == 'duplicate' then
      local safe = dofile(r.GetResourcePath() .. '/Scripts/reaper-api-bridge/safe-files.lua')
      local before = safe.project_copy(r, proj, p.path)
      if p.action == 'duplicate' then
        local opener = dofile(r.GetResourcePath() .. '/Scripts/reaper-api-bridge/project-open.lua')
        local ok, why = opener.open(r, p.path, proj)
        if not ok then return nil, 'Project copy retained at ' .. p.path .. '; open failed: ' .. why end
        common.set_small_zoom(r)
      end
      return {
        copied = true,
        file = p.path,
        sourceProject = path,
        sourceDirtyPreserved = r.IsProjectDirty(proj) == before.dirty,
        state = common.inspect(r),
      }
    elseif p.action == 'save_as' then
      local safe = dofile(r.GetResourcePath() .. '/Scripts/reaper-api-bridge/safe-files.lua')
      local before = safe.project_copy(r, proj, p.path)
      local ok, why = pcall(function()
        safe.preserve_sidecars(r, p.path, function()
          safe.with_native_save(r, function()
            r.Main_SaveProjectEx(proj, p.path, 8)
            safe.check_file(p.path)
          end)
        end)
      end)
      local after, afterPath = common.current(r)
      if not ok and after == proj and afterPath == path then
        safe.check(r, before, true)
      end
      if not ok
        or after ~= proj
        or afterPath:gsub('\\', '/'):lower() ~= p.path:gsub('\\', '/'):lower()
        or r.IsProjectDirty(proj) ~= 0
        or r.Undo_CanUndo2(proj) ~= before.undo
        or r.Undo_CanRedo2(proj) ~= before.redo
        or not r.file_exists(p.path)
      then
        return nil, 'Save-as switch failed; output retained at ' .. p.path .. '; inspect project and file contents: ' .. tostring(why)
      end
      return { saved = true, file = p.path, state = common.inspect(r) }
    elseif p.action == 'close' then
      assert(common.config_number(r, 'undomaxmem') > 0, 'Dirty tracking is disabled; cannot infer saved state for automatic close')
      if r.IsProjectDirty(proj) ~= 0 or path == '' then
        return nil, 'Only a clean saved project can be closed; save explicitly first'
      end
      r.Main_OnCommand(40860, 0)
      return { closed = true, previousProject = path, state = common.inspect(r) }
    end

    return nil, 'Unknown project operation'
  end

  function M.restart_prepare(p, host)
    local r = host.reaper
    local _, path, id = common.current(r)
    assert(path == p.expectedProject and id == p.expectedProjectId, 'Project changed')
    assert(common.config_number(r, 'undomaxmem') > 0, 'Dirty tracking is disabled; automatic shutdown is refused')
    local tabs = common.restart_tabs(r)
    assert(#tabs == #p.expectedTabs, 'Project tabs changed')
    for i, t in ipairs(tabs) do
      assert(
        t.path == p.expectedTabs[i].path
          and t.id == p.expectedTabs[i].id
          and t.dirty == 0
          and t.playState == 0
          and t.path ~= '',
        'Project tabs changed or contain unsaved work'
      )
    end
    local deadline = r.time_precise() + 0.4
    local function quit()
      if r.time_precise() < deadline then
        r.defer(quit)
        return
      end
      local latest = common.restart_tabs(r)
      if #latest ~= #tabs then return end
      for i, t in ipairs(latest) do
        if t.path ~= tabs[i].path or t.id ~= tabs[i].id or t.dirty ~= 0 or t.playState ~= 0 then
          return
        end
      end
      r.Main_OnCommand(40004, 0)
    end
    r.defer(quit)
    return { status = 'clean_exit_scheduled', tabs = tabs, guiOperations = 0 }
  end

  function M.restart_verify(p, host)
    return common.restart_state(host.reaper, p.previous, true)
  end

  function M.project_playrate(p, host)
    local r = host.reaper
    local proj, path, id = common.current(r)
    assert(path == p.expectedProject and id == p.expectedProjectId, 'Project changed')
    local before = r.Master_GetPlayRate(proj)
    if p.value == nil then
      return { value = before, stateChangeCount = r.GetProjectStateChangeCount(proj) }
    end
    assert(
      r.GetAllProjectPlayStates(0) == 0 and p.expectedStateChangeCount == r.GetProjectStateChangeCount(proj),
      'Stop transport and inspect current state'
    )
    assert(p.expected == before, 'Playrate changed')
    if p.dryRun or before == p.value then
      return { dryRun = p.dryRun, changed = false, before = before, after = p.value }
    end
    r.Undo_BeginBlock2(proj)
    r.CSurf_OnPlayRateChange(p.value)
    local after = r.Master_GetPlayRate(proj)
    local ok = math.abs(after - p.value) < 1e-9
    local restored
    if not ok then
      r.CSurf_OnPlayRateChange(before)
      restored = r.Master_GetPlayRate(proj)
    end
    r.Undo_EndBlock2(proj, 'MCP: project playback rate', -1)
    if not ok then
      error(
        'Playrate rejected; restored=' .. tostring(math.abs(restored - before) < 1e-9)
          .. '; actual=' .. tostring(restored) .. '; expectedOriginal=' .. tostring(before)
      )
    end
    return { changed = true, before = before, after = after, stateChangeCount = r.GetProjectStateChangeCount(proj) }
  end

  function M.automation_override(p, host)
    local r = host.reaper
    local proj, path, id = common.current(r)
    assert(path == p.expectedProject and id == p.expectedProjectId, 'Project changed')
    local before = r.GetGlobalAutomationOverride()
    if p.value == nil then
      return { value = before, scope = 'global', stateChangeCount = r.GetProjectStateChangeCount(proj) }
    end
    assert(r.GetAllProjectPlayStates(0) == 0, 'Stop all transports')
    assert(p.expected == before, 'Automation override changed')
    if p.dryRun or p.value == before then
      return { dryRun = p.dryRun, changed = false, before = before, after = p.value }
    end
    r.SetGlobalAutomationOverride(p.value)
    local after = r.GetGlobalAutomationOverride()
    if after ~= p.value then
      r.SetGlobalAutomationOverride(before)
      local restored = r.GetGlobalAutomationOverride()
      error(
        'Override rejected; restored=' .. tostring(restored == before)
          .. '; actual=' .. tostring(restored) .. '; expectedOriginal=' .. tostring(before)
      )
    end
    return { changed = true, before = before, after = after, scope = 'global; not project undoable' }
  end

  function M.small_view(p, host)
    local r = host.reaper
    local proj, path, id = common.current(r)
    if path ~= p.expectedProject or id ~= p.expectedProjectId then
      return nil, 'Project changed'
    end
    if r.GetPlayStateEx(proj) ~= 0 then
      return nil, 'Stop transport first'
    end
    local lookup = {}
    for i = -1, r.CountTracks(proj) - 1 do
      local t = i == -1 and r.GetMasterTrack(proj) or r.GetTrack(proj, i)
      lookup[r.GetTrackGUID(t)] = t
    end
    local targets, seen = {}, {}
    for _, guid in ipairs(p.trackGuids or {}) do
      if not lookup[guid] or seen[guid] then
        return nil, 'Unknown or duplicate GUID'
      end
      seen[guid] = true
      targets[#targets + 1] = lookup[guid]
    end
    if #targets == 0 then
      return nil, 'No tracks supplied'
    end
    if p.dryRun then
      return {
        dryRun = true,
        projectZoom = 2,
        trackGuids = p.trackGuids,
        scope = 'Project vertical zoom; supplied tracks height overrides cleared',
      }
    end
    r.Undo_BeginBlock2(proj)
    r.PreventUIRefresh(1)
    for _, t in ipairs(targets) do
      r.SetMediaTrackInfo_Value(t, 'B_HEIGHTLOCK', 0)
      r.SetMediaTrackInfo_Value(t, 'I_HEIGHTOVERRIDE', 0)
    end
    common.set_small_zoom(r)
    r.TrackList_AdjustWindows(false)
    r.UpdateArrange()
    r.PreventUIRefresh(-1)
    r.Undo_EndBlock2(proj, 'MCP: Small track view', -1)
    return { projectZoom = common.config_number(r, 'vzoom3'), state = common.inspect(r), saved = false }
  end

  function M.set_track_settings(p, host)
    local r = host.reaper
    local proj, path, id = common.current(r)
    if p.expectedProject ~= path or p.expectedProjectId ~= id then
      return nil, 'Project identity changed; inspect again'
    end
    if r.GetPlayStateEx(proj) ~= 0 then
      return nil, 'Stop transport before changing settings'
    end
    if type(p.updates) ~= 'table' or #p.updates == 0 or #p.updates > 128 then
      return nil, 'updates must contain 1..128 targets'
    end
    local lookup = {}
    for i = -1, r.CountTracks(proj) - 1 do
      local t = i == -1 and r.GetMasterTrack(proj) or r.GetTrack(proj, i)
      lookup[r.GetTrackGUID(t)] = { ptr = t, index = i }
    end
    local tasks, seen = {}, {}
    for _, u in ipairs(p.updates) do
      local t = lookup[u.trackGuid]
      if not t or seen[u.trackGuid] then
        return nil, 'Unknown or duplicate track GUID'
      end
      seen[u.trackGuid] = true
      local count = 0
      for k, v in pairs(u) do
        if k ~= 'trackGuid' then
          if not common.FIELDS[k] then return nil, 'Unknown setting: ' .. tostring(k) end
          if t.index == -1 and k ~= 'heightPixels' and k ~= 'heightLocked' then
            return nil, 'Setting not supported on master: ' .. k
          end
          if k == 'heightPixels' then
            if type(v) ~= 'number' or v % 1 ~= 0 or v < 0 or v > 2000 then
              return nil, 'Invalid heightPixels'
            end
          elseif type(v) ~= 'boolean' then
            return nil, 'Expected boolean: ' .. k
          end
          count = count + 1
        end
      end
      if count == 0 then return nil, 'No settings specified' end
      tasks[#tasks + 1] = { ptr = t.ptr, index = t.index, update = u, before = common.track_row(r, t.ptr, t.index) }
    end

    local preview = {}
    for _, t in ipairs(tasks) do
      preview[#preview + 1] = { before = t.before, requested = t.update }
    end
    if p.dryRun then
      return { dryRun = true, changes = preview }
    end

    local changed = false
    for _, t in ipairs(tasks) do
      for k, v in pairs(t.update) do
        if k ~= 'trackGuid' and t.before[k] ~= v then changed = true end
      end
      if t.update.autoArm == true and t.before.recordArm ~= (t.before.selected and 1 or 0) then
        changed = true
      end
    end
    if not changed then
      return { changed = false, state = common.inspect(r) }
    end

    r.Undo_BeginBlock2(proj)
    r.PreventUIRefresh(1)
    local ok, err = pcall(function()
      for _, t in ipairs(tasks) do
        if t.update.heightPixels ~= nil then
          assert(r.SetMediaTrackInfo_Value(t.ptr, 'I_HEIGHTOVERRIDE', t.update.heightPixels), 'Height write failed')
        end
        for k, v in pairs(t.update) do
          if k ~= 'trackGuid' and k ~= 'heightPixels' then
            assert(r.SetMediaTrackInfo_Value(t.ptr, common.FIELDS[k], v and 1 or 0), 'Setting write failed: ' .. k)
          end
        end
        if t.update.autoArm == true then
          assert(r.SetMediaTrackInfo_Value(t.ptr, 'I_RECARM', r.IsTrackSelected(t.ptr) and 1 or 0), 'Auto-arm synchronization failed')
        end
        for k, v in pairs(t.update) do
          if k ~= 'trackGuid' then
            local actual = r.GetMediaTrackInfo_Value(t.ptr, common.FIELDS[k])
            local want = k == 'heightPixels' and v or (v and 1 or 0)
            assert(actual == want, 'Readback mismatch: ' .. k)
          end
        end
      end
    end)

    local rollback = true
    if not ok then
      for _, t in ipairs(tasks) do
        for k in pairs(t.update) do
          if k ~= 'trackGuid' then
            local v = t.before[k]
            rollback = r.SetMediaTrackInfo_Value(t.ptr, common.FIELDS[k], k == 'heightPixels' and v or (v and 1 or 0)) and rollback
          end
        end
        if t.update.autoArm ~= nil then
          rollback = r.SetMediaTrackInfo_Value(t.ptr, 'I_RECARM', t.before.recordArm) and rollback
        end
      end
    end

    r.TrackList_AdjustWindows(false)
    r.UpdateArrange()
    r.PreventUIRefresh(-1)
    r.Undo_EndBlock2(proj, 'MCP: extra track settings', -1)
    if not ok then
      return nil, tostring(err) .. '; rollback=' .. tostring(rollback)
    end
    return { changed = true, before = preview, state = common.inspect(r), saved = false }
  end

  return M
end
