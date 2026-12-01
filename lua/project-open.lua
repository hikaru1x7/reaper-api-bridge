local M = {}

-- Check only the ordinary text container and its block boundaries; REAPER
-- remains responsible for interpreting the contents of a valid container.
function M.validate(path, trackItems)
  local file, why = io.open(path, 'rb')
  if not file then
    return nil, 'Cannot read project file: ' .. tostring(why)
  end

  local ok, err = pcall(function()
    local depth, started, finished = 0, false, false
    local track
    while true do
      local line, readError = file:read('*l')
      if not line then
        assert(not readError, readError)
        break
      end
      assert(not line:find('%z'), 'Project file is not ordinary text')
      line = line:gsub('\r$', '')
      if not started then
        line = line:gsub('^\239\187\191', '')
        assert(line:match('^<REAPER_PROJECT%s') or line == '<REAPER_PROJECT', 'Invalid project header')
        started = true
        depth = 1
      elseif finished then
        assert(line:match('^%s*$'), 'Unexpected content after project end')
      elseif line:match('^%s*>%s*$') then
        if depth == 2 then
          track = nil
        end
        depth = depth - 1
        assert(depth >= 0, 'Unexpected project block end')
        if depth == 0 then
          finished = true
        end
      elseif line:match('^%s*<[%w_]+[%s>]?') then
        if trackItems then
          if depth == 1 and (line:match('^%s*<TRACK%s') or line:match('^%s*<TRACK$')) then
            track = #trackItems + 1
            trackItems[track] = 0
          elseif depth == 2 and track and (line:match('^%s*<ITEM%s') or line:match('^%s*<ITEM$')) then
            trackItems[track] = trackItems[track] + 1
          end
        end
        depth = depth + 1
      end
    end
    assert(started and finished and depth == 0, 'Incomplete project file')
  end)

  file:close()
  if not ok then
    return nil, tostring(err)
  end
  return true
end

local function tabs(r)
  local out = {}
  for i = 0, 1000 do
    local p, path = r.EnumProjects(i, '')
    if not p then return out end
    out[#out + 1] = { project = p, path = path }
  end
  error('Too many project tabs to verify')
end

local function has(list, project)
  for _, tab in ipairs(list) do
    if tab.project == project then
      return true, tab.path
    end
  end
  return false
end

local function empty_state(r, project, path)
  if path ~= '' or r.IsProjectDirty(project) ~= 0 or r.CountTracks(project) ~= 0 then
    return nil
  end
  local master = r.GetMasterTrack(project)
  if not master
    or r.TrackFX_GetCount(master) ~= 0
    or r.CountProjectMarkers(project) ~= 0
    or r.CountTempoTimeSigMarkers(project) ~= 0
  then
    return nil
  end

  -- Empty projects expose the built-in tempo envelope on master. Other master
  -- envelopes still count as content, and tempo markers must be absent above.
  local tempoChunks = {}
  for i = 0, r.CountTrackEnvelopes(master) - 1 do
    local valid, chunk = r.GetEnvelopeStateChunk(r.GetTrackEnvelope(master, i), '', false)
    if not valid or not chunk:match('^<TEMPOENVEX[\r\n]') or chunk:find('\n%s*PT%s') then
      return nil
    end
    tempoChunks[#tempoChunks + 1] = chunk
  end

  local ok, chunk = r.GetTrackStateChunk(master, '', false)
  if not ok or type(chunk) ~= 'string' then return nil end
  return {
    change = r.GetProjectStateChangeCount(project),
    chunk = chunk,
    tempo = table.concat(tempoChunks, '\n')
  }
end

local function same_empty(r, project, path, initial)
  local now = empty_state(r, project, path)
  return now
    and initial
    and now.change == initial.change
    and now.chunk == initial.chunk
    and now.tempo == initial.tempo
end

local function path_key(path)
  return path:gsub('\\', '/'):lower()
end

function M.open(r, path, original, asTemplate)
  local trackItems = asTemplate and {} or nil
  local valid, why = M.validate(path, trackItems)
  if not valid then return nil, why end

  local before = tabs(r)
  local fresh, initial
  local ok, err = pcall(function()
    assert(has(before, original) and r.EnumProjects(-1, '') == original, 'Original tab changed before opening')
    r.Main_OnCommand(asTemplate and 41929 or 40859, 0)
    local freshPath
    fresh, freshPath = r.EnumProjects(-1, '')
    assert(fresh and not has(before, fresh), 'New project tab did not open; existing tab preserved')
    local after = tabs(r)
    assert(#after == #before + 1 and has(after, fresh), 'Cannot identify the new project tab')
    for _, tab in ipairs(before) do
      assert(has(after, tab.project), 'Existing tab changed while opening')
    end

    initial = empty_state(r, fresh, freshPath)
    assert(initial, 'New tab is not verifiably empty and clean')
    r.Main_openProject((asTemplate and 'template:' or 'noprompt:') .. path)

    local active, loadedPath = r.EnumProjects(-1, '')
    after = tabs(r)
    assert(active == fresh and #after == #before + 1 and has(after, fresh), 'Opened tab identity could not be verified')
    for _, tab in ipairs(before) do
      assert(has(after, tab.project), 'Existing tab changed while opening')
    end

    if asTemplate then
      assert(loadedPath == '' and r.CountTracks(active) == #trackItems, 'Expected an untitled project with the template track count')
      for i, count in ipairs(trackItems) do
        assert(r.CountTrackMediaItems(r.GetTrack(active, i - 1)) == count, 'Template item count differs')
      end
    else
      assert(type(loadedPath) == 'string' and path_key(loadedPath) == path_key(path), 'Opened project path could not be verified')
    end
  end)

  if ok then return true end

  local cleanupOk, cleanup = pcall(function()
    local now = tabs(r)
    local exists, freshPath = has(now, fresh)
    local closed = false
    if fresh and not has(before, fresh) and exists and same_empty(r, fresh, freshPath, initial) then
      r.SelectProjectInstance(fresh)
      local active, activePath = r.EnumProjects(-1, '')
      if active == fresh and same_empty(r, fresh, activePath, initial) then
        r.Main_OnCommand(40860, 0)
        closed = not has(tabs(r), fresh)
      end
    end
    if has(tabs(r), original) then
      r.SelectProjectInstance(original)
    end
    return closed and 'empty new tab closed' or 'new tab retained if present'
  end)

  return nil, tostring(err) .. '; ' .. (cleanupOk and cleanup or 'cleanup could not be verified: ' .. tostring(cleanup))
end

return M
