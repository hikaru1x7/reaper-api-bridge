-- Small strict JSON codec for the file-based IPC transport. No executable input.

local M = {}

local array_mt = { __json_array = true }
local object_mt = { __json_object = true }
M.null = setmetatable({}, { __json_null = true })

local ESCAPE_DECODE = {
  ['"'] = '"',
  ['\\'] = '\\',
  ['/'] = '/',
  b = '\b',
  f = '\f',
  n = '\n',
  r = '\r',
  t = '\t',
}

local ESCAPE_ENCODE = {
  ['"'] = '\\"',
  ['\\'] = '\\\\',
  ['\b'] = '\\b',
  ['\f'] = '\\f',
  ['\n'] = '\\n',
  ['\r'] = '\\r',
  ['\t'] = '\\t',
}

function M.decode(text)
  local pos, n = 1, #text

  local function skip_ws()
    local _, b = text:find('^[ \t\r\n]*', pos)
    pos = (b or pos - 1) + 1
  end

  local parse_value

  local function parse_string()
    assert(text:sub(pos, pos) == '"', 'Expected JSON string')
    pos = pos + 1
    local out = {}
    while pos <= n do
      local c = text:sub(pos, pos)
      pos = pos + 1
      if c == '"' then
        return table.concat(out)
      end
      if c == '\\' then
        local e = text:sub(pos, pos)
        pos = pos + 1
        if e == 'u' then
          local hex = text:sub(pos, pos + 3)
          assert(hex:match('^%x%x%x%x$'), 'Invalid JSON unicode')
          local cp = tonumber(hex, 16)
          pos = pos + 4
          if cp >= 0xD800 and cp <= 0xDBFF then
            assert(text:sub(pos, pos + 1) == '\\u', 'Missing low surrogate')
            local low = tonumber(text:sub(pos + 2, pos + 5), 16)
            assert(low and low >= 0xDC00 and low <= 0xDFFF, 'Invalid low surrogate')
            pos = pos + 6
            cp = 0x10000 + (cp - 0xD800) * 1024 + low - 0xDC00
          else
            assert(cp < 0xDC00 or cp > 0xDFFF, 'Unexpected low surrogate')
          end
          out[#out + 1] = utf8.char(cp)
        else
          assert(ESCAPE_DECODE[e], 'Invalid JSON escape')
          out[#out + 1] = ESCAPE_DECODE[e]
        end
      else
        assert(c:byte() >= 32, 'Control character in JSON string')
        out[#out + 1] = c
      end
    end
    error('Unterminated JSON string')
  end

  parse_value = function(depth)
    assert(depth < 80, 'JSON nesting too deep')
    skip_ws()
    local c = text:sub(pos, pos)
    if c == '"' then
      return parse_string()
    elseif c == '{' then
      pos = pos + 1
      skip_ws()
      local out = setmetatable({}, object_mt)
      if text:sub(pos, pos) == '}' then
        pos = pos + 1
        return out
      end
      while true do
        skip_ws()
        local k = parse_string()
        skip_ws()
        assert(text:sub(pos, pos) == ':', 'Expected colon')
        pos = pos + 1
        assert(out[k] == nil, 'Duplicate JSON key')
        out[k] = parse_value(depth + 1)
        skip_ws()
        local sep = text:sub(pos, pos)
        pos = pos + 1
        if sep == '}' then return out end
        assert(sep == ',', 'Expected comma')
      end
    elseif c == '[' then
      pos = pos + 1
      skip_ws()
      local out = setmetatable({}, array_mt)
      if text:sub(pos, pos) == ']' then
        pos = pos + 1
        return out
      end
      while true do
        out[#out + 1] = parse_value(depth + 1)
        skip_ws()
        local sep = text:sub(pos, pos)
        pos = pos + 1
        if sep == ']' then return out end
        assert(sep == ',', 'Expected comma')
      end
    elseif text:sub(pos, pos + 3) == 'true' then
      pos = pos + 4
      return true
    elseif text:sub(pos, pos + 4) == 'false' then
      pos = pos + 5
      return false
    elseif text:sub(pos, pos + 3) == 'null' then
      pos = pos + 4
      return M.null
    else
      local token = text:match('^-?%d+%.?%d*[eE]?[+-]?%d*', pos)
      assert(token and #token > 0, 'Invalid JSON value')
      assert(not token:match('^-?0%d'), 'Leading zero')
      local num = tonumber(token)
      assert(num and num == num and math.abs(num) < math.huge, 'Invalid JSON number')
      pos = pos + #token
      return num
    end
  end

  local result = parse_value(0)
  skip_ws()
  assert(pos > n, 'Trailing JSON input')
  return result
end

local function quote(s)
  return '"' .. s:gsub('[%z\1-\31\\"]', function(c)
    return ESCAPE_ENCODE[c] or string.format('\\u%04x', c:byte())
  end) .. '"'
end

function M.encode(value)
  local active = {}
  local function encode_value(v)
    local t = type(v)
    if v == M.null or t == 'nil' then
      return 'null'
    elseif t == 'boolean' then
      return v and 'true' or 'false'
    elseif t == 'number' then
      assert(v == v and math.abs(v) < math.huge, 'Non-finite JSON number')
      if math.type(v) == 'integer' then return tostring(v) end
      -- Preserve full IEEE-754 precision so callers can echo values back for exact checks.
      local s = string.format('%.14g', v)
      if tonumber(s) ~= v then s = string.format('%.17g', v) end
      return s
    elseif t == 'string' then
      return quote(v)
    elseif t == 'table' then
      assert(not active[v], 'Circular JSON object')
      active[v] = true
      local isArray = not (getmetatable(v) or {}).__json_object
      local count = 0
      for k in pairs(v) do
        count = count + 1
        if type(k) ~= 'number' or k % 1 ~= 0 or k < 1 then
          isArray = false
        end
      end
      local out = {}
      if isArray then
        assert(count == #v, 'Sparse JSON array')
        for _, x in ipairs(v) do out[#out + 1] = encode_value(x) end
        active[v] = nil
        return '[' .. table.concat(out, ',') .. ']'
      end
      for k, x in pairs(v) do
        assert(type(k) == 'string', 'JSON object keys must be strings')
        out[#out + 1] = quote(k) .. ':' .. encode_value(x)
      end
      table.sort(out)
      active[v] = nil
      return '{' .. table.concat(out, ',') .. '}'
    end
    error('Unsupported JSON type: ' .. t)
  end
  return encode_value(value)
end

return M
