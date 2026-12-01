-- Bind the existing handlers.lua FX resolver/enumerator; do not copy GUID logic.
-- Add this entry to the returned handlers.lua table (lazy load also preserves
-- its existing offline tests, which do not set a global reaper object):
-- fx_parameters=function(p,host)
--  return dofile(host.reaper.GetResourcePath()..'/Scripts/reaper-api-bridge/fx-parameters.lua').bind(fx_target,fx_entries)(p,host)
-- end,

local M = {}

local EPS = 1e-7

local function finite(v)
  return type(v) == 'number' and v == v and math.abs(v) < math.huge
end

local function normal(v)
  return finite(v) and v >= 0 and v <= 1
end

local function integer(v)
  return finite(v) and v >= 0 and v % 1 == 0
end

local function close(a, b, t)
  return finite(a) and finite(b) and math.abs(a - b) <= (t or EPS)
end

local function numeric_display(s)
  if type(s) ~= 'string' then return end
  local number, unit = s:match('^%s*([+-]?%d*%.?%d+)%s*(.-)%s*$')
  if not number then return end
  local value = tonumber(number)
  if not finite(value) then return end
  -- Ambiguous decimal commas, compound numbers, exponents and enumerations fail.
  if unit:find('[%d,]') or unit:match('^[eE][+-]') then return end
  return value, unit
end

local function display_target(api, obj, fx, param, u, current)
  assert(
    type(api.format) == 'function',
    'Display conversion unsupported: FormatParamValueNormalized missing'
  )
  assert(
    finite(u.displayValue)
      and type(u.unit) == 'string'
      and finite(u.displayTolerance)
      and u.displayTolerance > 0,
    'displayValue requires unit and positive displayTolerance'
  )

  local samples = {}
  local function sample(n)
    local ok, text = api.format(obj, fx, param, n, '')
    assert(ok, 'Display conversion unsupported by this FX')
    local value, unit = numeric_display(text)
    assert(
      value and unit == u.unit,
      'Display conversion requires numeric values with one fixed exact unit'
    )
    local row = { n = n, value = value }
    samples[#samples + 1] = row
    return value
  end

  -- Format-only sampling never calls a parameter setter. Monotonicity is checked
  -- on a bounded grid and every bisection sample; it is not an analytic proof.
  for i = 0, 64 do
    sample(i / 64)
  end

  local first, last = samples[1].value, samples[#samples].value
  assert(first ~= last, 'Display conversion is constant or nonmonotonic')
  local direction = last > first and 1 or -1

  local function monotonic()
    table.sort(samples, function(a, b)
      return a.n < b.n
    end)
    for i = 2, #samples do
      assert(
        (samples[i].value - samples[i - 1].value) * direction >= 0,
        'Display conversion is nonmonotonic'
      )
    end
  end

  monotonic()
  assert(
    u.displayValue >= math.min(first, last) and u.displayValue <= math.max(first, last),
    'Display value outside formatted range'
  )

  local formatted = sample(current.normalized)
  local live, unit = numeric_display(current.display)
  assert(
    live and unit == u.unit and close(live, formatted, u.displayTolerance),
    'Formatted mapping differs from current display'
  )

  local lo, hi, best, delta = 0, 1, nil, math.huge
  for _, row in ipairs(samples) do
    local d = math.abs(row.value - u.displayValue)
    if d < delta then
      best, delta = row.n, d
    end
  end

  for _ = 1, 48 do
    if delta <= u.displayTolerance then break end
    local mid = (lo + hi) / 2
    local value = sample(mid)
    local d = math.abs(value - u.displayValue)
    if d < delta then
      best, delta = mid, d
    end
    if (value - u.displayValue) * direction < 0 then
      lo = mid
    else
      hi = mid
    end
  end

  monotonic()
  assert(
    delta <= u.displayTolerance,
    'Display value cannot be represented within displayTolerance'
  )
  return best, {
    unit = u.unit,
    minValue = math.min(first, last),
    maxValue = math.max(first, last),
    samples = #samples,
    monotonicity = 'sampled',
    tolerance = u.displayTolerance,
  }
end

function M.bind(resolve, entries)
  assert(
    type(resolve) == 'function' and type(entries) == 'function',
    'Existing fx_target/fx_entries helpers required'
  )

  return function(p, host)
    local r = host.reaper
    assert(
      p.action == 'inspect' or p.action == 'set' or p.action == 'snapshot',
      'Expected inspect, set or internal snapshot'
    )
    assert(
      type(p.expectedProject) == 'string'
        and type(p.expectedProjectId) == 'string'
        and type(p.fxGuid) == 'string',
      'Project identity and FX GUID required'
    )
    assert(
      (type(p.trackGuid) == 'string') ~= (type(p.takeGuid) == 'string'),
      'Choose exactly one track or take GUID'
    )

    local proj, obj, fx, trackIndex, prefix = resolve(r, p)
    assert(prefix == 'TrackFX' or prefix == 'TakeFX', 'Unsupported FX owner')
    if prefix == 'TrackFX' and trackIndex == -1 then
      local found = false
      for _, row in ipairs(entries(r, obj, prefix, true)) do
        if row.fxGuid == p.fxGuid then
          assert(row.location ~= 'monitor', 'Monitoring FX refused')
          found = true
        end
      end
      assert(found, 'FX GUID missing')
    end

    local api = {}
    for key, suffix in pairs({
      name = 'GetParamName',
      ident = 'GetParamIdent',
      get = 'GetParam',
      normalized = 'GetParamNormalized',
      display = 'GetFormattedParamValue',
      format = 'FormatParamValueNormalized',
      steps = 'GetParameterStepSizes',
      set = 'SetParamNormalized',
      rawSet = 'SetParam',
      count = 'GetNumParams',
      guid = 'GetFXGUID',
    }) do
      api[key] = r[prefix .. '_' .. suffix]
    end

    local count = api.count(obj, fx)
    assert(integer(count), 'Invalid parameter count')
    local state = r.GetProjectStateChangeCount(proj)
    if p.expectedCount ~= nil then
      assert(count == p.expectedCount, 'Parameter count changed')
    end
    if p.expectedStateChangeCount ~= nil then
      assert(state == p.expectedStateChangeCount, 'Project state changed')
    end

    local function identity(i)
      local ok, name = api.name(obj, fx, i, '')
      assert(ok and type(name) == 'string', 'Parameter name unavailable')
      local valid, ident = false, ''
      if api.ident then
        valid, ident = api.ident(obj, fx, i, '')
      end
      return {
        index = i,
        exactName = name,
        ident = valid and ident or '',
        identAvailable = valid == true,
      }
    end

    local function detail(i)
      local row = identity(i)
      row.normalized = api.normalized(obj, fx, i)
      row.raw, row.minValue, row.maxValue = api.get(obj, fx, i)
      assert(
        finite(row.normalized) and finite(row.raw) and finite(row.minValue) and finite(row.maxValue),
        'Parameter values unavailable'
      )
      row.normalizedInRange = normal(row.normalized)
      local ok, text = api.display(obj, fx, i, '')
      row.display = ok and text or nil
      row.displayNumeric, row.displayUnit = numeric_display(row.display)
      row.rawUnit = 'host_raw_not_guaranteed_display_unit'
      return row
    end

    local function add_steps(row, i)
      row.steps = { available = type(api.steps) == 'function', success = false }
      if row.steps.available then
        local success, step, smallstep, largestep, toggle = api.steps(obj, fx, i)
        row.steps.success = success == true
        if success then
          row.steps.step = step
          row.steps.smallstep = smallstep
          row.steps.largestep = largestep
          row.steps.isToggle = toggle
        end
      end
    end

    local function formatted(i, n)
      local result = { normalized = n, available = type(api.format) == 'function', success = false }
      if result.available then
        local ok, text = api.format(obj, fx, i, n, '')
        result.success = ok == true
        if type(text) == 'string' then
          result.text = text
        end
      end
      return result
    end

    local function result()
      local ok, name = r[prefix .. '_GetFXName'](obj, fx, '')
      local valid, ident = r[prefix .. '_GetNamedConfigParm'](obj, fx, 'fx_ident')
      return {
        project = p.expectedProject,
        projectId = p.expectedProjectId,
        trackGuid = p.trackGuid,
        takeGuid = p.takeGuid,
        fxGuid = p.fxGuid,
        fxName = ok and name or nil,
        fxIdent = valid and ident or nil,
        parameterCount = count,
        stateChangeCount = r.GetProjectStateChangeCount(proj),
        playState = r.GetPlayStateEx(proj),
        guiInputOperations = 0,
      }
    end

    -- Internal only: the public tool schema permits inspect/set, never snapshot.
    -- Validate the same owner, revision, transport and layout on both sides of
    -- the read; only compact live details are needed for the comparisons.
    if p.action == 'snapshot' then
      assert(integer(p.expectedCount), 'expectedCount required for snapshot')
      assert(
        p.expectedStateChangeCount == nil or integer(p.expectedStateChangeCount),
        'Invalid expectedStateChangeCount'
      )
      assert(
        r.GetAllProjectPlayStates(0) == 0 and r.GetPlayStateEx(proj) == 0,
        'Stop all transports before snapshot'
      )
      local rows = {}
      for i = 0, count - 1 do
        rows[i + 1] = detail(i)
      end
      local a, b, c, _, d = resolve(r, p)
      assert(
        a == proj and b == obj and c == fx and d == prefix
          and api.guid(obj, fx) == p.fxGuid and api.count(obj, fx) == count,
        'FX identity/layout changed during snapshot'
      )
      assert(
        r.GetAllProjectPlayStates(0) == 0 and r.GetPlayStateEx(proj) == 0,
        'Transport started during snapshot'
      )
      local out = result()
      assert(out.stateChangeCount == state, 'Project changed during snapshot')
      assert(out.playState == 0, 'Transport started during snapshot')
      out.allPlayState = 0
      out.readOnly = true
      out.total = count
      out.parameters = rows
      return out
    end

    if p.action == 'inspect' then
      assert(p.parameters == nil, 'inspect does not accept parameters')
      local offset, limit = p.offset or 0, p.limit or 20
      assert(
        integer(offset) and integer(limit) and limit >= 1 and limit <= 64,
        'Invalid offset/limit (maximum 64)'
      )
      assert(p.query == nil or type(p.query) == 'string', 'Invalid query')

      local names, indices = {}, {}
      if p.exactNames then
        assert(#p.exactNames >= 1 and #p.exactNames <= 64, 'Invalid exactNames')
        for _, n in ipairs(p.exactNames) do
          assert(type(n) == 'string', 'Invalid exact name')
          names[n] = true
        end
      end
      if p.indices then
        assert(#p.indices >= 1 and #p.indices <= 64, 'Invalid indices')
        for _, i in ipairs(p.indices) do
          assert(integer(i) and i < count, 'Invalid parameter index')
          indices[i] = true
        end
      end
      if p.formatValues ~= nil then
        assert(p.exactNames or p.indices, 'formatValues requires exactNames or indices')
        assert(
          type(p.formatValues) == 'table' and #p.formatValues >= 1 and #p.formatValues <= 65,
          'formatValues must contain 1..65 values'
        )
        local n = 0
        for k, v in pairs(p.formatValues) do
          assert(integer(k) and k >= 1 and k <= #p.formatValues and normal(v), 'Invalid formatValues')
          n = n + 1
        end
        assert(n == #p.formatValues, 'Invalid formatValues')
      end

      local terms = {}
      for word in (p.query or ''):lower():gmatch('%S+') do
        terms[#terms + 1] = word
      end

      local rows, total = {}, 0
      for i = 0, count - 1 do
        local row = identity(i)
        local include = (not p.exactNames or names[row.exactName]) and (not p.indices or indices[i])
        for _, word in ipairs(terms) do
          if not (row.exactName .. ' ' .. row.ident):lower():find(word, 1, true) then
            include = false
          end
        end
        if include then
          if total >= offset and #rows < limit then
            row = p.details and detail(i) or row
            if p.details then
              add_steps(row, i)
            end
            if p.formatValues then
              local current = api.normalized(obj, fx, i)
              assert(normal(current), 'Parameter value unavailable')
              local ok, live = api.display(obj, fx, i, '')
              row.formatCurrent = formatted(i, current)
              row.formatCurrent.displayAvailable = ok == true
              if type(live) == 'string' then
                row.formatCurrent.display = live
              end
              if ok and type(live) == 'string'
                and row.formatCurrent.success
                and type(row.formatCurrent.text) == 'string'
              then
                row.formatCurrent.matchesDisplay = live == row.formatCurrent.text
              end
              row.formattedValues = {}
              for _, n in ipairs(p.formatValues) do
                row.formattedValues[#row.formattedValues + 1] = formatted(i, n)
              end
            end
            rows[#rows + 1] = row
          end
          total = total + 1
        end
      end

      assert(r.GetProjectStateChangeCount(proj) == state, 'Project changed during inspection')
      local out = result()
      out.total = total
      out.offset = offset
      out.limit = limit
      out.parameters = rows
      out.readOnly = true
      return out
    end

    assert(p.formatValues == nil, 'formatValues is only accepted for inspect')
    assert(
      integer(p.expectedCount) and integer(p.expectedStateChangeCount),
      'expectedCount and expectedStateChangeCount required'
    )
    assert(
      r.GetAllProjectPlayStates(0) == 0 and r.GetPlayStateEx(proj) == 0,
      'Stop all transports before setting parameters'
    )
    assert(
      type(p.parameters) == 'table' and #p.parameters >= 1 and #p.parameters <= 64,
      'parameters must contain 1..64 targets'
    )
    assert(type(api.set) == 'function', 'Normalized setter required for edit and restoration')

    local before, tasks, seen = {}, {}, {}
    -- Snapshot all exposed values: linked controls can change unrequested values.
    for i = 0, count - 1 do
      before[i + 1] = detail(i)
    end

    for _, u in ipairs(p.parameters) do
      assert(integer(u.index) and u.index < count and not seen[u.index], 'Invalid or duplicate parameter index')
      seen[u.index] = true
      local b = before[u.index + 1]
      assert(u.exactName == b.exactName and type(u.ident) == 'string' and u.ident == b.ident, 'Parameter name/ident changed')
      assert(normal(u.expectedNormalized) and close(b.normalized, u.expectedNormalized), 'Parameter value changed')
      local modes = (u.normalized ~= nil and 1 or 0) + (u.raw ~= nil and 1 or 0) + (u.displayValue ~= nil and 1 or 0)
      assert(modes == 1, 'Choose exactly one normalized, raw or displayValue')
      local task = { request = u, before = b }
      if u.normalized ~= nil then
        assert(normal(u.normalized), 'normalized outside [0,1]')
        task.normalized = u.normalized
      elseif u.raw ~= nil then
        assert(type(api.rawSet) == 'function', 'Raw setter unsupported')
        assert(finite(u.raw) and u.raw >= b.minValue and u.raw <= b.maxValue, 'raw outside actual host range')
        task.raw = u.raw
      else
        task.normalized, task.conversion = display_target(api, obj, fx, u.index, u, b)
      end
      if u.displayValue == nil then
        assert(u.unit == nil and u.displayTolerance == nil, 'unit/displayTolerance require displayValue')
      end
      tasks[#tasks + 1] = task
    end

    -- Check that format-only conversion and preflight did not alter any value.
    assert(r.GetProjectStateChangeCount(proj) == state, 'Project changed during preflight')
    for _, b in ipairs(before) do
      assert(close(api.normalized(obj, fx, b.index), b.normalized), 'Parameter changed during preflight')
    end

    local function same_target()
      local a, b, c, _, d = resolve(r, p)
      assert(
        a == proj and b == obj and c == fx and d == prefix
          and api.guid(obj, fx) == p.fxGuid and api.count(obj, fx) == count,
        'FX identity/layout changed'
      )
    end

    local function same_parameter(v)
      local row = identity(v.index)
      assert(row.exactName == v.exactName and row.ident == v.ident, 'Parameter layout changed')
    end

    same_target()
    if p.dryRun then
      local out = result()
      out.dryRun = true
      out.plan = tasks
      return out
    end

    r.Undo_BeginBlock2(proj)
    local success, after = pcall(function()
      for _, task in ipairs(tasks) do
        local u = task.request
        same_target()
        same_parameter(task.before)
        assert(r.GetAllProjectPlayStates(0) == 0, 'Transport started during edit')
        assert(close(api.normalized(obj, fx, u.index), u.expectedNormalized), 'Parameter changed before its write')
        local ok
        if task.raw ~= nil then
          ok = api.rawSet(obj, fx, u.index, task.raw)
        else
          ok = api.set(obj, fx, u.index, task.normalized)
        end
        assert(ok, 'Parameter setter rejected: ' .. u.exactName)
      end

      same_target()
      local rows = {}
      for i = 0, count - 1 do
        same_parameter(before[i + 1])
        rows[i + 1] = detail(i)
      end

      for _, task in ipairs(tasks) do
        local u = task.request
        local got = rows[u.index + 1]
        if task.raw ~= nil then
          assert(close(got.raw, task.raw, math.max(1, math.abs(task.raw)) * EPS), 'Raw readback differs')
        else
          assert(
            close(got.normalized, task.normalized),
            string.format(
              'Normalized readback differs at %d (%s): requested %.17g, actual %.17g',
              u.index,
              u.exactName,
              task.normalized,
              got.normalized
            )
          )
        end
        if u.displayValue ~= nil then
          local value, unit = numeric_display(got.display)
          assert(unit == u.unit and close(value, u.displayValue, u.displayTolerance), 'Display readback differs')
        end
      end

      return rows
    end)

    if not success then
      -- Never use project undo here: it can undo unrelated edits. Restore only this
      -- FX, after rechecking identity, and report every exposed-value discrepancy.
      local restored, why = pcall(function()
        same_target()
        for _, b in ipairs(before) do
          same_target()
          same_parameter(b)
          pcall(api.set, obj, fx, b.index, b.normalized)
        end
        same_target()
        for _, b in ipairs(before) do
          same_parameter(b)
          assert(close(api.normalized(obj, fx, b.index), b.normalized), 'Restore readback differs at ' .. b.index)
        end
      end)
      r.Undo_EndBlock2(proj, 'MCP: FX parameters (failed; restore attempted)', -1)
      return nil, tostring(after)
        .. '; restored=' .. tostring(restored)
        .. (restored and ' (exposed parameters only)' or '; ' .. tostring(why))
    end

    r.Undo_EndBlock2(proj, 'MCP: set exposed FX parameters', -1)
    local out = result()
    out.applied = true
    out.saved = false
    out.needsAudioReview = true
    out.parameters = {}
    out.before = {}
    local restore = {
      action = 'set',
      expectedProject = p.expectedProject,
      expectedProjectId = p.expectedProjectId,
      trackGuid = p.trackGuid,
      takeGuid = p.takeGuid,
      fxGuid = p.fxGuid,
      expectedCount = count,
      expectedStateChangeCount = out.stateChangeCount,
      parameters = {},
    }

    for _, task in ipairs(tasks) do
      out.parameters[#out.parameters + 1] = after[task.request.index + 1]
      out.before[#out.before + 1] = task.before
    end

    for _, b in ipairs(before) do
      local a = after[b.index + 1]
      if not close(a.normalized, b.normalized) then
        restore.parameters[#restore.parameters + 1] = {
          index = b.index,
          exactName = b.exactName,
          ident = b.ident,
          expectedNormalized = a.normalized,
          normalized = b.normalized,
        }
      end
    end

    if #restore.parameters > 0 and #restore.parameters <= 64 then
      out.restore = restore
    else
      out.restoreUnavailable = #restore.parameters == 0
        and 'No values changed'
        or 'More than 64 coupled values changed; inspect before restoring'
    end

    out.changedParameterCount = #restore.parameters
    out.immediateNormalizedValues = {}
    for _, v in ipairs(after) do
      out.immediateNormalizedValues[#out.immediateNormalizedValues + 1] = v.normalized
    end
    return out
  end
end

return M
