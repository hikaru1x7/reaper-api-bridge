-- REAPER API Bridge: JSON-IPC bridge for REAPER 7 or later on Windows x64.
-- Uses official ReaScript API only; no third-party REAPER MCP server is loaded.
-- Watches Scripts/reaper-api-bridge/ipc/ for request-<id>.json files, dispatches
-- them to hot-reloadable Lua handler modules, and writes response-<id>.json.

assert((tonumber(reaper.GetAppVersion():match('^(%d+)%.')) or 0) >= 7, 'REAPER API Bridge requires REAPER 7 or later')
local root = reaper.GetResourcePath() .. '/Scripts/reaper-api-bridge/'
local json = dofile(root .. 'json.lua')
local ipc = root .. 'ipc/'
reaper.RecursiveCreateDirectory(ipc, 0)

local instance = reaper.genGuid()
local live = true
local lockSection = 'reaper-api-bridge'
assert(
  reaper.GetExtState(lockSection, 'bridgeInstance') == '',
  'REAPER API Bridge is already running; never launch a second bridge while rendering'
)
reaper.SetExtState(lockSection, 'bridgeInstance', instance, false)

local jobs

-- Register cleanup before loading modules so startup errors cannot strand the singleton lock.
reaper.atexit(function()
  if jobs then pcall(jobs.shutdown) end
  local f = io.open(ipc .. 'heartbeat.json', 'rb')
  if f then
    local source = f:read('*a')
    f:close()
    local ok, h = pcall(json.decode, source)
    if ok and h.instance == instance then
      os.remove(ipc .. 'heartbeat.json')
    end
  end
  if reaper.GetExtState(lockSection, 'bridgeInstance') == instance then
    reaper.DeleteExtState(lockSection, 'bridgeInstance', false)
  end
end)

local function read_file(path)
  local f = io.open(path, 'rb')
  if not f then return nil end
  local s = f:read('*a')
  f:close()
  return s
end

local function write_atomic(path, data)
  local tmp = path .. '.tmp'
  local f = assert(io.open(tmp, 'wb'))
  f:write(data)
  f:close()
  os.remove(path)
  assert(os.rename(tmp, path))
end

local function find_block(lines, tag)
  for i, line in ipairs(lines) do
    if line:match('^%s*<' .. tag .. '[%s>]') or line:match('^%s*<' .. tag .. '$') then
      local depth = 1
      for j = i + 1, #lines do
        local s = lines[j]:match('^%s*(.-)%s*$')
        if s:sub(1, 1) == '<' then
          depth = depth + 1
        elseif s == '>' then
          depth = depth - 1
          if depth == 0 then return i, j end
        end
      end
    end
  end
end

local ALLOWED_MODULES = {
  core = true,
  ops = true,
  files = true,
  processing = true,
  metadata = true,
}

local modules = {}
local function load_module(name)
  assert(ALLOWED_MODULES[name], 'Unknown module')
  local path = root .. name .. '.lua'
  local source = assert(read_file(path), 'Missing module: ' .. name)
  local cached = modules[name]
  if not cached or cached.source ~= source then
    local fn = assert(load(source, '@' .. path, 't'))
    cached = { source = source, handlers = fn() }
    modules[name] = cached
  end
  return cached.handlers
end

jobs = dofile(root .. 'render-jobs.lua').new(reaper, json, ipc, instance)

local function safe_json_decode(s)
  local ok, v = pcall(json.decode, s)
  if ok then return v else return nil, v end
end

local host = {
  jobs = jobs,
  reaper = reaper,
  module = load_module,
  json_decode = safe_json_decode,
  plan = {
    find_block = find_block,
    json_decode = safe_json_decode,
  },
}

local lastHeartbeat = 0
local processing = false
local renderReplies = {}

local function process_request(name, now)
  local source = read_file(ipc .. name)
  if not source then return end
  os.remove(ipc .. name)

  local ok, request = pcall(json.decode, source)
  if not (ok and type(request) == 'table' and type(request.id) == 'string' and request.id:match('^[%x%-]+$')) then
    return
  end

  local success, data, err = pcall(function()
    assert(request.instance == instance, 'Bridge instance changed; request not executed')
    jobs.check(request.module, request.command, request.params or {})
    assert(type(request.expiresAt) == 'number' and request.expiresAt >= os.time() * 1000, 'Request expired before execution')
    if request.module == 'system' and request.command == 'shutdown' then
      live = false
      return { stopped = true }
    end
    local handlers = load_module(request.module)
    local fn = handlers[request.command]
    assert(type(fn) == 'function', 'Unknown command: ' .. tostring(request.command))
    return fn(request.params or {}, host)
  end)

  local isRender = request.module == 'files' and (request.command == 'render_start' or request.command == 'render_project')
  if isRender and (not success or data == nil) then
    jobs.reject(request.params or {}, success and err or data)
  end

  local result = { id = request.id, success = success and data ~= nil }
  if result.success then
    result.data = data
  else
    result.error = tostring(success and err or data)
  end

  local encodedOk, encoded = pcall(json.encode, result)
  if not encodedOk then
    encoded = json.encode({ id = request.id, success = false, error = 'Result encoding failed: ' .. tostring(encoded) })
  end

  local replyPath = ipc .. 'response-' .. request.id .. '.json'
  write_atomic(replyPath, encoded)
  if isRender then
    renderReplies[replyPath] = now + 60
  end
  if result.success then
    jobs.after_reply(request.params or {})
  end
end

local function tick()
  if not live or processing then return end
  processing = true
  jobs.sweep()

  local now = reaper.time_precise()
  for path, expires in pairs(renderReplies) do
    if now >= expires then
      os.remove(path)
      renderReplies[path] = nil
    end
  end

  if now - lastHeartbeat >= 0.5 then
    write_atomic(
      ipc .. 'heartbeat.json',
      json.encode({
        instance = instance,
        unixMs = os.time() * 1000,
        version = reaper.GetAppVersion(),
        transport = 'self-owned-reascript',
      })
    )
    lastHeartbeat = now
  end

  reaper.EnumerateFiles(ipc, -1)
  local names = {}
  local i = 0
  while true do
    local name = reaper.EnumerateFiles(ipc, i)
    if not name then break end
    if name:match('^request%-%x[%x%-]*%.json$') then
      names[#names + 1] = name
    end
    i = i + 1
  end
  table.sort(names)

  for _, name in ipairs(names) do
    process_request(name, now)
  end

  processing = false
  if live then
    reaper.defer(tick)
  else
    os.remove(ipc .. 'heartbeat.json')
  end
end

tick()
