-- v5 数据格式（合并就绪）的纯编解码、校验与 v1–v4 → v5 迁移。
-- 本模块不访问文件/系统时间（时间与 id 由调用方注入 ctx），可直接在 mpv 之外单测。

local json = require('lib.json')

local M = {}

M.CURRENT_VERSION = 5

local PREF_KEYS = { 'log', 'filter', 'quick_mark' }

local function copy(t)
    if type(t) ~= 'table' then return t end
    local r = {}
    for k, v in pairs(t) do r[k] = copy(v) end
    return r
end

local function is_nonempty_string(v)
    return type(v) == 'string' and v ~= ''
end

local function num(v, default)
    if type(v) == 'number' and v == v and v ~= math.huge and v ~= -math.huge then return v end
    return default
end

local function int(v, default)
    return math.floor(num(v, default))
end

local function bool(v)
    return v == true
end

local function warn(warnings, msg)
    if warnings then warnings[#warnings + 1] = msg end
end

local function meta_of(src, migrated)
    if migrated then
        return { updated_at = 0, updated_seq = 0, updated_by = 'migration' }
    end
    return {
        updated_at = num(src and src.updated_at, 0),
        updated_seq = num(src and src.updated_seq, 0),
        updated_by = type(src and src.updated_by) == 'string' and src.updated_by or 'unknown',
    }
end

local function parse_duration(str)
    if type(str) ~= 'string' then return nil end
    local h, m, s = str:match('(%d+):(%d+):(%d+)')
    if h then return tonumber(h) * 3600 + tonumber(m) * 60 + tonumber(s) end
    local mm, ss = str:match('(%d+):(%d+)')
    if mm then return tonumber(mm) * 60 + tonumber(ss) end
    return nil
end

--- 兼容旧版的 entry 字段清理（v2 以前用 progress 字符串、upper_path 等字段）。
local function clean_legacy_entry_fields(entry)
    local e = copy(entry)
    e.upper_path = nil
    e.folder = nil
    e.pos_in_folder = nil
    if e.duration == nil and type(e.progress) == 'string' then
        local total = e.progress:match('/([^/]+)%s*$') or e.progress
        local dur = parse_duration(total)
        if dur then e.duration = dur else e.live = true end
    end
    e.progress = nil
    return e
end

local function normalize_history_entry(src, ctx, migrated, fallback_created_at, warnings, index)
    if type(src) ~= 'table' then
        warn(warnings, 'history entry #' .. tostring(index) .. ' is not a table; skipped')
        return nil
    end
    local e = migrated and clean_legacy_entry_fields(src) or src
    if not is_nonempty_string(e.path) then
        warn(warnings, 'history entry #' .. tostring(index) .. ' has no path; skipped')
        return nil
    end
    local id = e.id
    if not is_nonempty_string(id) then
        if not (ctx and ctx.ids) then
            warn(warnings, 'history entry #' .. tostring(index) .. ' has no id and no id generator; skipped')
            return nil
        end
        id = ctx.ids:new_id('h')
    end
    local created_at = num(e.created_at, fallback_created_at or 0)
    local status = (e.status == 'playing') and 'playing' or 'ended'
    local meta = meta_of(e, migrated)
    local rec = {
        id = id,
        path = e.path,
        media_title = type(e.media_title) == 'string' and e.media_title or '',
        datetime = type(e.datetime) == 'string' and e.datetime or '',
        created_at = created_at,
        status = status,
        pos = math.max(0, int(e.pos, 0)),
        duration = math.max(0, int(e.duration, 0)),
        url = bool(e.url),
        live = bool(e.live),
        updated_at = meta.updated_at,
        updated_seq = meta.updated_seq,
        updated_by = meta.updated_by,
    }
    if status == 'ended' then
        rec.ended_at = num(e.ended_at, created_at)
    elseif e.ended_at ~= nil then
        rec.ended_at = num(e.ended_at, nil)
    end
    if is_nonempty_string(e.audio_path) then rec.audio_path = e.audio_path end
    if is_nonempty_string(e.referer) then rec.referer = e.referer end
    return rec
end

local function normalize_history_tombstone(src, warnings, index)
    if type(src) ~= 'table' or not is_nonempty_string(src.id) then
        warn(warnings, 'history tombstone #' .. tostring(index) .. ' invalid; skipped')
        return nil
    end
    return {
        id = src.id,
        deleted_at = num(src.deleted_at, 0),
        deleted_by = type(src.deleted_by) == 'string' and src.deleted_by or 'unknown',
    }
end

local function normalize_bookmark_node(src, ctx, migrated, warnings, index, fallback_sort, parent_id)
    if type(src) ~= 'table' then
        warn(warnings, 'bookmark node #' .. tostring(index) .. ' is not a table; skipped')
        return nil
    end
    local id = src.id
    if not is_nonempty_string(id) then
        if not (ctx and ctx.ids) then
            warn(warnings, 'bookmark node #' .. tostring(index) .. ' has no id and no id generator; skipped')
            return nil
        end
        id = ctx.ids:new_id('b')
    end
    local kind = src.kind
    if kind ~= 'leaf' and kind ~= 'folder' then
        kind = type(src.items) == 'table' and 'folder' or 'leaf'
    end
    local meta = meta_of(src, migrated)
    local node = {
        id = id,
        kind = kind,
        parent_id = parent_id or src.parent_id,
        sort_key = num(src.sort_key, fallback_sort or 0),
        title = type(src.title) == 'string' and src.title or '',
        updated_at = meta.updated_at,
        updated_seq = meta.updated_seq,
        updated_by = meta.updated_by,
    }
    -- JSON null 解码为 lib.json 的 null 哨兵 table；parent_id 只接受非空字符串。
    if type(node.parent_id) ~= 'string' or node.parent_id == '' then node.parent_id = nil end
    if kind == 'leaf' then
        local path = src.path
        if path == nil then path = src.value end -- v3 以前收藏叶子键名是 value
        if not is_nonempty_string(path) then
            warn(warnings, 'bookmark leaf #' .. tostring(index) .. ' has no path; skipped')
            return nil
        end
        node.path = path
    else
        if src.quick_mark == true then node.quick_mark = true end
        node.items = nil
        node.path = nil
        node.value = nil
    end
    return node
end

local function normalize_bookmark_tombstone(src, warnings, index)
    if type(src) ~= 'table' or not is_nonempty_string(src.id) then
        warn(warnings, 'bookmark tombstone #' .. tostring(index) .. ' invalid; skipped')
        return nil
    end
    return {
        id = src.id,
        deleted_at = num(src.deleted_at, 0),
        deleted_by = type(src.deleted_by) == 'string' and src.deleted_by or 'unknown',
    }
end

local function sort_history(entries)
    table.sort(entries, function(a, b)
        if a.created_at ~= b.created_at then return a.created_at > b.created_at end
        return a.id > b.id
    end)
end

local function sort_by_id(list)
    table.sort(list, function(a, b) return a.id < b.id end)
end

local function sort_preferences(prefs)
    local out = {}
    for _, key in ipairs(PREF_KEYS) do
        local reg = prefs[key]
        if type(reg) == 'table' then
            out[key] = {
                value = reg.value,
                updated_at = num(reg.updated_at, 0),
                updated_seq = num(reg.updated_seq, 0),
                updated_by = type(reg.updated_by) == 'string' and reg.updated_by or 'unknown',
            }
        end
    end
    return out
end

local function normalize_preferences(raw, warnings)
    local out = {}
    if type(raw) ~= 'table' then return out end
    for _, key in ipairs(PREF_KEYS) do
        local cur = raw[key]
        if cur ~= nil then
            local reg
            if type(cur) == 'table' and cur.value ~= nil then
                reg = {
                    value = cur.value,
                    updated_at = num(cur.updated_at, 0),
                    updated_seq = num(cur.updated_seq, 0),
                    updated_by = type(cur.updated_by) == 'string' and cur.updated_by or 'unknown',
                }
            else
                -- 容忍把 preferences 写成普通键值对
                reg = { value = cur, updated_at = 0, updated_seq = 0, updated_by = 'unknown' }
            end
            local ok = true
            if (key == 'log' or key == 'quick_mark') and type(reg.value) ~= 'boolean' then ok = false end
            if key == 'filter' and type(reg.value) ~= 'string' then ok = false end
            if ok and reg.value ~= nil then
                out[key] = reg
            else
                warn(warnings, 'preference ' .. key .. ' has invalid value; ignored')
            end
        end
    end
    return out
end

--- 空状态（不含默认 preferences；默认值由 config 决定）。
function M.empty_state()
    return {
        version = M.CURRENT_VERSION,
        preferences = {},
        history_entries = {},
        history_tombstones = {},
        bookmark_nodes = {},
        bookmark_tombstones = {},
    }
end

--- 规范化一个内存 v5 state（不改变输入，返回新表与 warnings）。
function M.normalize_state(src, ctx)
    ctx = ctx or {}
    local warnings = {}
    local state = M.empty_state()
    if type(src) ~= 'table' then
        return state, { 'state is not a table' }
    end
    state.preferences = normalize_preferences(src.preferences, warnings)
    local entries, seen_ids = {}, {}
    for i, e in ipairs(type(src.history_entries) == 'table' and src.history_entries or {}) do
        local rec = normalize_history_entry(e, ctx, false, nil, warnings, i)
        if rec then
            if seen_ids[rec.id] then
                warn(warnings, 'duplicate history id ' .. rec.id .. '; skipped one occurrence')
            else
                seen_ids[rec.id] = true
                entries[#entries + 1] = rec
            end
        end
    end
    sort_history(entries)
    state.history_entries = entries
    local ht = {}
    for i, t in ipairs(type(src.history_tombstones) == 'table' and src.history_tombstones or {}) do
        local tomb = normalize_history_tombstone(t, warnings, i)
        if tomb then ht[#ht + 1] = tomb end
    end
    sort_by_id(ht)
    state.history_tombstones = ht
    do
        local dead = {}
        for _, t in ipairs(ht) do dead[t.id] = true end
        local alive = {}
        for _, e in ipairs(entries) do
            if not dead[e.id] then alive[#alive + 1] = e end
        end
        state.history_entries = alive
    end
    local nodes, node_ids = {}, {}
    for i, n in ipairs(type(src.bookmark_nodes) == 'table' and src.bookmark_nodes or {}) do
        local node = normalize_bookmark_node(n, ctx, false, warnings, i)
        if node then
            if node_ids[node.id] then
                warn(warnings, 'duplicate bookmark id ' .. node.id .. '; skipped one occurrence')
            else
                node_ids[node.id] = true
                nodes[#nodes + 1] = node
            end
        end
    end
    sort_by_id(nodes)
    state.bookmark_nodes = nodes
    local bt = {}
    for i, t in ipairs(type(src.bookmark_tombstones) == 'table' and src.bookmark_tombstones or {}) do
        local tomb = normalize_bookmark_tombstone(t, warnings, i)
        if tomb then bt[#bt + 1] = tomb end
    end
    sort_by_id(bt)
    state.bookmark_tombstones = bt
    do
        local dead = {}
        for _, t in ipairs(bt) do dead[t.id] = true end
        local alive = {}
        for _, n in ipairs(nodes) do
            if not dead[n.id] then alive[#alive + 1] = n end
        end
        state.bookmark_nodes = alive
    end
    return state, warnings
end

--- 把旧版嵌套书签树展平为 v5 节点（newest metadata = migration）。
function M.legacy_bookmarks_to_nodes(list, ctx, warnings)
    local nodes = {}
    local legacy_counter = 0
    local function walk(items, parent_id)
        if type(items) ~= 'table' then return end
        for i, raw in ipairs(items) do
            if type(raw) == 'table' then
                local is_folder = type(raw.items) == 'table'
                local src = raw
                if not is_nonempty_string(src.id) then
                    legacy_counter = legacy_counter + 1
                    src = copy(raw)
                    src.id = string.format('b_legacy_%09d', legacy_counter)
                end
                local node = normalize_bookmark_node(src, ctx, true, warnings or {}, i,
                    (i - 1) * 1000, parent_id)
                if node then
                    nodes[#nodes + 1] = node
                    if is_folder and node.kind == 'folder' then
                        walk(raw.items, node.id)
                    end
                end
            else
                warn(warnings, 'legacy bookmark #' .. tostring(i) .. ' is not a table; skipped')
            end
        end
    end
    walk(list, nil)
    sort_by_id(nodes)
    return nodes
end

--- 把 v4/v3/v2/v1 的整份 JSON 迁移到 v5。
function M.migrate_legacy(raw, ctx, warnings)
    warnings = warnings or {}
    ctx = ctx or {}
    local state = M.empty_state()
    local options = type(raw.options) == 'table' and raw.options or {}
    for _, key in ipairs(PREF_KEYS) do
        if options[key] ~= nil then
            local value = options[key]
            local ok = true
            if (key == 'log' or key == 'quick_mark') and type(value) ~= 'boolean' then ok = false end
            if key == 'filter' and type(value) ~= 'string' then ok = false end
            if ok then
                state.preferences[key] = { value = value, updated_at = 0, updated_seq = 0, updated_by = 'migration' }
            end
        end
    end
    local legacy_entries = raw.history_entries
    if legacy_entries == nil then legacy_entries = raw.entries end
    legacy_entries = type(legacy_entries) == 'table' and legacy_entries or {}
    local base = ctx.now and ctx.now() or 0
    local idx = 0
    for i, e in ipairs(legacy_entries) do
        local created_at = base - idx
        idx = idx + 1
        local src = e
        if type(src) == 'table' and not is_nonempty_string(src.id) then
            src = copy(src)
            src.id = string.format('h_legacy_%09d', idx)
        end
        local rec = normalize_history_entry(src, ctx, true, created_at, warnings, i)
        if rec then state.history_entries[#state.history_entries + 1] = rec end
    end
    sort_history(state.history_entries)

    local legacy_bookmarks = raw.bookmark_entries
    if legacy_bookmarks == nil then legacy_bookmarks = raw.bookmarks end
    if type(legacy_bookmarks) == 'table' then
        state.bookmark_nodes = M.legacy_bookmarks_to_nodes(legacy_bookmarks, ctx, warnings)
    end
    return state
end

--- 解码整份数据文件。成功: state, warnings；失败: nil, err。
--- err 以 "version_too_new" 开头时表示文件版本高于本插件支持（只读告警）。
function M.decode(text, ctx)
    ctx = ctx or {}
    local raw, perr = json.decode(text)
    if raw == nil then return nil, 'parse_error: ' .. tostring(perr) end
    if type(raw) ~= 'table' then return nil, 'shape_error: root is not an object' end
    local version = tonumber(raw.version) or 1
    if version > M.CURRENT_VERSION then
        return nil, 'version_too_new: ' .. tostring(version)
    end
    local warnings = {}
    local state
    if version < M.CURRENT_VERSION then
        state = M.migrate_legacy(raw, ctx, warnings)
        state._migrated_from = version
    else
        state, warnings = M.normalize_state(raw, ctx)
    end
    return state, warnings
end

--- 独立的旧收藏文件（顶层数组）或 v5 收藏对象解码。
--- 成功: { bookmark_nodes = ..., bookmark_tombstones = ... }, warnings；失败: nil, err。
function M.decode_bookmarks_file(text, ctx)
    ctx = ctx or {}
    local raw, perr = json.decode(text)
    if raw == nil then return nil, 'parse_error: ' .. tostring(perr) end
    local warnings = {}
    if type(raw) ~= 'table' then return nil, 'shape_error: root is not a table' end
    if raw[1] ~= nil then
        -- 旧格式：顶层嵌套数组
        local nodes = M.legacy_bookmarks_to_nodes(raw, ctx, warnings)
        return { bookmark_nodes = nodes, bookmark_tombstones = {}, _migrated_from = 1 }, warnings
    end
    local version = tonumber(raw.version)
    if version and version > M.CURRENT_VERSION then
        return nil, 'version_too_new: ' .. tostring(version)
    end
    if version and version < M.CURRENT_VERSION then
        local nodes = type(raw.bookmark_entries) == 'table'
            and M.legacy_bookmarks_to_nodes(raw.bookmark_entries, ctx, warnings) or {}
        return { bookmark_nodes = nodes, bookmark_tombstones = {}, _migrated_from = version }, warnings
    end
    local nodes, bt = {}, {}
    for i, n in ipairs(type(raw.bookmark_nodes) == 'table' and raw.bookmark_nodes or {}) do
        local node = normalize_bookmark_node(n, ctx, false, warnings, i)
        if node then nodes[#nodes + 1] = node end
    end
    for i, t in ipairs(type(raw.bookmark_tombstones) == 'table' and raw.bookmark_tombstones or {}) do
        local tomb = normalize_bookmark_tombstone(t, warnings, i)
        if tomb then bt[#bt + 1] = tomb end
    end
    sort_by_id(nodes); sort_by_id(bt)
    return { bookmark_nodes = nodes, bookmark_tombstones = bt }, warnings
end

local function serialize_entry(e)
    local out = {
        id = e.id, path = e.path, media_title = e.media_title, datetime = e.datetime,
        created_at = e.created_at, status = e.status, pos = e.pos, duration = e.duration,
        url = e.url, live = e.live,
        updated_at = e.updated_at, updated_seq = e.updated_seq, updated_by = e.updated_by,
    }
    if e.ended_at ~= nil then out.ended_at = e.ended_at end
    if is_nonempty_string(e.audio_path) then out.audio_path = e.audio_path end
    if is_nonempty_string(e.referer) then out.referer = e.referer end
    return out
end

local function serialize_node(n)
    local out = {
        id = n.id, kind = n.kind, parent_id = n.parent_id, sort_key = n.sort_key,
        title = n.title,
        updated_at = n.updated_at, updated_seq = n.updated_seq, updated_by = n.updated_by,
    }
    if n.kind == 'leaf' then
        out.path = n.path
    elseif n.quick_mark == true then
        out.quick_mark = true
    end
    return out
end

local function canonical_state(state)
    local out = {
        version = M.CURRENT_VERSION,
        preferences = sort_preferences(state.preferences or {}),
        history_entries = {},
        history_tombstones = {},
        bookmark_nodes = {},
        bookmark_tombstones = {},
    }
    for _, e in ipairs(state.history_entries or {}) do out.history_entries[#out.history_entries + 1] = serialize_entry(e) end
    sort_history(out.history_entries)
    for _, t in ipairs(state.history_tombstones or {}) do
        out.history_tombstones[#out.history_tombstones + 1] = { id = t.id, deleted_at = t.deleted_at, deleted_by = t.deleted_by }
    end
    sort_by_id(out.history_tombstones)
    for _, n in ipairs(state.bookmark_nodes or {}) do out.bookmark_nodes[#out.bookmark_nodes + 1] = serialize_node(n) end
    sort_by_id(out.bookmark_nodes)
    for _, t in ipairs(state.bookmark_tombstones or {}) do
        out.bookmark_tombstones[#out.bookmark_tombstones + 1] = { id = t.id, deleted_at = t.deleted_at, deleted_by = t.deleted_by }
    end
    sort_by_id(out.bookmark_tombstones)
    return out
end

function M.encode(state)
    return json.encode(canonical_state(state))
end

--- 独立收藏文件（带 version 的 v5 对象）。
function M.encode_bookmarks_file(nodes, tombstones)
    local out = { version = M.CURRENT_VERSION, bookmark_nodes = {}, bookmark_tombstones = {} }
    for _, n in ipairs(nodes or {}) do out.bookmark_nodes[#out.bookmark_nodes + 1] = serialize_node(n) end
    sort_by_id(out.bookmark_nodes)
    for _, t in ipairs(tombstones or {}) do
        out.bookmark_tombstones[#out.bookmark_tombstones + 1] = { id = t.id, deleted_at = t.deleted_at, deleted_by = t.deleted_by }
    end
    sort_by_id(out.bookmark_tombstones)
    return json.encode(out)
end

--- 把 v5 扁平节点重建为嵌套树（供旧的 bookmarks 菜单模块过渡使用）。
--- 返回 roots（节点带 sort_key/元数据与 folder.items），以及没有找到父节点的孤儿 id 列表。
function M.nodes_to_tree(nodes, tombstones)
    local dead = {}
    for _, t in ipairs(tombstones or {}) do dead[t.id] = true end
    local live, by_parent = {}, {}
    for _, n in ipairs(nodes or {}) do
        if not dead[n.id] then
            local copy_n = {
                id = n.id, sort_key = n.sort_key, title = n.title,
                updated_at = n.updated_at, updated_seq = n.updated_seq, updated_by = n.updated_by,
            }
            if n.kind == 'folder' then
                copy_n.items = {}
                if n.quick_mark == true then copy_n.quick_mark = true end
            else
                copy_n.path = n.path
            end
            live[n.id] = copy_n
            local pid = n.parent_id or ''
            by_parent[pid] = by_parent[pid] or {}
            by_parent[pid][#by_parent[pid] + 1] = copy_n
        end
    end
    local function sort_siblings(list)
        table.sort(list, function(a, b)
            if a.sort_key ~= b.sort_key then return a.sort_key < b.sort_key end
            return a.id < b.id
        end)
    end
    local orphans = {}
    for pid, list in pairs(by_parent) do
        sort_siblings(list)
        if pid ~= '' then
            local parent = live[pid]
            if parent and parent.items then
                parent.items = list
            else
                -- 父节点不存在/已删除：先记录，循环结束后统一放到根级
                for _, node in ipairs(list) do orphans[#orphans + 1] = node end
            end
        end
    end
    local roots = by_parent[''] or {}
    sort_siblings(roots)
    return roots, orphans
end

return M
