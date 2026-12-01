-- Shared render execution for render_start and the render_project
-- waiter. Independently written from the isolation idea in ADR 0006; no upstream
-- implementation copied. Windows CRT rename is the no-replace commit boundary.

local M = {}

local function normalized(path)
  assert(
    type(path) == 'string' and path:match('^[A-Za-z]:[/\\]') and not path:find('[\r\n%z;]'),
    'Render requires an absolute Windows drive path without semicolons'
  )
  local clean = path:gsub('\\', '/'):gsub('/+', '/'):gsub('/$', '')
  assert(not clean:sub(3):find(':', 1, true), 'Alternate data streams are not render targets')
  for part in clean:sub(4):gmatch('[^/]+') do
    assert(
      part ~= '.' and part ~= '..' and not part:find('[<>"|?*]') and not part:match('[%. ]$'),
      'Unsafe render path component'
    )
  end
  return clean:lower()
end

local function parent(path)
  local dir = assert(path:match('^(.*)[/\\][^/\\]+$'), 'Render target has no parent')
  return dir:match('^[A-Za-z]:$') and dir .. '/' or dir
end

local function basename(path)
  return path:match('[^/\\]+$')
end

local function same(a, b)
  if type(a) ~= type(b) then return false end
  -- Bridge JSON rounds native doubles; ignore only transport-scale precision.
  if type(a) == 'number' then
    return a == b or math.abs(a - b) <= 1e-12 * math.max(1, math.abs(a), math.abs(b))
  end
  if type(a) ~= 'table' then return a == b end
  for k, v in pairs(a) do
    if not same(v, b[k]) then return false end
  end
  for k in pairs(b) do
    if a[k] == nil then return false end
  end
  return true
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
      out[name:lower()] = name
      i = i + 1
    end
  end
  return out
end

local function absent(r, path)
  assert(not entries(r, parent(path))[basename(path):lower()], 'Render destination already exists: ' .. path)
end

local function size(path)
  local f = io.open(path, 'rb')
  if not f then return end
  local n = f:seek('end')
  f:close()
  return n
end

local function context(r, proj)
  local c = {
    tracks = {},
    items = {},
    cursor = r.GetCursorPositionEx(proj),
    dirty = r.GetSetProjectInfo(proj, 'DIRTY', 0, false),
    dirtyIndicator = r.IsProjectDirty(proj)
  }
  c.timeStart, c.timeEnd = r.GetSet_LoopTimeRange2(proj, false, false, 0, 0, false)
  c.loopStart, c.loopEnd = r.GetSet_LoopTimeRange2(proj, false, true, 0, 0, false)
  for i = -1, r.CountTracks(proj) - 1 do
    local t = i == -1 and r.GetMasterTrack(proj) or r.GetTrack(proj, i)
    if r.IsTrackSelected(t) then
      c.tracks[#c.tracks + 1] = r.GetTrackGUID(t)
    end
  end
  for i = 0, r.CountSelectedMediaItems(proj) - 1 do
    local _, guid = r.GetSetMediaItemInfo_String(r.GetSelectedMediaItem(proj, i), 'GUID', '', false)
    c.items[#c.items + 1] = guid
  end
  return c
end

function M.prepare(p, h, helpers)
  local r = h.reaper
  assert(r.GetOS():match('^Win'), 'Safe render commit is supported only on Windows (no-replace CRT os.rename required)')
  local proj, path = helpers.target(r, p)
  local settings = helpers.render_state(r, proj)

  assert(
    type(p.expectedStateChangeCount) == 'number' and p.expectedStateChangeCount == r.GetProjectStateChangeCount(proj),
    'Inspect the project state-change count before rendering'
  )
  assert(
    type(p.expectedSettings) == 'table'
      and same(settings.numbers, p.expectedSettings.numbers)
      and same(settings.strings, p.expectedSettings.strings),
    'Render settings changed; inspect get_render_settings first'
  )
  assert(
    #settings.targets > 0 and same(settings.targets, p.expectedTargets),
    'Render targets changed; inspect the exact output list first'
  )
  assert(settings.numbers.RENDER_ADDTOPROJ == 0, 'RENDER_ADDTOPROJ must be exactly 0')

  local flags = math.tointeger(settings.numbers.RENDER_SETTINGS)
  assert(flags and (flags & (8 << 16)) == 0, 'Parallel render via master is not supported by this render job')

  -- No input is sent to progress/plugin windows. Fail closed on a different
  -- native command rather than invoking an unidentified action.
  local label = r.kbd_getTextFromCmd(42230, r.SectionFromUniqueID(0)) or ''
  assert(
    label:lower():find('render project', 1, true) and label:lower():find('most recent render settings', 1, true),
    'Native render action 42230 is not identified on this build/language'
  )

  local outputDir = parent(settings.targets[1])
  local names = {}
  for _, file in ipairs(settings.targets) do
    local n = normalized(file)
    assert(normalized(parent(file)) == normalized(outputDir), 'All render targets must share one destination directory')
    assert(not names[n], 'Duplicate/case-colliding render target')
    names[n] = true
    absent(r, file)
  end

  local prefOK, prefRaw = r.get_config_var_string('renderclosewhendone')
  assert(prefOK and tonumber(prefRaw), 'Cannot inspect render progress/statistics preference')

  local before = context(r, proj)
  local snapshot = {
    project = path,
    projectId = tostring(proj),
    stateChangeCount = p.expectedStateChangeCount,
    settings = settings,
    context = before,
    preferences = { renderclosewhendone = prefRaw },
    os = r.GetOS(),
    commitPolicy = 'Windows same-volume os.rename; never remove destination'
  }

  local function revalidate()
    local current = helpers.target(r, p)
    assert(current == proj, 'Project changed after render acceptance')
    assert(r.GetProjectStateChangeCount(proj) == snapshot.stateChangeCount, 'Project edited after render acceptance')
    assert(same(helpers.render_state(r, proj), settings), 'Render settings/targets changed after acceptance')
    assert(same(context(r, proj), before), 'Selection, cursor, range or dirty state changed after acceptance')
    for _, file in ipairs(settings.targets) do
      absent(r, file)
    end
    local valid, raw = r.get_config_var_string('renderclosewhendone')
    assert(valid and raw == prefRaw, 'Render preference changed after acceptance')
  end

  local function execute(checkpoint)
    revalidate()
    local stage = outputDir .. '/.reaper-api-bridge-render-' .. p.jobId
    assert(not entries(r, outputDir)[basename(stage):lower()], 'Render staging directory already exists')
    assert(r.RecursiveCreateDirectory(stage, 0) ~= 0, 'Cannot create render staging directory')

    local result = {
      state = 'failed',
      files = {},
      stagedFiles = {},
      settingsRestored = false,
      guiInputOperations = 0,
      audioQuality = 'unverified',
      completion = 'unverified: cancellation may leave nonempty partial files',
      stagingDirectory = stage,
      dirtyBefore = before.dirty
    }
    checkpoint({ stagingDirectory = stage, restoration = 'pending' })

    local function setString(k, v)
      assert(r.GetSetProjectInfo_String(proj, k, v, true), 'Render setup rejected: ' .. k)
      local valid, actual = r.GetSetProjectInfo_String(proj, k, '', false)
      assert(valid and actual == v, 'Render setup readback failed: ' .. k)
    end

    local preferencesRestored = true
    local projectUnchanged = true
    local ok, err = pcall(function()
      setString('RENDER_FILE', stage)
      setString('RENDER_EXTRAFILEDIR', stage)
      local staged = helpers.render_state(r, proj)
      assert(#staged.targets == #settings.targets, 'Staged render target count differs')
      local allow = {}
      for i, file in ipairs(staged.targets) do
        assert(normalized(parent(file)) == normalized(stage), 'Render target escapes staging directory')
        assert(
          basename(file):lower() == basename(settings.targets[i]):lower(),
          'Staging changes output names; use a stable render filename pattern'
        )
        assert(not allow[normalized(file)], 'Staged render targets collide')
        allow[normalized(file)] = true
        absent(r, file)
        result.stagedFiles[#result.stagedFiles + 1] = {
          path = file,
          destination = settings.targets[i],
          committed = false
        }
      end

      checkpoint({ stagedFiles = result.stagedFiles })

      local function render()
        local counter = r.GetProjectStateChangeCount(proj)
        -- The documented RENDER_STATS action argument enables statistics during
        -- this render. Reading the cache after Main_OnCommandEx can return LENGTH
        -- only. Execute exactly once, within the existing preference guard.
        if p.collectStatistics then
          result.statistics = helpers.render_statistics(r, proj, false, 42230)
        else
          r.Main_OnCommandEx(42230, 0, proj)
        end
        projectUnchanged = r.GetProjectStateChangeCount(proj) == counter
      end

      -- Reuse the existing preference protection AND its exact restoration.
      -- Also close native progress safely when statistics were not requested.
      helpers.with_render_statistics(r, render, function(restored)
        preferencesRestored = restored
      end)
      if not projectUnchanged then
        error('Unexpected project edit during native render; output retained in staging for inspection')
      end

      local complete = true
      for _, file in ipairs(result.stagedFiles) do
        file.bytes = size(file.path)
        if not file.bytes or file.bytes <= 0 then
          complete = false
        end
      end
      if not complete then
        result.state = 'cancelled_or_failed'
        result.error = 'Native render returned without all nonempty outputs; no files promoted'
        return
      end

      -- All ancillary files are redirected into the private directory and retained.
      -- Only the exact inspected audio target list may leave this directory.
      result.state = 'output_produced'
    end)

    if not ok then
      result.state = 'failed'
      result.error = tostring(err)
    end

    -- Restore settings/context without save/undo. DIRTY is an official writable
    -- field; do not reset it if an unexpected project edit occurred during render.
    local restoreErrors = {}
    if not preferencesRestored then
      restoreErrors[#restoreErrors + 1] = 'renderclosewhendone preference restoration failed'
    end

    local function attempt(fn)
      local valid, why = pcall(fn)
      if not valid then
        restoreErrors[#restoreErrors + 1] = tostring(why)
      end
    end

    local validProject = r.ValidatePtr(proj, 'ReaProject*')
    if validProject then
      for k, v in pairs(settings.numbers) do
        attempt(function()
          if r.GetSetProjectInfo(proj, k, 0, false) ~= v then
            r.GetSetProjectInfo(proj, k, v, true)
          end
          assert(r.GetSetProjectInfo(proj, k, 0, false) == v, 'Cannot restore ' .. k)
        end)
      end

      for k, v in pairs(settings.strings) do
        attempt(function()
          local valid, actual = r.GetSetProjectInfo_String(proj, k, '', false)
          if not valid or actual ~= v then
            setString(k, v)
          end
        end)
      end

      attempt(function()
        local now = context(r, proj)
        if not same(now.tracks, before.tracks) then
          local wanted = {}
          for _, g in ipairs(before.tracks) do
            wanted[g] = true
          end
          for i = -1, r.CountTracks(proj) - 1 do
            local t = i == -1 and r.GetMasterTrack(proj) or r.GetTrack(proj, i)
            r.SetTrackSelected(t, wanted[r.GetTrackGUID(t)] == true)
          end
        end
        if not same(now.items, before.items) then
          local wanted = {}
          for _, g in ipairs(before.items) do
            wanted[g] = true
          end
          for i = 0, r.CountMediaItems(proj) - 1 do
            local item = r.GetMediaItem(proj, i)
            local _, g = r.GetSetMediaItemInfo_String(item, 'GUID', '', false)
            r.SetMediaItemSelected(item, wanted[g] == true)
          end
        end
        if now.timeStart ~= before.timeStart
          or now.timeEnd ~= before.timeEnd
          or now.loopStart ~= before.loopStart
          or now.loopEnd ~= before.loopEnd
        then
          r.GetSet_LoopTimeRange2(proj, true, false, before.timeStart, before.timeEnd, false)
          r.GetSet_LoopTimeRange2(proj, true, true, before.loopStart, before.loopEnd, false)
        end
        if now.cursor ~= before.cursor then
          r.SetEditCurPos2(proj, before.cursor, false, false)
        end
        if r.GetSetProjectInfo(proj, 'DIRTY', 0, false) ~= before.dirty then
          assert(projectUnchanged, 'Project edited during native render; dirty flag preserved for inspection')
          r.GetSetProjectInfo(proj, 'DIRTY', before.dirty, true)
        end
        assert(same(context(r, proj), before), 'Selection/range/cursor/dirty readback differs')
      end)

      result.dirtyAfter = r.GetSetProjectInfo(proj, 'DIRTY', 0, false)
    else
      restoreErrors[#restoreErrors + 1] = 'Project closed; restoration impossible'
    end

    result.settingsRestored = #restoreErrors == 0
    result.restoration = result.settingsRestored and 'verified' or 'failed'
    result.restoreErrors = restoreErrors
    if not result.settingsRestored then
      result.renderOutcome = result.state
      result.state = 'restore_failed'
    end

    checkpoint({
      restoration = result.restoration,
      settingsRestored = result.settingsRestored,
      dirtyAfter = result.dirtyAfter,
      stagedFiles = result.stagedFiles
    })

    if result.state == 'output_produced' then
      -- Journal intent before each no-replace move. If the host dies between the
      -- move and its following snapshot, promotionPending is explicitly uncertain.
      for _, file in ipairs(result.stagedFiles) do
        checkpoint({
          state = 'finalizing',
          promotionPending = { source = file.path, destination = file.destination },
          files = result.files,
          stagedFiles = result.stagedFiles
        })
        local moved, why = os.rename(file.path, file.destination) -- NEVER delete destination.
        if not moved then
          result.state = 'failed'
          result.error = 'No-replace commit failed; existing destinations preserved: ' .. tostring(why)
          result.conflictTarget = file.destination
          break
        end
        file.committed = true
        local bytes = size(file.destination)
        result.files[#result.files + 1] = {
          path = file.destination,
          bytes = bytes,
          ownership = 'committed by this job'
        }
        checkpoint({
          files = result.files,
          stagedFiles = result.stagedFiles,
          promotionPending = false
        })
        if not bytes or bytes <= 0 then
          result.state = 'failed'
          result.error = 'Committed file size unavailable or empty; inspect owned output'
          break
        end
      end
    end

    result.stagingContents = {}
    for _, name in pairs(entries(r, stage)) do
      local file = stage .. '/' .. name
      result.stagingContents[#result.stagingContents + 1] = { path = file, bytes = size(file) }
    end

    result.remainingFiles = {}
    for _, file in ipairs(result.stagedFiles) do
      if not file.committed then
        result.remainingFiles[#result.remainingFiles + 1] = file
      end
    end

    -- Retain all failed/partial/ancillary artifacts for inspection. Only an empty
    -- successful staging directory is eligible for removal.
    result.stagingRetained = true
    if result.state == 'output_produced' and next(entries(r, stage)) == nil then
      result.stagingRetained = not os.remove(stage)
    end

    result.note = 'File sizes prove output production only. Render cancellation/completeness and audio quality require separate confirmation. Never retry a job automatically.'
    return result
  end

  return snapshot, execute
end

return M
