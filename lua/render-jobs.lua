-- Durable render journal. Single Lua owner; immutable numbered snapshots.
-- Node publishes active.json by exclusive hard-link, Lua releases it only after
-- a terminal snapshot. A timeout never releases admission or reruns work.

local M = {}

function M.new(r, json, ipc, instance)
  local root = ipc .. 'jobs/'
  r.RecursiveCreateDirectory(root, 0)

  local terminal = {
    output_produced = true,
    cancelled_or_failed = true,
    failed = true,
    restore_failed = true,
    interrupted = true
  }
  local pending

  local function read(path)
    local f = io.open(path, 'rb')
    if not f then return end
    local s = f:read('*a')
    f:close()
    return json.decode(s)
  end

  local function id(value)
    return type(value) == 'string' and #value == 36 and value:match('^[%da-f%-]+$')
  end

  local function latest(jobId)
    assert(id(jobId), 'Invalid render jobId')
    local dir = root .. jobId .. '/'
    r.EnumerateFiles(dir, -1)
    local last, index = nil, 0
    while true do
      local name = r.EnumerateFiles(dir, index)
      if not name then break end
      if name:match('^%d%d%d%d%d%d%d%d%.json$') and (not last or name > last) then
        last = name
      end
      index = index + 1
    end
    if last then
      return read(dir .. last), tonumber(last:sub(1, 8))
    end
  end

  local function save(state)
    local _, revision = latest(state.jobId)
    revision = (revision or 0) + 1
    state.updatedAt = os.time() * 1000
    local path = root .. state.jobId .. '/' .. string.format('%08d.json', revision)
    local tmp = path .. '.' .. r.genGuid() .. '.tmp'
    local f = assert(io.open(tmp, 'wb'), 'Cannot persist render state')
    assert(f:write(json.encode(state)))
    assert(f:close())
    assert(os.rename(tmp, path), 'Cannot publish render state')
  end

  local function owner()
    return read(root .. 'active.json')
  end

  local function release(jobId)
    local current = owner()
    if current and current.jobId == jobId then
      assert(os.remove(root .. 'active.json'), 'Cannot release render admission')
    end
  end

  local function finish(state)
    save(state)
    release(state.jobId)
  end

  local function interrupt(state, why)
    state.previousState = state.state
    state.state = 'interrupted'
    state.error = why
    state.restoration = 'unverified; inspect settings, staging and any promotionPending target'
    state.automaticRetry = false
    finish(state)
  end

  -- Startup is the only automatic recovery: record interruption, never execute it.
  r.EnumerateSubdirectories(root, -1)
  local dirs, index = {}, 0
  while true do
    local name = r.EnumerateSubdirectories(root, index)
    if not name then break end
    if id(name) then
      dirs[#dirs + 1] = name
    end
    index = index + 1
  end

  for _, name in ipairs(dirs) do
    local state = latest(name)
    if state and not terminal[state.state] then
      interrupt(state, 'Bridge restarted before a final result was persisted')
    end
    -- Render acknowledgement has no authority after restart; the journal is the
    -- result. Request IDs equal job IDs, so late receipts are owned and removable.
    if state then
      os.remove(ipc .. 'response-' .. state.jobId .. '.json')
      os.remove(ipc .. 'request-' .. state.jobId .. '.json')
    end
  end

  local active = owner()
  if active then
    local state = latest(active.jobId)
    assert(state, 'Render admission has no journal; manual inspection required')
    if terminal[state.state] then
      release(active.jobId)
    end
  end

  local api = {}

  function api.busy()
    local current = owner()
    return current and current.jobId
  end

  function api.check(module, command, p)
    local current = owner()
    if not current then return end
    local state = latest(current.jobId)
    assert(
      state
        and state.state == 'submitting'
        and module == 'files'
        and (command == 'render_start' or command == 'render_project')
        and p.jobId == current.jobId,
      'Render busy (' .. current.jobId .. '); read ipc/jobs/' .. current.jobId .. '/ for its state'
    )
  end

  function api.accept(p, snapshot, work)
    local current = assert(owner(), 'Render admission required')
    assert(current.jobId == p.jobId and current.instance == instance, 'Render admission/instance mismatch')
    local state = assert(latest(p.jobId), 'Render journal missing')
    assert(state.state == 'submitting', 'Render job has already been accepted; read ipc/jobs/' .. p.jobId .. '/ for its state')
    state.state = 'accepted'
    state.acceptedAt = os.time() * 1000
    state.snapshot = snapshot
    save(state)
    pending = { jobId = p.jobId, state = state, work = work }
    return state
  end

  function api.reject(p, why)
    local current = owner()
    if not current or p.jobId ~= current.jobId or current.instance ~= instance then return end
    local state = latest(p.jobId)
    if state and state.state == 'submitting' then
      state.state = 'failed'
      state.error = tostring(why)
      finish(state)
    end
  end

  function api.after_reply(p)
    if not pending or pending.jobId ~= p.jobId then return end
    local task = pending
    pending = nil
    r.defer(function()
      local state = task.state
      local function checkpoint(patch)
        for k, v in pairs(patch) do
          state[k] = v
        end
        save(state)
      end

      local ok, err = pcall(function()
        assert(owner() and owner().jobId == state.jobId, 'Render admission lost')
        state.state = 'running'
        state.startedAt = os.time() * 1000
        save(state)
        local result = task.work(checkpoint)
        for k, v in pairs(result) do
          state[k] = v
        end
      end)

      if not ok then
        state.state = 'failed'
        state.error = tostring(err)
        state.restoration = state.restoration or 'unverified'
      end
      state.finishedAt = os.time() * 1000
      finish(state)
    end)
  end

  function api.sweep()
    local current = owner()
    if not current then return end
    local state = latest(current.jobId)
    if state and state.state == 'submitting' and os.time() * 1000 > state.requestExpiresAt then
      state.state = 'failed'
      state.error = 'Render request expired before acceptance; not executed'
      finish(state)
    end
  end

  function api.shutdown()
    local current = owner()
    if not current then return end
    local state = latest(current.jobId)
    if state and not terminal[state.state] then
      interrupt(state, 'Bridge stopped before final result; no automatic rerender')
    end
  end

  return api
end

return M
