-- 剪贴板交换格式（P6）：
-- 新格式：{ format = "uosc_history.bookmarks", version = 1, op = "copy"|"cut", op_id, nodes }
-- 旧格式只在 legacy 适配器里解析一次；反斜杠翻倍重试仅发生在 legacy 分支。

local json = require('lib.json')
local paths = require('domain.paths')

local M = {}

M.FORMAT = 'uosc_history.bookmarks'
M.VERSION = 1
M.MAX_DEPTH = 32

local function valid_path(s)
    return type(s) == 'string' and s ~= '' and not s:find('[\001-\031]')
end

local function normalize_legacy_node(v, depth)
    depth = depth or 0
    if depth > M.MAX_DEPTH then return nil end
    if type(v) == 'string' then
        if not valid_path(v) then return nil end
        return { title = paths.title_from_path(v), path = v }
    end
    if type(v) ~= 'table' then return nil end
    if type(v.title) ~= 'string' or v.title == '' then return nil end
    if type(v.items) == 'table' then
        local items = {}
        for _, child in ipairs(v.items) do
            local c = normalize_legacy_node(child, depth + 1)
            if c then items[#items + 1] = c end
        end
        return { title = v.title, items = items }
    end
    if type(v.value) == 'string' and valid_path(v.value) then
        return { title = v.title, path = v.value }
    end
    if type(v.path) == 'string' and valid_path(v.path) then
        return { title = v.title, path = v.path }
    end
    return nil
end

local function normalize_export_node(v, depth)
    depth = depth or 0
    if depth > M.MAX_DEPTH or type(v) ~= 'table' then return nil end
    if type(v.title) ~= 'string' or v.title == '' then return nil end
    if type(v.items) == 'table' then
        local items = {}
        for _, child in ipairs(v.items) do
            local c = normalize_export_node(child, depth + 1)
            if not c then return nil end
            items[#items + 1] = c
        end
        local out = { title = v.title, items = items }
        if v.quick_mark == true then out.quick_mark = true end
        return out
    end
    if valid_path(v.path) then return { title = v.title, path = v.path } end
    return nil
end

local function normalize_export_nodes(nodes)
    if type(nodes) ~= 'table' or #nodes == 0 then return nil end
    local out = {}
    for _, n in ipairs(nodes) do
        local c = normalize_export_node(n)
        if not c then return nil end
        out[#out + 1] = c
    end
    return out
end
M.normalize_export_nodes = normalize_export_nodes

function M.encode_export(op, op_id, nodes)
    return {
        format = M.FORMAT,
        version = M.VERSION,
        op = (op == 'cut') and 'cut' or 'copy',
        op_id = op_id,
        nodes = nodes,
    }
end

function M.encode_export_json(op, op_id, nodes)
    return json.encode(M.encode_export(op, op_id, nodes))
end

--- 只解 v1 envelope；不合法时返回 nil, reason。
function M.decode_envelope(value)
    if type(value) ~= 'table' or value.format ~= M.FORMAT then return nil, 'not_envelope' end
    if value.version ~= M.VERSION then return nil, 'unsupported_version' end
    if value.op ~= 'copy' and value.op ~= 'cut' then return nil, 'bad_op' end
    if type(value.op_id) ~= 'string' or value.op_id == '' then return nil, 'bad_op_id' end
    local nodes = normalize_export_nodes(value.nodes)
    if not nodes then return nil, 'bad_nodes' end
    return { kind = 'envelope', op = value.op, op_id = value.op_id, nodes = nodes }
end

local function legacy_table_result(value)
    if type(value) ~= 'table' then return nil end
    if value[1] ~= nil then
        local nodes, skipped = {}, 0
        for _, v in ipairs(value) do
            local n = normalize_legacy_node(v)
            if n then nodes[#nodes + 1] = n else skipped = skipped + 1 end
        end
        if #nodes == 0 then return { kind = 'invalid', nodes = {}, skipped = skipped, reason = 'no_valid_nodes' } end
        return { kind = 'legacy_json', nodes = nodes, skipped = skipped }
    end
    local n = normalize_legacy_node(value)
    if not n then return { kind = 'invalid', nodes = {}, skipped = 1, reason = 'bad_legacy_node' } end
    return { kind = 'legacy_json', nodes = { n }, skipped = 0 }
end

--- 唯一解析入口：返回 { kind = envelope|legacy_json|path|empty|invalid, nodes, skipped, ... }。
function M.import_text(text)
    if type(text) ~= 'string' then return { kind = 'invalid', nodes = {}, skipped = 0, reason = 'not_string' } end
    local trimmed = text:match('^%s*(.-)%s*$') or ''
    if trimmed == '' then return { kind = 'empty', nodes = {}, skipped = 0, reason = 'empty' } end

    local value, err = json.decode(trimmed)
    if value ~= nil then
        if type(value) == 'table' then
            if value.format ~= nil then
                local env, reason = M.decode_envelope(value)
                if not env then return { kind = 'invalid', nodes = {}, skipped = 0, reason = reason } end
                return env
            end
            local res = legacy_table_result(value)
            return res or { kind = 'invalid', nodes = {}, skipped = 0, reason = 'bad_legacy_node' }
        elseif type(value) == 'string' then
            if not valid_path(value) then return { kind = 'invalid', nodes = {}, skipped = 0, reason = 'bad_path' } end
            return { kind = 'path', nodes = { normalize_legacy_node(value) }, skipped = 0, value = value }
        end
        return { kind = 'invalid', nodes = {}, skipped = 0, reason = 'bad_json_type' }
    end

    local first = trimmed:sub(1, 1)
    if first == '{' or first == '[' then
        -- legacy 手写反斜杠未转义：只对旧格式对象/数组加倍重试；不用于新信封
        if trimmed:find('\\', 1, true) then
            local doubled = trimmed:gsub('\\', '\\\\')
            local v2 = json.decode(doubled)
            if type(v2) == 'table' and v2.format == nil then
                local res = legacy_table_result(v2)
                if res and res.kind == 'legacy_json' then return res end
            end
        end
        return { kind = 'invalid', nodes = {}, skipped = 0, reason = err or 'json_error' }
    end
    local quoted = trimmed:match("^'(.*)'$") or trimmed:match('^"(.*)"$')
    local candidate = quoted or trimmed
    if not valid_path(candidate) then
        return { kind = 'invalid', nodes = {}, skipped = 0, reason = 'bad_path' }
    end
    local node = normalize_legacy_node(candidate)
    if not node then return { kind = 'invalid', nodes = {}, skipped = 0, reason = 'bad_path' } end
    return { kind = 'path', nodes = { node }, skipped = 0, value = candidate }
end

return M
