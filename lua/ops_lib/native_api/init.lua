-- Typed headless dispatcher for 620+ official REAPER ReaScript APIs.
-- Orchestrates: resolve -> guards -> dryRun -> Undo block -> execute -> postprocess -> rollback.

return function(common, libRoot)
  local resolve = dofile(libRoot .. 'native_api/resolve.lua')
  local guards = dofile(libRoot .. 'native_api/guards.lua')
  local postprocess = dofile(libRoot .. 'native_api/postprocess.lua')

  local function native_api(p, host)
    local r = host.reaper
    local proj, path, id = common.current(r)
    assert(path == p.expectedProject and id == p.expectedProjectId, 'Project changed')

    local state = r.GetProjectStateChangeCount(proj)
    if #p.calls == 0 then
      return {
        project = path,
        projectId = id,
        stateChangeCount = state,
        dirty = r.IsProjectDirty(proj),
        playState = r.GetPlayStateEx(proj),
      }
    end

    local handles = {}
    local function prepare_call(call, definition, executing)
      local args = resolve.coerce_args(r, proj, common, call, definition, handles, executing)
      local write, screen = guards.classify_write(call, definition, args)
      guards.validate_safety(r, proj, host, common, call, definition, args, write)
      local audio = guards.is_audio_edit(r, common, definition, args, write)
      return args, write, audio, screen
    end

    -- Phase 1: Validate every call before mutating anything.
    local writes, audioEdit, screens = false, false, false
    for i, call in ipairs(p.calls) do
      local _, write, audio, screen = prepare_call(call, p.definitions[i], false)
      writes = write or writes
      audioEdit = audio or audioEdit
      screens = screen or screens
    end

    if screens then
      assert(p.write == true, 'Changing windows or user input requires write:true')
    end
    if writes then
      assert(p.write == true, 'Mutation requires write:true')
      assert(p.expectedStateChangeCount == state, 'Project changed since inspection')
      assert(r.GetAllProjectPlayStates(0) == 0, 'Stop all transports before edits')
    end
    if p.dryRun then
      return {
        dryRun = true,
        writes = writes,
        screenChanges = screens,
        audioEdit = audioEdit,
        calls = #p.calls,
        stateChangeCount = state,
      }
    end

    local zoomBefore
    for _, call in ipairs(p.calls) do
      if call['function'] == 'InsertTrackAtIndex' or call['function'] == 'InsertTrackInProject' then
        local available
        available, zoomBefore = r.get_config_var_string('vzoom3')
        assert(available, 'Cannot inspect original vzoom3')
        break
      end
    end

    local undoLabel = 'MCP: native API batch ' .. tostring(r.time_precise())
    if writes then
      r.Undo_BeginBlock2(proj)
      r.PreventUIRefresh(1)
    end

    local outputs = {}
    local post = {
      midiSort = {},
      envelopeSort = {},
      spectralSort = {},
      fxDone = {},
      markerSort = false,
      timelineRefresh = false,
      zoomTouched = false,
    }

    -- Phase 2: Execute calls inside the Undo block and collect readbacks.
    local ok, err = pcall(function()
      for i, call in ipairs(p.calls) do
        call.arrays = nil
        local definition = p.definitions[i]
        local args, callWrites = prepare_call(call, definition, true)
        local values = table.pack(r[definition.name](table.unpack(args, 1, #call.args)))

        postprocess.track_deferred_ops(r, definition, args, callWrites, post)
        local readback = postprocess.verify_write_result(r, proj, common, call, definition, args, values, callWrites, post)
        local serialized = postprocess.serialize_returns(r, proj, common, resolve, call, definition, args, values, i, handles)
        outputs[#outputs + 1] = {
          ['function'] = definition.name,
          returns = serialized,
          numericReadback = readback,
        }
      end
      postprocess.flush_deferred_ops(r, proj, post)
    end)

    if writes then
      r.PreventUIRefresh(-1)
      r.TrackList_AdjustWindows(false)
      r.UpdateArrange()
      r.Undo_EndBlock2(proj, undoLabel, -1)
    end

    -- Phase 3: Roll back project edits and zoom on error.
    if not ok then
      local rollback = false
      if writes and r.Undo_CanUndo2(proj) == undoLabel then
        r.Undo_DoUndo2(proj)
        rollback = true
      end
      local zoomReport = ''
      if post.zoomTouched then
        local restoreOK, restoreErr = pcall(r.set_config_var_string, 'vzoom3', zoomBefore, 0)
        local readOK, available, actual = pcall(r.get_config_var_string, 'vzoom3')
        zoomReport = '; vzoom3Restored=' .. tostring(readOK and available and actual == zoomBefore)
          .. '; vzoom3Actual=' .. tostring(readOK and available and actual or '<unavailable>')
        if not restoreOK then
          zoomReport = zoomReport .. '; vzoom3RestoreError=' .. tostring(restoreErr)
        end
      end
      for take in pairs(post.midiSort) do
        if r.ValidatePtr2(proj, take, 'MediaItem_Take*') then
          r.MIDI_Sort(take)
        end
      end
      return nil, tostring(err) .. '; projectUndoApplied=' .. tostring(rollback) .. zoomReport
    end

    return {
      project = path,
      projectId = id,
      stateChangeCount = r.GetProjectStateChangeCount(proj),
      dirty = r.IsProjectDirty(proj),
      writes = writes,
      guiOperations = 0,
      results = outputs,
    }
  end

  return native_api
end
