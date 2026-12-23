-- 多实例状态合并（纯函数）：按 id 并集 + 记录级 LWW + 删除墓碑优先。
-- merge_states 必须满足幂等 / 交换 / 结合；相同输入永远得到相同输出。
-- 不修改输入表，返回值是独立的新表。

local M = {}

local PREF_KEYS = { 'log', 'filter', 'quick_mark' }

local function copy_shallow(t)
    local r = {}
    for k, v in pairs(t) do r[k] = v end
    return r
end

local function cmp(a, b)
    if a < b then return -1 elseif a > b then return 1 end
    return 0
end

local function meta_cmp(a, b)
    local c = cmp(a.updated_at or 0, b.updated_at or 0)
    if c ~= 0 then return c end
    c = cmp(a.updated_seq or 0, b.updated_seq or 0)
    if c ~= 0 then return c end
    return cmp(a.updated_by or '', b.updated_by or '')
end

local function history_key(e)
    return table.concat({
        e.path or '', e.media_title or '', e.datetime or '', tostring(e.created_at or 0),
        e.status or '', tostring(e.pos or 0), tostring(e.duration or 0),
        tostring(e.url == true), tostring(e.live == true), tostring(e.ended_at or ''),
        e.audio_path or '', e.referer or '',
    }, '\0')
end

local function node_key(n)
    return table.concat({
        n.kind or '', n.title or '', n.path or '', n.parent_id or '',
        tostring(n.sort_key or 0), tostring(n.quick_mark == true),
    }, '\0')
end

--- 返回 a 是否严格优先于 b（按元数据；元数据相同则按内容做确定性 tie-break，保证可交换）。
local function wins_history(a, b)
    local c = meta_cmp(a, b)
    if c ~= 0 then return c > 0 end
    return history_key(a) > history_key(b)
end

local function wins_node(a, b)
    local c = meta_cmp(a, b)
    if c ~= 0 then return c > 0 end
    return node_key(a) > node_key(b)
end

local function wins_tombstone(a, b)
    local c = cmp(a.deleted_at or 0, b.deleted_at or 0)
    if c ~= 0 then return c > 0 end
    c = cmp(a.deleted_by or '', b.deleted_by or '')
    if c ~= 0 then return c > 0 end
    return false
end

local function merge_tombstones(ta, tb)
    local map = {}
    local function add(list)
        for _, t in ipairs(list or {}) do
            if type(t) == 'table' and t.id ~= nil then
                local cur = map[t.id]
                if not cur or wins_tombstone(t, cur) then
                    map[t.id] = { id = t.id, deleted_at = t.deleted_at or 0, deleted_by = t.deleted_by }
                end
            end
        end
    end
    add(ta); add(tb)
    local out = {}
    for _, t in pairs(map) do out[#out + 1] = t end
    table.sort(out, function(a, b) return a.id < b.id end)
    return out
end

local function merge_history(ea, ta, eb, tb)
    local tombs = merge_tombstones(ta, tb)
    local dead = {}
    for _, t in ipairs(tombs) do dead[t.id] = true end
    local map = {}
    local function add(list)
        for _, e in ipairs(list or {}) do
            if type(e) == 'table' and e.id ~= nil and not dead[e.id] then
                local cur = map[e.id]
                if not cur or wins_history(e, cur) then
                    map[e.id] = copy_shallow(e)
                end
            end
        end
    end
    add(ea); add(eb)
    local entries = {}
    for _, e in pairs(map) do entries[#entries + 1] = e end
    table.sort(entries, function(a, b)
        local ca, cb = a.created_at or 0, b.created_at or 0
        if ca ~= cb then return ca > cb end
        return tostring(a.id) > tostring(b.id)
    end)
    return entries, tombs
end

local function merge_bookmarks(na, ta, nb, tb)
    local tombs = merge_tombstones(ta, tb)
    local dead = {}
    for _, t in ipairs(tombs) do dead[t.id] = true end
    local map = {}
    local function add(list)
        for _, n in ipairs(list or {}) do
            if type(n) == 'table' and n.id ~= nil and not dead[n.id] then
                local cur = map[n.id]
                if not cur or wins_node(n, cur) then
                    map[n.id] = copy_shallow(n)
                end
            end
        end
    end
    add(na); add(nb)
    local nodes = {}
    for _, n in pairs(map) do nodes[#nodes + 1] = n end
    table.sort(nodes, function(a, b) return tostring(a.id) < tostring(b.id) end)
    return nodes, tombs
end

local function value_key(v)
    local t = type(v)
    if t == 'string' then return 's:' .. v end
    if t == 'number' then return 'n:' .. string.format('%.17g', v) end
    if t == 'boolean' then return v and 'b:1' or 'b:0' end
    return '?:' .. tostring(v)
end

local function pref_wins(a, b)
    local c = cmp(a.updated_at or 0, b.updated_at or 0)
    if c ~= 0 then return c > 0 end
    c = cmp(a.updated_seq or 0, b.updated_seq or 0)
    if c ~= 0 then return c > 0 end
    c = cmp(a.updated_by or '', b.updated_by or '')
    if c ~= 0 then return c > 0 end
    return value_key(a.value) > value_key(b.value)
end

local function merge_preferences(pa, pb)
    local out = {}
    for _, key in ipairs(PREF_KEYS) do
        local a, b = pa[key], pb[key]
        if type(a) == 'table' and type(b) == 'table' then
            local w = pref_wins(a, b) and a or b
            out[key] = { value = w.value, updated_at = w.updated_at or 0, updated_seq = w.updated_seq or 0, updated_by = w.updated_by or 'unknown' }
        elseif type(a) == 'table' then
            out[key] = { value = a.value, updated_at = a.updated_at or 0, updated_seq = a.updated_seq or 0, updated_by = a.updated_by or 'unknown' }
        elseif type(b) == 'table' then
            out[key] = { value = b.value, updated_at = b.updated_at or 0, updated_seq = b.updated_seq or 0, updated_by = b.updated_by or 'unknown' }
        end
    end
    return out
end

--- 合并两个 v5 状态。输入可为 nil（视为空状态）；不会修改任一输入。
function M.merge_states(a, b)
    a = a or {}
    b = b or {}
    local ha, hta = a.history_entries or {}, a.history_tombstones or {}
    local hb, htb = b.history_entries or {}, b.history_tombstones or {}
    local na, nta = a.bookmark_nodes or {}, a.bookmark_tombstones or {}
    local nb, ntb = b.bookmark_nodes or {}, b.bookmark_tombstones or {}
    local entries, htombs = merge_history(ha, hta, hb, htb)
    local nodes, btombs = merge_bookmarks(na, nta, nb, ntb)
    return {
        version = 5,
        preferences = merge_preferences(a.preferences or {}, b.preferences or {}),
        history_entries = entries,
        history_tombstones = htombs,
        bookmark_nodes = nodes,
        bookmark_tombstones = btombs,
    }
end

--- 供服务层生成墓碑用：返回新数组合并进现有墓碑。
function M.tombstone_for_history(id, now, by)
    return { id = id, deleted_at = now or 0, deleted_by = by or 'unknown' }
end

function M.tombstone_for_bookmark(id, now, by)
    return { id = id, deleted_at = now or 0, deleted_by = by or 'unknown' }
end

return M
