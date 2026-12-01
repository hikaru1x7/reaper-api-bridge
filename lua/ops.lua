-- REAPER ops module entry point (installed as Scripts/reaper-api-bridge/ops.lua).
-- Assembles the modular Lua handlers from ops_lib/ while preserving exact
-- command names for bridge.lua.

local libRoot = reaper.GetResourcePath() .. '/Scripts/reaper-api-bridge/ops_lib/'
local common = dofile(libRoot .. 'common.lua')

local handlers = {
  native_api = dofile(libRoot .. 'native_api/init.lua')(common, libRoot),
}

local groups = {
  'handlers/project.lua',
  'handlers/settings.lua',
  'handlers/media_fx.lua',
  'handlers/native_bridge.lua',
}

for _, relPath in ipairs(groups) do
  local group = dofile(libRoot .. relPath)(common)
  for name, fn in pairs(group) do
    assert(handlers[name] == nil, 'Duplicate ops handler: ' .. name)
    handlers[name] = fn
  end
end

return handlers
