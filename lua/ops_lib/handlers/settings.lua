-- Configuration, preferences, theme/layout, mouse modifiers, shortcuts, ExtState, and UI window handlers.

return function(common)
  local M = {}

  function M.layout(p, host)
    local r = host.reaper
    local theme = r.GetLastColorThemeFile()
    local sections = {}
    for i = 0, 100 do
      local ok, name = r.ThemeLayout_GetLayout('seclist', i, '')
      if not ok then break end
      sections[#sections + 1] = name
    end
    local function layouts(section)
      local ok, current = r.ThemeLayout_GetLayout(section, -1, '')
      assert(ok, 'Layout section unavailable')
      local choices = {}
      for i = 0, 500 do
        local found, name = r.ThemeLayout_GetLayout(section, i, '')
        if not found then break end
        choices[#choices + 1] = name
      end
      return { section = section, current = current, choices = choices }
    end

    if p.action == 'list' then
      local rows = {}
      if p.section then
        rows[1] = layouts(p.section)
      else
        for _, section in ipairs(sections) do rows[#rows + 1] = layouts(section) end
      end
      return { theme = theme, sections = rows }
    end

    if p.themeFile then
      assert(theme:match('[^/\\]+$') == p.themeFile, 'Select the specified theme first')
    end

    if p.action == 'color' or p.action == 'set_color' then
      assert(type(p.color) == 'string' and p.color:match('^[%w_]+$'), 'Invalid color name')
      local before = r.GetThemeColor(p.color, 0)
      local original = r.GetThemeColor(p.color, 1)
      assert(before ~= -1, 'Color not exposed in this theme')
      if p.action == 'color' then
        return { theme = theme, key = p.color, value = before, original = original, temporary = true }
      end
      assert(theme == p.expectedTheme and before == p.expected, 'Theme or color changed')
      assert(type(p.value) == 'number' and p.value % 1 == 0 and p.value >= -1 and p.value <= 0x7fffffff, 'Invalid color value')
      if p.dryRun then return { dryRun = true, key = p.color, before = before, value = p.value } end
      local changed = r.SetThemeColor(p.color, p.value, 1)
      local after = r.GetThemeColor(p.color, 0)
      if changed == -1 or (p.value ~= -1 and after ~= p.value) then
        r.SetThemeColor(p.color, before, 1)
        r.UpdateArrange()
        return nil, 'Theme color readback differed: requested=' .. p.value .. ' returned=' .. changed
          .. ' observed=' .. after .. ' restored=' .. tostring(r.GetThemeColor(p.color, 0) == before)
      end
      r.UpdateArrange()
      return { key = p.color, before = before, after = after, theme = theme, temporary = true }
    end

    if p.action == 'parameter' then
      local name, label, value, default, lo, hi = r.ThemeLayout_GetParameter(p.parameter)
      assert(name and name ~= '' and (not p.parameterName or name == p.parameterName), 'Theme parameter changed')
      return { index = p.parameter, name = name, description = label, value = value, default = default, min = lo, max = hi, theme = theme }
    end

    if p.action == 'parameters' then
      local rows = {}
      for i = 0, 2000 do
        local name, description, value, default, lo, hi = r.ThemeLayout_GetParameter(i)
        if not name or name == '' then break end
        rows[#rows + 1] = { index = i, name = name, description = description, value = value, default = default, min = lo, max = hi }
      end
      return { theme = theme, parameters = rows }
    end

    assert(p.expectedTheme == theme, 'Theme changed')
    assert(r.GetAllProjectPlayStates(0) == 0, 'Stop transports before changing layout')
    if p.action == 'set' then
      assert(type(p.section) == 'string' and type(p.layout) == 'string', 'section/layout required')
      assert(p.layout:sub(1, 1) ~= '!', 'Bulk clearing all layout overrides is not implicit')
      local row = layouts(p.section)
      assert(row.current == p.expected, 'Layout changed')
      local found = p.layout == ''
      for _, v in ipairs(row.choices) do if v == p.layout then found = true end end
      assert(found, 'Choose an existing layout for this section')
      if p.dryRun then return { dryRun = true, before = row.current, after = p.layout } end
      assert(r.ThemeLayout_SetLayout(p.section, p.layout), 'Layout setter failed')
      r.ThemeLayout_RefreshAll()
      local after = layouts(p.section)
      if after.current ~= p.layout then
        r.ThemeLayout_SetLayout(p.section, row.current)
        r.ThemeLayout_RefreshAll()
        return nil, 'Layout readback differs; previous layout reapplied'
      end
      return { before = row.current, after = after.current, theme = theme, guiInputOperations = 0 }
    end

    assert(
      type(p.parameter) == 'number' and p.parameter % 1 == 0
        and (p.parameter >= 0 or (p.parameter >= -1006 and p.parameter <= -1000)),
      'parameter index required'
    )
    local name, _, value, _, lo, hi = r.ThemeLayout_GetParameter(p.parameter)
    assert(name and name ~= '' and (not p.parameterName or name == p.parameterName), 'Theme parameter missing or changed')
    assert(value == p.expected, 'Theme parameter changed')
    assert(type(p.value) == 'number' and p.value % 1 == 0 and p.value >= lo and p.value <= hi, 'Theme value outside actual range')
    if p.dryRun then return { dryRun = true, name = name, before = value, after = p.value } end
    assert(r.ThemeLayout_SetParameter(p.parameter, p.value, true), 'Theme parameter write failed')
    r.ThemeLayout_RefreshAll()
    local _, _, after = r.ThemeLayout_GetParameter(p.parameter)
    if after ~= p.value then
      r.ThemeLayout_SetParameter(p.parameter, value, true)
      r.ThemeLayout_RefreshAll()
      return nil, 'Theme parameter readback differs; previous value reapplied'
    end
    return { name = name, before = value, after = after, theme = theme, guiInputOperations = 0 }
  end

  function M.theme(p, host)
    local r = host.reaper
    local current = r.GetLastColorThemeFile()
    if p.action == 'list' then
      local dir = r.GetResourcePath() .. '/ColorThemes/'
      local files = {}
      r.EnumerateFiles(dir, -1)
      for i = 0, 10000 do
        local name = r.EnumerateFiles(dir, i)
        if not name then break end
        if name:lower():match('%.reaperthemezip$') or name:lower():match('%.reapertheme$') then
          files[#files + 1] = { name = name, path = dir .. name }
        end
      end
      return { current = current, themes = files }
    end
    assert(p.expectedTheme == current, 'Theme changed')
    assert(r.GetAllProjectPlayStates(0) == 0, 'Stop transports first')
    assert(type(p.path) == 'string' and p.path:match('^[A-Za-z]:[/\\]') and r.file_exists(p.path), 'Existing absolute theme path required')
    assert(p.path:lower():match('%.reaperthemezip$') or p.path:lower():match('%.reapertheme$'), 'Expected native theme file')
    assert(r.OpenColorThemeFile(p.path), 'Theme load failed')
    return { previous = current, current = r.GetLastColorThemeFile(), guiInputOperations = 0, visualAcceptance = 'not_verified' }
  end

  function M.recent_action_display(p, host)
    local r = host.reaper
    local _, path, id = common.current(r)
    assert(path == p.expectedProject and id == p.expectedProjectId, 'Project changed')
    local before = common.config_number(r, 'actionmenu')
    assert(before == 0 or before == 1, 'Unknown native actionmenu encoding')
    if p.enabled == nil then
      return { enabled = before == 1, savedOverride = common.ini_value(r, 'actionmenu') }
    end
    assert(p.expected == (before == 1), 'Recent-action display changed')
    assert(r.GetAllProjectPlayStates(0) == 0, 'Stop transports')
    local value = p.enabled and 1 or 0
    assert(r.set_config_var_string('actionmenu', tostring(value), p.persist and 1 or 0) ~= 0, 'Preference rejected')
    assert(common.config_number(r, 'actionmenu') == value, 'Preference readback differs')
    if p.persist then
      local saved = common.ini_value(r, 'actionmenu')
      assert((saved == nil and value == 1) or tonumber(saved) == value, 'Persisted display preference differs')
    end
    return {
      enabled = p.enabled,
      previous = before == 1,
      persistent = p.persist,
      savedOverride = common.ini_value(r, 'actionmenu'),
      guiInputOperations = 0,
    }
  end

  function M.extension_state(p, host)
    local r = host.reaper
    local proj, path, id = common.current(r)
    assert(path == p.expectedProject and id == p.expectedProjectId, 'Project changed')
    assert(
      type(p.section) == 'string' and p.section ~= '' and not p.section:find('[%z\r\n]')
        and not p.section:lower():match('reaper.control'),
      'Reserved/unsafe namespace'
    )
    for _, s in ipairs({ p.key or '', p.value or '', p.expected or '' }) do
      assert(not s:find('%z'), 'ExtState strings must not contain NUL')
    end
    if p.key then assert(not p.key:find('[\r\n]'), 'ExtState key must not contain newlines') end
    if p.scope == 'global' and p.persist then
      assert(not (p.value or ''):find('[\r\n]'), 'Persistent global ExtState value must not contain newlines')
    end

    if p.action == 'list' then
      assert(p.scope == 'project', 'Global ExtState enumeration is not exposed')
      local out = {}
      for i = p.offset, p.offset + p.limit - 1 do
        local ok, k, v = r.EnumProjExtState(proj, p.section, i)
        if not ok then break end
        out[#out + 1] = { key = k, value = v }
      end
      return { entries = out, offset = p.offset }
    end

    assert(p.key and p.key ~= '', 'A specific key is required')
    local function read()
      if p.scope == 'project' then
        local n, v = r.GetProjExtState(proj, p.section, p.key)
        return n ~= 0, v
      end
      return r.HasExtState(p.section, p.key), r.GetExtState(p.section, p.key)
    end
    local function write(wantExists, v)
      if p.scope == 'project' then
        r.SetProjExtState(proj, p.section, p.key, wantExists and v or '')
      elseif wantExists then
        r.SetExtState(p.section, p.key, v, p.persist)
      else
        r.DeleteExtState(p.section, p.key, p.persist)
      end
    end

    local exists, value = read()
    if p.action == 'get' then
      return { exists = exists, value = value, stateChangeCount = r.GetProjectStateChangeCount(proj), scope = p.scope }
    end

    assert(r.GetAllProjectPlayStates(0) == 0 and p.expectedStateChangeCount == r.GetProjectStateChangeCount(proj), 'Stop transport and inspect current state')
    assert(p.expectedExists == exists and p.expected == value, 'Extension data changed')
    assert(p.action == 'delete' or (p.value and p.value ~= ''), 'Use delete for an empty value')
    local nextVal = p.action == 'delete' and '' or p.value
    assert(not value:find('%z'), 'Original value cannot be safely restored')
    if p.scope == 'global' and p.persist and exists then
      assert(not value:find('[%z\r\n]'), 'Original value cannot be safely restored as persistent global ExtState')
    end
    if p.dryRun then return { dryRun = true, before = { exists = exists, value = value }, after = nextVal } end

    local afterExists, after
    local ok, err = pcall(function()
      write(p.action ~= 'delete', nextVal)
      afterExists, after = read()
      assert(afterExists == (p.action ~= 'delete') and after == nextVal, 'Extension state readback differs')
    end)
    if not ok then
      local restoreOK, restoreErr = pcall(write, exists, value)
      local readOK, actualExists, actual = pcall(read)
      local restored = readOK and actualExists == exists and actual == value
      error(
        tostring(err) .. '; restored=' .. tostring(restored) .. '; actualExists=' .. tostring(actualExists)
          .. '; actualValue=' .. (readOK and string.format('%q', actual) or '<read failed>')
          .. (restoreOK and '' or '; restoreError=' .. tostring(restoreErr))
      )
    end
    return {
      changed = true,
      before = { exists = exists, value = value },
      after = { exists = afterExists, value = after },
      scope = p.scope,
      persistent = p.scope == 'project' or p.persist,
      stateChangeCount = r.GetProjectStateChangeCount(proj),
    }
  end

  function M.shortcut_prepare(p, host)
    local r = host.reaper
    local _, path, id = common.current(r)
    assert(path == p.expectedProject and id == p.expectedProjectId, 'Project changed')
    assert(type(p.expectedOwner) == 'number', 'expectedOwner required')
    local description = p.shortcut
    local owners = common.shortcut_owner(r, p.section, description)
    if p.action == 'set' then p.commandId = common.command_number(r, p.commandId) end
    assert(
      (p.expectedOwner == 0 and #owners == 0) or (#owners == 1 and owners[1].commandId == p.expectedOwner),
      'Shortcut owner changed or conflicts were not acknowledged'
    )
    local namedCommand
    if p.action == 'set' then
      local sec = r.SectionFromUniqueID(p.section)
      local name = r.kbd_getTextFromCmd(p.commandId, sec)
      assert(name and name ~= '', 'Target command missing')
      local named = r.ReverseNamedCommandLookup(p.commandId)
      if named and named ~= '' then
        namedCommand = named:sub(1, 1) == '_' and named or ('_' .. named)
      end
    end
    assert(common.config_number(r, 'undomaxmem') > 0, 'Dirty tracking is disabled; cannot infer saved state for automatic restart')
    local tabs = common.restart_tabs(r)
    for _, t in ipairs(tabs) do
      assert(t.dirty == 0 and t.playState == 0 and t.path ~= '', 'Restart requires every tab saved and stopped')
    end
    return {
      project = path,
      projectId = id,
      commandId = p.commandId,
      tabs = tabs,
      owners = owners,
      description = description,
      namedCommand = namedCommand,
      resourcePath = r.GetResourcePath(),
      version = r.GetAppVersion(),
    }
  end

  function M.shortcut_restart_verify(p, host)
    local r = host.reaper
    local restored = common.restart_state(r, p.previous, false)
    local owners = common.shortcut_owner(r, p.section, p.shortcut)
    local desired = type(p.commandToken) == 'string' and r.NamedCommandLookup(p.commandToken) or p.commandId
    if p.action == 'set' then
      assert(#owners == 1 and owners[1].commandId == desired, 'Live shortcut does not match target')
    elseif p.action == 'unbind' then
      assert(#owners == 0, 'Shortcut remains bound')
    end
    return {
      owners = owners,
      tabs = restored.tabs,
      project = restored.project,
      scope = p.scope,
      liveBindingObserved = true,
      liveBindingVerified = p.action ~= 'reset',
      defaultOwnerVerified = false,
      guiOperations = 0,
    }
  end

  function M.open_window(p, host)
    local r = host.reaper
    local _, path, id = common.current(r)
    assert(path == p.expectedProject and id == p.expectedProjectId, 'Project changed')
    assert(r.GetAllProjectPlayStates(0) == 0, 'Stop transports')
    local name, cmd
    local pageId = math.tointeger(p.preferencesPageId)
    if pageId then
      assert(pageId > 0 and pageId < 70000, 'Invalid preferences page ID')
      name = 'Preferences page ' .. pageId
    elseif p.preferencesPage then
      assert(type(p.preferencesPage) == 'string' and p.preferencesPage:match('^[%w_ ]+$'), 'Invalid preferences page')
      name = 'Preferences: ' .. p.preferencesPage
    else
      cmd = math.tointeger(p.action)
      assert(cmd and cmd > 0, 'action required')
      name = r.kbd_getTextFromCmd(cmd, r.SectionFromUniqueID(0))
      assert(name and name ~= '', 'Action missing in the main section')
      local named = r.ReverseNamedCommandLookup(cmd)
      assert(not named or named == '', "Only REAPER's own dialog actions")
      local row = host.module('core').action_info({ ids = { cmd } }, host).actions[1]
      assert(row.dialog and row.toggle < 1, row.dialog and 'This dialog is shown now' or 'Not a dialog action; use run_action or a registered tool')
      local lower = name:lower()
      assert(
        not (
          lower:find('new project')
          or lower:find('open project')
          or lower:find('%f[%w]close%f[%W].*project')
          or (lower:find('save') and not lower:find('automation item', 1, true) and not lower:find('live output', 1, true))
          or lower:find('quit')
        ),
        'Project files and quitting have their own tools'
      )
    end
    r.defer(function()
      if cmd then
        r.Main_OnCommand(cmd, 0)
      elseif pageId then
        r.ViewPrefs(pageId, '')
      else
        r.ViewPrefs(0, p.preferencesPage)
      end
    end)
    return { scheduled = true, name = name, guiInput = 0 }
  end

  function M.alternate_numeric(p, host)
    local r = host.reaper
    local proj, path, id = common.current(r)
    assert(path == p.expectedProject and id == p.expectedProjectId and r.GetAppVersion() == p.version, 'Project or REAPER version changed')
    local widths = {
      __fx_loadstate_ctx = 1,
      __numcpu = 4,
      __reascript_runcnt = 4,
      projalignbeatsrate = 1,
      templateditcursor = 1,
      __metronome_ptr = 8,
    }
    local values = {}
    for _, key in ipairs(p.keys) do
      local width = assert(widths[key], 'Unknown numeric setting')
      if width == 8 then
        local ok, high, low = r.SNM_GetLongConfigVarEx(proj, key)
        assert(ok, 'SWS cannot read ' .. key)
        local raw = string.pack('<I4I4', low & 0xffffffff, high & 0xffffffff)
        values[#values + 1] = (raw:gsub('.', function(c) return string.format('%02x', c:byte()) end))
      else
        local missing = -2147483648
        local n = r.SNM_GetIntConfigVarEx(proj, key, missing)
        if n == missing then
          assert(r.SNM_GetIntConfigVarEx(proj, key, 0) == missing, 'SWS cannot read ' .. key)
        end
        values[#values + 1] = width == 1 and (n & 255) or n
      end
    end
    return { values = values }
  end

  function M.settings(p, host)
    local r = host.reaper
    assert(r.APIExists('get_config_var_string') and r.APIExists('set_config_var_string'), 'REAPER configuration API unavailable')
    local file = assert(io.open(r.get_ini_file(), 'rb'))
    local ini = file:read('*a')
    file:close()

    local rows, known, section = {}, {}, ''
    for line in (ini .. '\n'):gmatch('(.-)\r?\n') do
      local s = line:match('^%[([^%]]+)%]')
      if s then
        section = s
      else
        local k, v = line:match('^([^=]+)=(.*)$')
        if k then
          local main = section:lower() == 'reaper'
          local row = { section = section, key = k, persistedValue = v, main = main }
          rows[#rows + 1] = row
          if main then known[k] = row end
        end
      end
    end

    if p.action == 'probe' then
      assert(type(p.names) == 'table' and #p.names >= 1 and #p.names <= 1000, 'names: 1 to 1000 entries required')
      local sws = (r.APIExists('SNM_GetIntConfigVar') and r.APIExists('SNM_GetDoubleConfigVar')) and true or false
      local foundRows, seen = {}, {}
      for _, name in ipairs(p.names) do
        assert(type(name) == 'string' and name:match('^[%w_]+$') and #name <= 64, 'Invalid name to probe')
        assert(not seen[name], 'Duplicate name: ' .. name)
        seen[name] = true
        local ok, value = r.get_config_var_string(name)
        local row = { name = name, strOk = ok and true or false, inIni = known[name] ~= nil }
        if ok then row.s = tostring(value):sub(1, 80) end
        if sws and name:sub(1, 2) ~= '__' then
          local i1, i2 = r.SNM_GetIntConfigVar(name, -1234567), r.SNM_GetIntConfigVar(name, 7654321)
          local d1, d2 = r.SNM_GetDoubleConfigVar(name, -1234567.25), r.SNM_GetDoubleConfigVar(name, 7654321.75)
          row.intOk = i1 == i2
          row.dblOk = d1 == d2 or (d1 ~= d1 and d2 ~= d2)
          row.int = row.intOk and i1 or nil
          if row.dblOk then
            row.dbl = (d1 ~= d1 and 'nan') or (d1 == math.huge and 'inf') or (d1 == -math.huge and '-inf') or d1
          end
        end
        if row.strOk or row.intOk or row.dblOk then foundRows[#foundRows + 1] = row end
      end
      return { version = r.GetAppVersion(), sws = sws, probed = #p.names, found = foundRows }
    end

    local function read_setting(k, encoding)
      if encoding == 'float64' and r.APIExists('SNM_GetDoubleConfigVar') then
        local a, b = r.SNM_GetDoubleConfigVar(k, -1234567.25), r.SNM_GetDoubleConfigVar(k, 7654321.75)
        if a == b then return true, string.format('%.17g', a) end
      elseif encoding == 'float32' and r.APIExists('SNM_GetIntConfigVar') then
        local a, b = r.SNM_GetIntConfigVar(k, -1234567), r.SNM_GetIntConfigVar(k, 7654321)
        if a == b then return true, string.format('%.17g', (string.unpack('<f', string.pack('<i4', a)))) end
      end
      return r.get_config_var_string(k)
    end

    if p.action == 'get' then
      assert(type(p.keys) == 'table' and #p.keys > 0, 'keys required')
      local out = {}
      for _, k in ipairs(p.keys) do
        local ok, v = read_setting(k, (p.optionEncodings or {})[k])
        local saved = known[k]
        out[#out + 1] = { key = k, apiReadable = ok, value = ok and v or nil, persistedValue = saved and saved.persistedValue or nil }
      end
      return { version = r.GetAppVersion(), values = out }
    elseif p.action == 'set' then
      local proj, path, id = common.current(r)
      assert(path == p.expectedProject and id == p.expectedProjectId, 'Project changed')
      assert(r.GetAllProjectPlayStates(0) == 0, 'Stop all transports before changing configuration')
      assert(type(p.changes) == 'table' and #p.changes > 0, 'changes required')
      local before, seen = {}, {}
      local function numeric(k)
        if not (r.APIExists('SNM_GetIntConfigVar') and r.APIExists('SNM_GetDoubleConfigVar')) then return false end
        local d1, d2 = r.SNM_GetDoubleConfigVar(k, -1234567.25), r.SNM_GetDoubleConfigVar(k, 7654321.75)
        return r.SNM_GetIntConfigVar(k, -1234567) == r.SNM_GetIntConfigVar(k, 7654321) or d1 == d2
      end
      for _, c in ipairs(p.changes) do
        assert(type(c.key) == 'string' and c.key:match('^[%w_]+$') and not c.key:match('^__'), 'Invalid configuration key')
        assert(c.key ~= 'deftrackrecinput', 'Use preferences.newTrackInput: MIDI live and saved codes differ')
        assert(not seen[c.key], 'Duplicate key')
        seen[c.key] = true
        assert(
          known[c.key] or c.persist == 0 or (c.key == 'altpeaks' and c.persist == 1)
            or ((c.persist == 1 or c.persist == 2) and numeric(c.key)),
          'Persistent writes require an existing REAPER INI key, or a numeric setting saved as global (1) or project default (2)'
        )
        local ok, v = read_setting(c.key, c.optionEncoding)
        assert(ok, 'Key not readable through official API: ' .. c.key)
        assert(type(c.expected) == 'string' and c.expected == v, 'Expected value missing or stale: ' .. c.key)
        assert(type(c.value) == 'string' and not c.value:find('[\r\n%z]') and c.value ~= '=delete=', 'Invalid configuration value')
        assert(c.persist == 0 or c.persist == 1 or c.persist == 2 or c.persist == 3, 'Choose in-memory, global, project-default or deferred persistence')
        before[#before + 1] = {
          key = c.key,
          value = v,
          persistedValue = known[c.key] and known[c.key].persistedValue or nil,
          persist = c.persist,
        }
      end
      if p.dryRun then
        return { dryRun = true, before = before, changes = p.changes, scope = 'Application configuration; not project undoable' }
      end
      local applied, out = {}, {}
      local function equal(a, b) return a == b or (tonumber(a) ~= nil and tonumber(a) == tonumber(b)) end
      local ok, err = pcall(function()
        for i, c in ipairs(p.changes) do
          applied[#applied + 1] = i
          local result = r.set_config_var_string(c.key, c.value, c.persist)
          assert(result ~= 0, 'Official API rejected key: ' .. c.key)
          assert(c.persist == 0 or c.persist == 3 or result == c.persist, 'Setting is not the requested global/project-default type: ' .. c.key)
          local read, value = read_setting(c.key, c.optionEncoding)
          local disk = common.ini_value(r, c.key)
          local omitted = disk == nil and (c.persist == 1 or c.persist == 2)
            and (before[i].persistedValue ~= nil or equal(c.value, before[i].value))
          if c.persist == 0 then
            assert(disk == before[i].persistedValue, 'Unexpected persistent write: ' .. c.key)
          elseif not omitted then
            assert(equal(disk, c.value), 'Persisted readback mismatch: ' .. c.key)
          end
          if c.persist ~= 3 then
            assert(read and equal(value, c.value), 'Live readback mismatch: ' .. c.key)
          end
          if result == 2 then r.MarkProjectDirty(proj) end
          out[#out + 1] = {
            key = c.key,
            value = value,
            persistedValue = disk,
            apiResult = result,
            activation = omitted and 'saved as the default: REAPER omits the line'
              or (c.persist == 3 and 'INI persisted; effect/restart not verified')
              or (c.persist == 0 and 'live only; saved INI unchanged')
              or 'live readback verified',
          }
        end
      end)
      if not ok then
        local rollback = true
        for j = #applied, 1, -1 do
          local b = before[applied[j]]
          local success = pcall(function()
            if b.persist ~= 0 then
              if b.persistedValue == nil then
                assert(r.set_config_var_string(b.key, b.value, b.persist) ~= 0, 'Restore newly persisted default failed')
              else
                assert(r.set_config_var_string(b.key, b.persistedValue, b.persist) ~= 0, 'Restore persisted value failed')
              end
            end
            assert(r.set_config_var_string(b.key, b.value, 0) ~= 0, 'Restore live value failed')
            local valid, value = read_setting(b.key, p.changes[applied[j]].optionEncoding)
            assert(valid and value == b.value, 'Restore readback failed')
            local disk = common.ini_value(r, b.key)
            assert(disk == b.persistedValue or (b.persistedValue == nil and equal(disk, b.value)), 'Restore persisted readback failed')
          end)
          rollback = success and rollback
        end
        return nil, tostring(err) .. '; rollback=' .. tostring(rollback)
      end
      return { before = before, after = out, project = path, projectDirty = r.IsProjectDirty(proj), changed = true }
    end

    local q = (p.query or ''):lower()
    local filtered = {}
    for _, row in ipairs(rows) do
      if (row.section .. ' ' .. row.key):lower():find(q, 1, true) then
        filtered[#filtered + 1] = row
      end
    end
    local out = {}
    local offset = p.offset or 0
    local limit = p.limit or 100
    for i = offset + 1, math.min(#filtered, offset + limit) do
      local f = filtered[i]
      local ok, value = false, nil
      if f.main then ok, value = r.get_config_var_string(f.key) end
      local row = {
        section = f.section,
        key = f.key,
        persistedValue = f.persistedValue,
        apiReadable = ok,
        route = f.main and 'settings' or 'configuration_file',
      }
      if ok then row.value = value end
      out[#out + 1] = row
    end
    return {
      version = r.GetAppVersion(),
      file = r.get_ini_file(),
      total = #filtered,
      offset = offset,
      settings = out,
      limitations = 'API readability is not proof that a field is writable or that its meaning has been verified. Non-REAPER sections use configuration_file only while REAPER is closed.',
    }
  end

  function M.mouse_modifiers(p, host)
    local r = host.reaper
    if p.contexts then
      local contexts, unavailable, count = {}, {}, 0
      for _, name in ipairs(p.contexts) do
        local bindings, flags, found = {}, {}, 0
        for modifier = 0, 15 do
          local value = r.GetMouseModifier(name, modifier, '')
          bindings[modifier + 1] = value
          if value ~= '' then
            found = found + 1
            if value:match(' c$') then
              flags[tostring(modifier)] = r.GetMouseModifier(name, modifier + 1024, '')
            end
          end
        end
        if found > 0 then
          contexts[#contexts + 1] = { context = name, bindings = bindings, commandFlags = flags }
          count = count + found
        else
          unavailable[#unavailable + 1] = name
        end
      end
      return { version = r.GetAppVersion(), contexts = contexts, assignments = count, unavailable = unavailable }
    end

    if p.changes then
      local _, path, id = common.current(r)
      assert(path == p.expectedProject and id == p.expectedProjectId and r.GetAllProjectPlayStates(0) == 0, 'Project changed or transport active')
      local before, seen = {}, {}
      local function read(c)
        local value = r.GetMouseModifier(c.context, c.modifier, '')
        local flags
        if value:match(' c$') then flags = tonumber(r.GetMouseModifier(c.context, c.modifier + 1024, '')) end
        return value, flags
      end
      local function put(c, value, flags)
        r.SetMouseModifier(c.context, c.modifier, value)
        if flags ~= nil then r.SetMouseModifier(c.context, c.modifier + 1024, tostring(flags)) end
        local got, gotFlags = read(c)
        assert(got == value and (flags == nil or gotFlags == flags), 'Mouse binding readback mismatch')
      end
      for i, c in ipairs(p.changes) do
        assert(c.context ~= '-1' and math.tointeger(c.modifier) and c.modifier >= 0 and c.modifier <= 15, 'Invalid mouse binding')
        assert(c.value ~= '-1' and not c.value:find('[%z\r\n]'), 'Batch accepts explicit assignments only')
        local key = c.context .. '/' .. c.modifier
        assert(not seen[key], 'Repeated binding')
        seen[key] = true
        local value, flags = read(c)
        assert(value ~= '' and value == c.expected and (c.expectedFlags == nil or c.expectedFlags == flags), 'Stale mouse binding')
        assert(c.commandFlags == nil or c.value:match(' c$'), 'Flags require a command assignment')
        before[i] = { value = value, commandFlags = flags }
      end
      if p.dryRun then return { dryRun = true, before = before } end
      local attempted = 0
      local ok, err = pcall(function()
        for i, c in ipairs(p.changes) do
          attempted = i
          put(c, c.value, c.commandFlags)
        end
        for _, c in ipairs(p.changes) do
          local v, f = read(c)
          assert(v == c.value and (c.commandFlags == nil or f == c.commandFlags), 'Binding changed by another assignment')
        end
      end)
      if not ok then
        local restored = true
        for i = attempted, 1, -1 do
          if not pcall(put, p.changes[i], before[i].value, before[i].commandFlags) then restored = false end
        end
        return nil, tostring(err) .. '; rollback=' .. tostring(restored)
      end
      return { verified = #before, before = before }
    end

    local value = r.GetMouseModifier(p.context, p.modifier, '')
    assert(value ~= '', 'Unknown mouse context or modifier')
    if p.action == nil then return { context = p.context, modifier = p.modifier, value = value } end
    local _, path, id = common.current(r)
    assert(path == p.expectedProject and id == p.expectedProjectId, 'Project changed')
    assert(r.GetAllProjectPlayStates(0) == 0, 'Stop transports first')
    assert(p.expected == value, 'Expected mouse action stale')
    assert(type(p.action) == 'string' and not p.action:find('[\r\n%z]'), 'Invalid action')
    if p.dryRun then return { dryRun = true, before = value, after = p.action } end
    r.SetMouseModifier(p.context, p.modifier, p.action)
    local after = r.GetMouseModifier(p.context, p.modifier, '')
    if p.action ~= '-1' and after ~= p.action then
      r.SetMouseModifier(p.context, p.modifier, value)
      return nil, 'Mouse action readback differs; restored previous action'
    end
    return { before = value, after = after, context = p.context, modifier = p.modifier }
  end

  function M.shortcuts(p, host)
    local r = host.reaper
    local sec = r.SectionFromUniqueID(p.section or 0)
    assert(sec, 'Action section unavailable')
    local function bindings(id)
      local a = {}
      for i = 0, r.CountActionShortcuts(sec, id) - 1 do
        local ok, s = r.GetActionShortcutDesc(sec, id, i, '')
        if ok then a[#a + 1] = s end
      end
      return a
    end

    if p.action == 'find' then
      assert(type(p.shortcut) == 'string' and #p.shortcut > 0, 'shortcut required')
      local found = {}
      local i = 0
      while true do
        local id, name = r.kbd_enumerateActions(sec, i)
        if not id or id <= 0 then break end
        for index, key in ipairs(bindings(id)) do
          if key:lower() == p.shortcut:lower() then
            found[#found + 1] = {
              commandId = id,
              namedCommand = common.command_named(r, id),
              name = name,
              index = index - 1,
              shortcut = key,
              section = p.section,
            }
          end
        end
        i = i + 1
      end
      return { matches = found, section = p.section }
    end

    if p.action == 'register_script' then
      local validSections = { [0] = 1, [100] = 1, [32060] = 1, [32061] = 1, [32062] = 1, [32063] = 1 }
      assert(validSections[p.section], 'Scripts can be registered in sections 0, 100, 32060-32063')
      assert(type(p.script) == 'string' and p.script:match('^[^/\\:*?"<>|]+%.lua$'), 'script must be a .lua file name in REAPER Scripts')
      local path = r.GetResourcePath() .. '/Scripts/' .. p.script
      assert(r.file_exists(path), 'Copy the script into REAPER Scripts first: ' .. path)
      local function registered()
        local i = 0
        while true do
          local id, name = r.kbd_enumerateActions(sec, i)
          if not id or id <= 0 then return end
          if name:sub(-#p.script - 1) == ' ' .. p.script then return id, name end
          i = i + 1
        end
      end
      local id, name = registered()
      local already = id ~= nil
      if not id then
        local _, ppath, pid = common.current(r)
        assert(ppath == p.expectedProject and pid == p.expectedProjectId, 'Project changed')
        if p.dryRun then return { dryRun = true, script = path, section = p.section, alreadyRegistered = false } end
        assert(r.AddRemoveReaScript(true, p.section, path, true) > 0, 'AddRemoveReaScript failed')
        id, name = registered()
        assert(id, 'Registered script readback missing')
      end
      local named = r.ReverseNamedCommandLookup(id)
      return {
        commandId = id,
        namedCommand = named and ('_' .. named),
        name = name,
        script = path,
        section = p.section,
        alreadyRegistered = already,
        shortcuts = bindings(id),
        guiOperations = 0,
      }
    end

    assert(p.commandId, 'commandId required')
    p.commandId = common.command_number(r, p.commandId)
    local name = r.kbd_getTextFromCmd(p.commandId, sec)
    assert(name and name ~= '', 'Action not found in section')
    local before = bindings(p.commandId)
    if p.action == 'get' then
      return {
        commandId = p.commandId,
        namedCommand = common.command_named(r, p.commandId),
        name = name,
        section = p.section,
        shortcuts = before,
      }
    end

    local _, path, id = common.current(r)
    assert(path == p.expectedProject and id == p.expectedProjectId, 'Project changed')
    assert(r.GetAllProjectPlayStates(0) == 0, 'Stop transports first')
    assert(type(p.expectedShortcuts) == 'table' and #p.expectedShortcuts == #before, 'Expected shortcuts missing or changed')
    for i, v in ipairs(before) do assert(p.expectedShortcuts[i] == v, 'Shortcut changed') end
    assert(type(p.index) == 'number' and p.index % 1 == 0 and p.index >= -1, 'index required; -1 adds a shortcut')
    if p.action == 'delete' then
      assert(p.index >= 0 and p.index < #before, 'Shortcut index out of range')
    else
      assert(p.index == -1 or p.index < #before, 'Shortcut index out of range')
    end
    if p.dryRun then return { dryRun = true, action = p.action, before = before, index = p.index } end
    if p.action == 'delete' then
      local count = r.CountActionShortcuts(sec, p.commandId)
      assert(r.DeleteActionShortcut(sec, p.commandId, p.index), 'DeleteActionShortcut failed')
      local after = bindings(p.commandId)
      assert(r.CountActionShortcuts(sec, p.commandId) == count - 1, 'Shortcut deletion readback differs')
      return { before = before, after = after, commandId = p.commandId }
    end
    return nil, 'Use headless set/unbind/reset for shortcut changes'
  end

  function M.preferences(p, host)
    local r = host.reaper
    local before = common.preferences(r)
    if not p.changes or next(p.changes) == nil then return before end
    local allowed = {
      newTrackAutoArm = true,
      newTrackHeightPreset = true,
      newTrackInput = true,
      trackDoubleClickAction = true,
    }
    for k, v in pairs(p.changes) do
      if not allowed[k] then return nil, 'Unsupported preference: ' .. tostring(k) end
      if not p.expected or p.expected[k] == nil or p.expected[k] ~= before[k] then
        return nil, 'Expected current value missing or stale: ' .. k
      end
      if k == 'newTrackHeightPreset' then
        if type(v) ~= 'number' or v % 1 ~= 0 or v < 0 or v > 4 then return nil, 'Invalid height preset' end
      elseif k == 'newTrackInput' then
        if type(v) ~= 'number' or v % 1 ~= 0 or v < -1 or v > 8191 then return nil, 'Invalid default input' end
        if v ~= -1 and v ~= 6112 then
          return nil, 'Default input persistence is verified only for no input (-1) or all MIDI inputs/all channels (6112)'
        end
      elseif k == 'trackDoubleClickAction' then
        if type(v) ~= 'string' or not (v:match('^%d+$') or v:match('^%d+ c$')) then return nil, 'Invalid mouse action' end
      elseif type(v) ~= 'boolean' then
        return nil, 'Expected boolean: ' .. k
      end
    end
    if p.dryRun then return { dryRun = true, before = before, requested = p.changes } end

    local oldFlags = common.config_number(r, 'deftrackrecflags')
    local oldInputDisk = common.ini_value(r, 'deftrackrecinput')
    if p.changes.newTrackInput ~= nil and oldInputDisk == nil then
      return nil, 'Saved default input must exist before changing it'
    end

    local function set_pref(key, value, persist)
      local result = r.set_config_var_string(key, tostring(value), persist)
      assert(result ~= 0 and (persist ~= 1 or result == 1), 'Preference write rejected: ' .. key)
      if persist == 1 then
        local saved = common.ini_value(r, key)
        assert(
          saved == tostring(value) or (key == 'deftrackrecflags' and saved == nil and tostring(value) == '256'),
          'Preference saved readback failed: ' .. key
        )
      end
    end

    local function write_all(values)
      if values.newTrackAutoArm ~= nil then
        set_pref('deftrackrecflags', values.newTrackAutoArm and (oldFlags | 2) or (oldFlags & ~2), 1)
      end
      if values.newTrackHeightPreset ~= nil then
        set_pref('defvzoom', values.newTrackHeightPreset, 1)
      end
      if values.newTrackInput ~= nil then
        if values.newTrackInput == 6112 then
          assert(r.GetAppVersion():match('^7%.86/'), 'MIDI default serialization must be verified for this REAPER version')
        end
        local disk = values.newTrackInput == 6112 and 5088 or values.newTrackInput
        set_pref('deftrackrecinput', disk, 1)
        set_pref('deftrackrecinput', values.newTrackInput, 0)
        assert(tonumber(common.ini_value(r, 'deftrackrecinput')) == disk, 'Default input saved readback failed')
      end
      if values.trackDoubleClickAction ~= nil then
        r.SetMouseModifier('MM_CTX_TRACK_DBLCLK', 0, values.trackDoubleClickAction)
      end
    end

    local after
    local ok, err = pcall(function()
      write_all(p.changes)
      after = common.preferences(r)
      for k, v in pairs(p.changes) do
        assert(after[k] == v, 'Preference live readback failed: ' .. k)
      end
    end)
    if not ok then
      local rollback, why = pcall(function()
        if p.changes.newTrackAutoArm ~= nil then set_pref('deftrackrecflags', oldFlags, 1) end
        if p.changes.newTrackHeightPreset ~= nil then set_pref('defvzoom', before.newTrackHeightPreset, 1) end
        if p.changes.newTrackInput ~= nil then
          set_pref('deftrackrecinput', oldInputDisk, 1)
          set_pref('deftrackrecinput', before.newTrackInput, 0)
        end
        if p.changes.trackDoubleClickAction ~= nil then
          r.SetMouseModifier('MM_CTX_TRACK_DBLCLK', 0, before.trackDoubleClickAction)
        end
        local restored = common.preferences(r)
        for k in pairs(p.changes) do assert(restored[k] == before[k], 'Rollback live mismatch: ' .. k) end
        if p.changes.newTrackInput ~= nil then
          assert(common.ini_value(r, 'deftrackrecinput') == oldInputDisk, 'Rollback saved input mismatch')
        end
      end)
      return nil, tostring(err) .. '; rollback=' .. tostring(rollback) .. (rollback and '' or '; ' .. tostring(why))
    end
    return {
      before = before,
      after = after,
      persistedNewTrackInput = common.ini_value(r, 'deftrackrecinput'),
      undoable = false,
      note = 'Live MIDI input 6112 is saved as native INI code 5088; existing tracks are unchanged. Restart verification is separate.',
    }
  end

  return M
end
