-- 纯视图模型：v5 数据快照 → 与 uosc 无关的 ViewNode 树（标题/hint/目标 id/子节点）。
-- 不修改输入；不出现 uosc 的 actions/callback/value 字段。

local H = require('domain.history')
local text = require('domain.text')
local paths = require('domain.paths')
local progress = require('domain.progress')

local M = {}

local function labels_of(options)
    return (options and options.labels) or {}
end

local function format_time_fn(options)
    return (options and options.format_time) or text.format_time
end

local function split_path_fn(options)
    return (options and options.split_path) or nil
end

local function make_history_leaf(entry, options, hint, peer_ids)
    local labels = labels_of(options)
    local title, icon
    if entry.url then
        title = entry.media_title or labels.unknown or 'Unknown'
        icon = '🔗'
    else
        if options and options.use_filename and options.split_path then
            local _, name = options.split_path(entry.path)
            title = name
        else
            title = entry.media_title or labels.unknown or 'Unknown'
        end
        icon = '🎬'
    end
    if hint == nil then
        hint = entry.datetime or ''
        if entry.status == 'playing' then
            local playing = labels.playing or 'Playing'
            hint = (hint ~= '' and (playing .. ' · ' .. hint) or playing)
        end
    end
    return {
        id = 'history:' .. tostring(entry.id),
        kind = 'history',
        icon = icon,
        title = title or '',
        hint = hint,
        status = entry.status,
        target = { kind = 'history', id = entry.id, peer_ids = peer_ids or { entry.id } },
    }
end

local function dedup_entries(entries, options)
    local sorted = H.sorted(entries or {})
    local raw = H.compute_dedup(sorted)
    local out = {}
    for _, it in ipairs(raw) do
        local peer_ids = {}
    for _, idx in ipairs(it.member_indexes) do peer_ids[#peer_ids + 1] = sorted[idx].id end
        local leaf = make_history_leaf(it.entry, options,
            progress.entry_hint(it.entry, labels_of(options), format_time_fn(options)), peer_ids)
        out[#out + 1] = { entry = it.entry, leaf = leaf, peer_ids = peer_ids }
    end
    return out, sorted
end

local function history_all_view(entries, options)
    local sorted = H.sorted(entries or {})
    local out = {}
    for _, e in ipairs(sorted) do
        if e.path and e.path ~= '' then
            out[#out + 1] = make_history_leaf(e, options, nil, { e.id })
        end
    end
    return out
end

local function history_recent_view(entries, options)
    local items = dedup_entries(entries, options)
    local out = {}
    for _, it in ipairs(items) do out[#out + 1] = it.leaf end
    return out
end

local function make_group(id, title, kind)
    return {
        id = id, kind = kind or 'history_folder', icon = '📁', title = title or '',
        target = { kind = 'history_folder', id = id, peer_ids = {}, children = {} },
        children = {},
    }
end

local function history_by_folder_view(entries, options)
    local items = dedup_entries(entries, options)
    local roots, root_by_key = {}, {}
    local flat = options and options.source_view_flat
    local split = split_path_fn(options)
    local labels = labels_of(options)
    local function add_local_leaf_to(root, it)
        -- flat 本地分组不显示 children；记录都在 target.peer_ids / latest_id
        root.target.peer_ids[#root.target.peer_ids + 1] = it.entry.id
        if not root.target.latest_id then root.target.latest_id = it.entry.id end
    end
    local function add_child(root, leaf)
        root.children[#root.children + 1] = leaf
    end
    for _, it in ipairs(items) do
        local e = it.entry
        local path = e.path
        if path and path ~= '' then
            if e.url then
                local host = paths.url_host(path) or path
                local key = 'u:' .. paths.norm_key(host)
                local root = root_by_key[key]
                if not root then
                    root = make_group('by_folder.' .. key, host, 'history_group')
                    root.icon = '🔗'
                    roots[#roots + 1] = root
                    root_by_key[key] = root
                end
                add_child(root, it.leaf)
            elseif not split then
                return nil, 'split_path required for local by_folder view'
            elseif flat then
                local upper_path, group_title = paths.get_folder_info(path, split)
                local key = 'd:' .. paths.norm_key(upper_path or path)
                local root = root_by_key[key]
                if not root then
                    root = make_group('by_folder.' .. key, group_title or '', 'history_folder')
                    roots[#roots + 1] = root
                    root_by_key[key] = root
                end
                add_local_leaf_to(root, it)
            else
                local dir = split(path)
                local parent = paths.dir_name(dir, split)
                local root, root_key
                if paths.is_season_name(parent) then
                    local grand_dir = split(dir:sub(1, -2))
                    local grand_name = paths.dir_name(grand_dir, split)
                    root_key = 'd:' .. paths.norm_key(grand_dir)
                    root = root_by_key[root_key]
                    if not root then
                        root = make_group('by_folder.' .. root_key, grand_name or parent)
                        roots[#roots + 1] = root
                        root_by_key[root_key] = root
                    end
                    local season_key = root_key .. '|' .. paths.norm_key(dir)
                    local season = root_by_key[season_key]
                    if not season then
                        season = make_group('by_folder.' .. season_key, parent)
                        season.is_season = true
                        root.children[#root.children + 1] = season
                        root_by_key[season_key] = season
                    end
                    season.children[#season.children + 1] = it.leaf
                    -- 分组节点的批量目标包含整组叶子（供收藏/删除整组使用）
                    root.target.peer_ids[#root.target.peer_ids + 1] = e.id
                    season.target.peer_ids[#season.target.peer_ids + 1] = e.id
                else
                    root_key = 'd:' .. paths.norm_key(dir)
                    root = root_by_key[root_key]
                    if not root then
                        root = make_group('by_folder.' .. root_key, parent or dir)
                        roots[#roots + 1] = root
                        root_by_key[root_key] = root
                    end
                    root.children[#root.children + 1] = it.leaf
                    root.target.peer_ids[#root.target.peer_ids + 1] = e.id
                end
            end
        end
    end
    return roots
end

--- 历史视图。view_spec: { filter='recent'|'all'|'by_folder', labels, use_filename, source_view_flat,
--- split_path, format_time }。返回 ViewNode 数组（by_folder 为可嵌套树）。
function M.history_view(entries, view_spec)
    local options = view_spec or {}
    local filter = options.filter or 'recent'
    if filter == 'all' then return history_all_view(entries, options) end
    if filter == 'by_folder' then return history_by_folder_view(entries, options) end
    return history_recent_view(entries, options)
end

--- 搜索：对去重后的历史条目做关键词匹配（仅标题），返回去重 ViewNode 列表。
function M.history_search(entries, query, options)
    options = options or {}
    local items = dedup_entries(entries, options)
    local out = {}
    for _, it in ipairs(items) do
        if text.keywords_match(query, it.leaf.title) then out[#out + 1] = it.leaf end
    end
    return out
end

--- 把 v5 扁平收藏节点重建为 ViewNode 树；孤儿节点归入根级“已恢复”分组（保留数据）。
function M.bookmarks_view(nodes, tombstones, options)
    options = options or {}
    local labels = options.labels or {}
    local dead = {}
    for _, t in ipairs(tombstones or {}) do dead[t.id] = true end
    local live, by_parent = {}, {}
    for _, n in ipairs(nodes or {}) do
        if not dead[n.id] then
            live[n.id] = n
            local pid = n.parent_id or ''
            by_parent[pid] = by_parent[pid] or {}
            by_parent[pid][#by_parent[pid] + 1] = n
        end
    end
    local function sort_sibs(list)
        table.sort(list, function(a, b)
            local sa, sb = a.sort_key or 0, b.sort_key or 0
            if sa ~= sb then return sa < sb end
            return tostring(a.id) < tostring(b.id)
        end)
    end
    local visited = {}
    local function make_node(n)
        if visited[n.id] then return nil end
        visited[n.id] = true
        local v = {
            id = 'bookmark:' .. n.id,
            kind = n.kind == 'folder' and 'bookmark_folder' or 'bookmark',
            title = n.title or labels.unknown or 'Unknown',
            icon = n.kind == 'folder' and '📁' or '🎬',
            quick_mark = n.quick_mark == true,
            target = { kind = n.kind == 'folder' and 'bookmark_folder' or 'bookmark', id = n.id },
        }
        if n.kind == 'folder' then
            v.children = {}
            local ch = by_parent[n.id] or {}
            sort_sibs(ch)
            for _, c in ipairs(ch) do
                local cv = make_node(c)
                if cv then v.children[#v.children + 1] = cv end
            end
        else
            v.path = n.path
            v.icon = '🎬'
        end
        return v
    end
    local roots = {}
    local top = by_parent[''] or {}
    sort_sibs(top)
    for _, n in ipairs(top) do
        local v = make_node(n)
        if v then roots[#roots + 1] = v end
    end
    -- 未访问到的节点 = 父节点缺失/已墓碑/环：作为孤儿归入根级“已恢复”分组
    local orphans = {}
    for _, n in ipairs(nodes or {}) do
        if live[n.id] and not visited[n.id] then
            local v = make_node(n)
            if v then orphans[#orphans + 1] = v end
        end
    end
    if #orphans > 0 then
        table.sort(orphans, function(a, b) return a.id < b.id end)
        roots[#roots + 1] = {
            id = 'bookmarks:recovered',
            kind = 'bookmark_folder',
            synthetic = true,
            title = labels.recovered or 'Recovered',
            icon = '📁',
            target = { kind = 'bookmark_folder', id = 'b_recovered', synthetic_recovered = true },
            children = orphans,
        }
    end
    return roots
end

--- 在 ViewNode 树中按 id 查找节点（递归）。
function M.find_node(nodes, id)
    for _, n in ipairs(nodes or {}) do
        if n.id == id then return n end
        if n.children then
            local f = M.find_node(n.children, id)
            if f then return f end
        end
    end
    return nil
end

return M
