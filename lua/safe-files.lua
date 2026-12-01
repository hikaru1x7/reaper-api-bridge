-- Windows CRT rename is the no-replace boundary; never unlink a destination.
-- This is not a lock against another process replacing an owned file afterwards.

local M = {}

function M.path(path)
  assert(
    type(path) == 'string' and path:match('^[A-Za-z]:[/\\]') and not path:find('[\r\n%z]'),
    'Absolute Windows drive path required'
  )
  local clean = path:gsub('\\', '/')
  assert(not clean:sub(3):find(':', 1, true), 'Alternate data streams are not supported')
  for part in clean:sub(4):gmatch('[^/]+') do
    local device = (part:match('^[^%.]+') or ''):upper()
    assert(
      part ~= '.'
        and part ~= '..'
        and not part:find('[<>"|?*]')
        and not part:match('[%. ]$')
        and device ~= 'CON'
        and device ~= 'PRN'
        and device ~= 'AUX'
        and device ~= 'NUL'
        and not device:match('^COM[1-9]$')
        and not device:match('^LPT[1-9]$'),
      'Unsafe Windows path component'
    )
  end
  local dir, name = clean:match('^(.*)/([^/]+)$')
  assert(dir and name, 'Destination filename required')
  return dir .. '/', name
end

local function entries(r, dir)
  local out = {}
  r.EnumerateFiles(dir, -1)
  r.EnumerateSubdirectories(dir, -1)
  for _, fn in ipairs({ r.EnumerateFiles, r.EnumerateSubdirectories }) do
    local i = 0
    while true do
      local name = fn(dir, i)
      if not name then break end
      out[name:lower()] = true
      i = i + 1
    end
  end
  return out
end

function M.absent(r, path)
  local dir, name = M.path(path)
  assert(not entries(r, dir)[name:lower()], 'Destination already exists: ' .. path)
end

function M.check_file(path)
  local saved = assert(io.open(path, 'rb'), 'Saved file unavailable')
  local size = saved:seek('end')
  local done, err = saved:close()
  assert(done, err)
  assert(size and size > 0, 'Save produced an empty file')
end

function M.create(r, path, produce)
  assert(r.GetOS():match('^Win'), 'No-replace saving requires Windows CRT os.rename')
  local dir, name = M.path(path)
  M.absent(r, path)

  local guid = r.genGuid():gsub('[{}%-]', '')
  assert(guid:match('^%x+$'), 'Invalid staging GUID')
  local temporary = dir .. '.reaper-api-bridge-save-' .. guid .. (name:match('%.[^%.]+$') or '.tmp')
  M.absent(r, temporary)

  -- Lua has no exclusive io.open mode. A fresh GUID and directory inspection
  -- avoid accidental reuse; hostile replacement of this name is not covered.
  local f = assert(io.open(temporary, 'wb'), 'Destination directory unavailable')
  local closed, closeError = f:close()
  local ok, result = pcall(function()
    assert(closed, closeError)
    produce(temporary)
    M.check_file(temporary)
    local renamed, why = os.rename(temporary, path)
    assert(renamed, 'Cannot commit new file (destination exists or rename failed): ' .. tostring(why))
    return path
  end)

  if not ok then
    local removed, why = os.remove(temporary)
    if not removed then
      result = tostring(result) .. '; staging cleanup failed: ' .. temporary .. ': ' .. tostring(why)
    end
    error(result, 0)
  end
  return result
end

function M.write_new(r, path, text)
  return M.create(r, path, function(temporary)
    local f = assert(io.open(temporary, 'wb'), 'Staged file unavailable')
    local ok, err = f:write(text)
    local closed, why = f:close()
    assert(ok, err)
    assert(closed, why)
  end)
end

-- With undo-file saving disabled REAPER can DELETE an existing destination
-- .rpp-UNDO even though it does not write a new one. Hide existing sidecars
-- during Save As, then restore by no-replace rename, including on failure.
function M.preserve_sidecars(r, path, work)
  local dir = M.path(path)
  local moved = {}
  local ok, result = pcall(function()
    for _, suffix in ipairs({ '-bak', '-UNDO' }) do
      local original = path .. suffix
      if r.file_exists(original) then
        local token = r.genGuid():gsub('[{}%-]', '')
        assert(token:match('^%x+$'), 'Invalid sidecar staging GUID')
        local temporary = dir .. '.reaper-api-bridge-save-' .. token .. '.sidecar'
        M.absent(r, temporary)
        local done, why = os.rename(original, temporary)
        assert(done, 'Cannot protect save sidecar: ' .. tostring(why))
        moved[#moved + 1] = { original = original, temporary = temporary }
      end
    end
    return work()
  end)

  local failures = {}
  for _, entry in ipairs(moved) do
    local done, why = os.rename(entry.temporary, entry.original)
    if not done then
      failures[#failures + 1] = entry.temporary .. ' -> ' .. entry.original .. ': ' .. tostring(why)
    end
  end

  assert(
    #failures == 0,
    'Sidecar restore failed; protected files retained: '
      .. table.concat(failures, '; ')
      .. (ok and '' or '; ' .. tostring(result))
  )
  if not ok then error(result, 0) end
  return result
end

-- Suppress backup/undo sidecar writes for this synchronous save only, including
-- backups associated with the source name. Do not alter save format/media flags.
-- Bit definitions: https://mespotin.uber.space/Ultraschall/Reaper_Config_Variables.html
-- Disable old-version/timestamp backups AND backup pruning; keep other flags,
-- including the in-memory multiple-redo-path setting (&256).
function M.with_native_save(r, work)
  local prefs = {}
  local masks = {
    saveopts = 1 | 16 | 32 | 512,
    saveundostatesproj = 1 | 2 | 8 | 16 | 512
  }
  for _, key in ipairs({ 'saveopts', 'saveundostatesproj' }) do
    local ok, raw = r.get_config_var_string(key)
    local value = ok and math.tointeger(tonumber(raw))
    assert(value, 'Cannot inspect save preference: ' .. key)
    prefs[#prefs + 1] = { key = key, raw = raw, value = value, mask = masks[key] }
  end

  local function set(pref, value)
    local status = r.set_config_var_string(pref.key, tostring(value), 0)
    local ok, actual = r.get_config_var_string(pref.key)
    assert(
      status ~= 0 and ok and tonumber(actual) == tonumber(value),
      'Save preference readback failed: ' .. pref.key
    )
  end

  local ok, result = pcall(function()
    for _, pref in ipairs(prefs) do
      set(pref, pref.value & ~pref.mask)
    end
    return work()
  end)

  local failures = {}
  for _, pref in ipairs(prefs) do
    local restored, why = pcall(set, pref, pref.raw)
    if not restored then
      failures[#failures + 1] = tostring(why)
    end
  end

  assert(
    #failures == 0,
    'Save preferences could not be restored: '
      .. table.concat(failures, '; ')
      .. (ok and '' or '; ' .. tostring(result))
  )
  if not ok then error(result, 0) end
  return result
end

function M.snapshot(r, proj)
  local active, path = r.EnumProjects(-1, '')
  assert(active == proj, 'Project changed')
  return {
    project = proj,
    path = path,
    dirty = r.IsProjectDirty(proj),
    rawDirty = r.GetSetProjectInfo(proj, 'DIRTY', 0, false),
    undo = r.Undo_CanUndo2(proj),
    redo = r.Undo_CanRedo2(proj)
  }
end

function M.check(r, before, restoreDirty)
  local active, path = r.EnumProjects(-1, '')
  assert(active == before.project and path == before.path, 'Save changed source project identity; inspect project')
  if restoreDirty and r.GetSetProjectInfo(before.project, 'DIRTY', 0, false) ~= before.rawDirty then
    r.GetSetProjectInfo(before.project, 'DIRTY', before.rawDirty, true)
  end
  assert(r.IsProjectDirty(before.project) == before.dirty, 'Source dirty state changed')
  assert(
    r.Undo_CanUndo2(before.project) == before.undo and r.Undo_CanRedo2(before.project) == before.redo,
    'Save changed undo history; inspect project'
  )
end

function M.project_copy(r, proj, path)
  local before = M.snapshot(r, proj)
  local ok, result = pcall(function()
    return M.with_native_save(r, function()
      return M.create(r, path, function(temporary)
        local saved, why = pcall(r.Main_SaveProjectEx, proj, temporary, 0)
        M.check(r, before, true)
        if not saved then error(why, 0) end
      end)
    end)
  end)
  M.check(r, before, true)
  if not ok then error(result, 0) end
  return before
end

return M
