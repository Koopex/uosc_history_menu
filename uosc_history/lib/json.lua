-- 自带的严格 JSON 编解码（Lua 5.1/5.2 兼容，无外部依赖）。
-- 这样 infra/codec 与 store 可以直接在 mpv 之外单测，测试与实际写盘走同一份实现。

local M = {}

M.null = setmetatable({}, { __tostring = function() return 'null' end })

local function is_array(t)
    local n = 0
    local max = 0
    for k in pairs(t) do
        if type(k) ~= 'number' or k < 1 or k ~= math.floor(k) then
            return false, nil
        end
        n = n + 1
        if k > max then max = k end
    end
    if max ~= n then return false, nil end
    return true, n
end

local function encode_string(s)
    local map = {
        ['"'] = '\\"', ['\\'] = '\\\\', ['\b'] = '\\b', ['\f'] = '\\f',
        ['\n'] = '\\n', ['\r'] = '\\r', ['\t'] = '\\t',
    }
    return '"' .. s:gsub('[%z\1-\31\\"]', function(c)
        return map[c] or string.format('\\u%04x', string.byte(c))
    end) .. '"'
end

local function encode_number(n)
    if n ~= n or n == math.huge or n == -math.huge then
        return nil, 'not a finite number'
    end
    if n == math.floor(n) and math.abs(n) < 1e17 then
        return string.format('%.0f', n)
    end
    return string.format('%.17g', n)
end

local function encode_value(v, out, seen)
    local t = type(v)
    if v == M.null then
        out[#out + 1] = 'null'
    elseif t == 'nil' then
        out[#out + 1] = 'null'
    elseif t == 'boolean' then
        out[#out + 1] = v and 'true' or 'false'
    elseif t == 'number' then
        local s, err = encode_number(v)
        if not s then return nil, err end
        out[#out + 1] = s
    elseif t == 'string' then
        out[#out + 1] = encode_string(v)
    elseif t == 'table' then
        if seen[v] then return nil, 'cycle in table' end
        seen[v] = true
        local arr, n = is_array(v)
        if arr then
            out[#out + 1] = '['
            for i = 1, n do
                if i > 1 then out[#out + 1] = ',' end
                local ok, err = encode_value(v[i], out, seen)
                if not ok then return nil, err end
            end
            out[#out + 1] = ']'
        else
            local keys = {}
            for k in pairs(v) do
                if type(k) ~= 'string' then return nil, 'object key must be a string' end
                keys[#keys + 1] = k
            end
            table.sort(keys)
            out[#out + 1] = '{'
            for i, k in ipairs(keys) do
                if i > 1 then out[#out + 1] = ',' end
                out[#out + 1] = encode_string(k)
                out[#out + 1] = ':'
                local ok, err = encode_value(v[k], out, seen)
                if not ok then return nil, err end
            end
            out[#out + 1] = '}'
        end
        seen[v] = nil
    else
        return nil, 'unsupported type: ' .. t
    end
    return true
end

--- 把 Lua 值编码成 JSON 字符串；数组按 1..n 连续整数键判断，空表默认编码为 []。
function M.encode(value)
    local out = {}
    local ok, err = encode_value(value, out, {})
    if not ok then return nil, err end
    return table.concat(out)
end

--- 解码严格 JSON；成功返回 table，失败返回 nil, err。
function M.decode(text)
    if type(text) ~= 'string' then return nil, 'not a string' end
    local pos = 1
    local len = #text
    local function fail(msg)
        error({ json_error = msg .. ' at byte ' .. tostring(pos) })
    end
    local function skip_ws()
        while pos <= len do
            local b = string.byte(text, pos)
            if b == 32 or b == 9 or b == 10 or b == 13 then
                pos = pos + 1
            else
                break
            end
        end
    end
    local parse_value
    local function parse_string()
        pos = pos + 1 -- opening quote
        local buf = {}
        while pos <= len do
            local c = string.sub(text, pos, pos)
            if c == '"' then
                pos = pos + 1
                return table.concat(buf)
            elseif c == '\\' then
                pos = pos + 1
                local e = string.sub(text, pos, pos)
                if e == '"' or e == '\\' or e == '/' then
                    buf[#buf + 1] = e; pos = pos + 1
                elseif e == 'b' then buf[#buf + 1] = '\b'; pos = pos + 1
                elseif e == 'f' then buf[#buf + 1] = '\f'; pos = pos + 1
                elseif e == 'n' then buf[#buf + 1] = '\n'; pos = pos + 1
                elseif e == 'r' then buf[#buf + 1] = '\r'; pos = pos + 1
                elseif e == 't' then buf[#buf + 1] = '\t'; pos = pos + 1
                elseif e == 'u' then
                    local hex = string.sub(text, pos + 1, pos + 4)
                    if not hex:match('^%x%x%x%x$') then fail('bad unicode escape') end
                    local cp = tonumber(hex, 16)
                    pos = pos + 5
                    if cp >= 0xD800 and cp <= 0xDBFF then
                        local next_two = string.sub(text, pos, pos + 1)
                        local hex2 = string.sub(text, pos + 2, pos + 5)
                        if next_two == '\\u' and hex2:match('^%x%x%x%x$') then
                            local low = tonumber(hex2, 16)
                            if low >= 0xDC00 and low <= 0xDFFF then
                                cp = 0x10000 + ((cp - 0xD800) * 0x400) + (low - 0xDC00)
                                pos = pos + 6
                            end
                        end
                    end
                    if cp < 0x80 then
                        buf[#buf + 1] = string.char(cp)
                    elseif cp < 0x800 then
                        buf[#buf + 1] = string.char(0xC0 + math.floor(cp / 0x40), 0x80 + cp % 0x40)
                    elseif cp < 0x10000 then
                        buf[#buf + 1] = string.char(0xE0 + math.floor(cp / 0x1000),
                            0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
                    else
                        buf[#buf + 1] = string.char(0xF0 + math.floor(cp / 0x40000),
                            0x80 + math.floor(cp / 0x1000) % 0x40,
                            0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
                    end
                else
                    fail('bad escape')
                end
            else
                local b = string.byte(c)
                if b < 32 then fail('control character in string') end
                buf[#buf + 1] = c
                pos = pos + 1
            end
        end
        fail('unterminated string')
    end
    local function parse_number()
        local start = pos
        local c = string.sub(text, pos, pos)
        if c == '-' then pos = pos + 1; c = string.sub(text, pos, pos) end
        if not c:match('%d') then fail('bad number') end
        if c == '0' then
            pos = pos + 1
        else
            while pos <= len and string.sub(text, pos, pos):match('%d') do pos = pos + 1 end
        end
        local dot = string.sub(text, pos, pos)
        if dot == '.' then
            pos = pos + 1
            if not string.sub(text, pos, pos):match('%d') then fail('bad fraction') end
            while pos <= len and string.sub(text, pos, pos):match('%d') do pos = pos + 1 end
        end
        local e = string.sub(text, pos, pos)
        if e == 'e' or e == 'E' then
            pos = pos + 1
            local s = string.sub(text, pos, pos)
            if s == '+' or s == '-' then pos = pos + 1 end
            if not string.sub(text, pos, pos):match('%d') then fail('bad exponent') end
            while pos <= len and string.sub(text, pos, pos):match('%d') do pos = pos + 1 end
        end
        local num = tonumber(string.sub(text, start, pos - 1))
        if not num then fail('bad number') end
        return num
    end
    local function parse_array(depth)
        pos = pos + 1
        local arr = {}
        skip_ws()
        if string.sub(text, pos, pos) == ']' then pos = pos + 1; return arr end
        while true do
            local v = parse_value(depth + 1)
            arr[#arr + 1] = v
            skip_ws()
            local c = string.sub(text, pos, pos)
            if c == ',' then pos = pos + 1; skip_ws()
            elseif c == ']' then pos = pos + 1; return arr
            else fail('expected , or ]') end
        end
    end
    local function parse_object(depth)
        pos = pos + 1
        local obj = {}
        skip_ws()
        if string.sub(text, pos, pos) == '}' then pos = pos + 1; return obj end
        while true do
            skip_ws()
            if string.sub(text, pos, pos) ~= '"' then fail('expected string key') end
            local key = parse_string()
            skip_ws()
            if string.sub(text, pos, pos) ~= ':' then fail('expected :') end
            pos = pos + 1
            local v = parse_value(depth + 1)
            obj[key] = v
            skip_ws()
            local c = string.sub(text, pos, pos)
            if c == ',' then pos = pos + 1
            elseif c == '}' then pos = pos + 1; return obj
            else fail('expected , or }') end
        end
    end
    parse_value = function(depth)
        if depth > 100 then fail('too deep') end
        skip_ws()
        local c = string.sub(text, pos, pos)
        if c == '"' then return parse_string()
        elseif c == '{' then return parse_object(depth)
        elseif c == '[' then return parse_array(depth)
        elseif c == '-' or c:match('%d') then return parse_number()
        elseif string.sub(text, pos, pos + 3) == 'true' then pos = pos + 4; return true
        elseif string.sub(text, pos, pos + 4) == 'false' then pos = pos + 5; return false
        elseif string.sub(text, pos, pos + 3) == 'null' then pos = pos + 4; return M.null
        else fail('unexpected character') end
    end
    local ok, result = pcall(function()
        local v = parse_value(0)
        skip_ws()
        if pos <= len then fail('trailing data') end
        return v
    end)
    if not ok then
        if type(result) == 'table' and result.json_error then return nil, result.json_error end
        return nil, tostring(result)
    end
    return result
end

return M
