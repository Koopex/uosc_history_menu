-- 纯收藏领域操作（基于 v5 扁平节点 nodes + tombstones；不依赖 mp/io/uosc）。
-- 节点：{ id, kind='folder'|'leaf', parent_id, sort_key, title, path?, quick_mark?, updated_at, updated_seq, updated_by }
-- 所有函数不修改输入数组/节点（返回新的 nodes / tombstones / 节点副本）。

local M = {}

local function copy_node(n)
    local r = {}
    for k, v in pairs(n) do r[k] = v end
    return r
end
M.copy_node = copy_node

local function copy_nodes(nodes)
    local r = {}
    for i, n in ipairs(nodes or {}) do r[i] = n end
    return r
end

local function stamp_into(node, ids, now)
    local s = ids:stamp(now or 0)
    node.updated_at = s.updated_at
    node.updated_seq = s.updated_seq
    node.updated_by = s.updated_by
end

local function find(nodes, id)
    for _, n in ipairs(nodes or {}) do
        if n.id == id then return n end
    end
    return nil
end
M.find = find

local function cmp_sibling(a, b)
    local sa, sb = a.sort_key or 0, b.sort_key or 0
    if sa ~= sb then return sa < sb end
    return tostring(a.id) < tostring(b.id)
end

--- 某父级下的直接子节点（已按 sort_key,id 排序；返回引用数组）。
function M.children(nodes, parent_id)
    local out = {}
    for _, n in ipairs(nodes or {}) do
        if (n.parent_id or nil) == (parent_id or nil) then out[#out + 1] = n end
    end
    table.sort(out, cmp_sibling)
    return out
end

local function replace_map(nodes, repl)
    local out = {}
    for i, n in ipairs(nodes) do out[i] = repl[n.id] or n end
    return out
end

local function renumber(nodes, parent_id, excluded_id, ids, now)
    local repl = {}
    local sibs = M.children(nodes, parent_id)
    local i = 0
    for _, s in ipairs(sibs) do
        if s.id ~= excluded_id then
            i = i + 1
            local c = copy_node(s)
            c.sort_key = i * 1000
            stamp_into(c, ids, now)
            repl[s.id] = c
        end
    end
    return replace_map(nodes, repl)
end

--- 计算把新节点插到 parent/position（在排除 excluded_id 后的兄弟中的 1-based 位置）时应得的 sort_key。
--- 间距不足时会对同层节点重排序号（并 stamp 它们），返回更新后的 nodes。
local function compute_key(nodes, parent_id, excluded_id, position, ids, now)
    local function sibs()
        local list = {}
        for _, n in ipairs(M.children(nodes, parent_id)) do
            if n.id ~= excluded_id then list[#list + 1] = n end
        end
        return list
    end
    local list = sibs()
    if position == nil then position = #list + 1
    elseif position < 1 then position = 1
    elseif position > #list + 1 then position = #list + 1 end
    local prev = list[position - 1]
    local nxt = list[position]
    if prev and nxt and ((nxt.sort_key or 0) - (prev.sort_key or 0)) < 1e-6 then
        nodes = renumber(nodes, parent_id, excluded_id, ids, now)
        list = sibs()
        prev = list[position - 1]
        nxt = list[position]
    end
    local key
    if not prev and not nxt then
        key = 1000
    elseif not prev then
        key = (nxt.sort_key or 0) - 1000
    elseif not nxt then
        key = (prev.sort_key or 0) + 1000
    else
        key = ((prev.sort_key or 0) + (nxt.sort_key or 0)) / 2
    end
    return nodes, key, position
end

local function validate_parent(nodes, parent_id)
    if parent_id == nil then return true end
    local p = find(nodes, parent_id)
    if not p or p.kind ~= 'folder' then return false end
    return true
end

function M.subtree_ids(nodes, root_id)
    local ids = {}
    local function walk(id)
        ids[#ids + 1] = id
        for _, child in ipairs(M.children(nodes, id)) do walk(child.id) end
    end
    if find(nodes, root_id) then walk(root_id) end
    return ids
end

function M.is_descendant(nodes, id, ancestor_id)
    local cur = find(nodes, id)
    local guard = 0
    while cur and guard < 1000 do
        if cur.id == ancestor_id then return true end
        cur = cur.parent_id and find(nodes, cur.parent_id) or nil
        guard = guard + 1
    end
    return false
end

function M.find_duplicate_path(nodes, parent_id, path, exclude_id)
    if not path then return nil end
    for _, n in ipairs(M.children(nodes, parent_id)) do
        if n.id ~= exclude_id and n.kind == 'leaf' and n.path == path then return n end
    end
    return nil
end

--- 新增节点（fresh id 若缺）到 parent 的 position（1-based，nil=末尾）；重复 path 返回 nil,'duplicate'。
function M.add_node(nodes, parent_id, node, position, ids, now)
    nodes = nodes or {}
    if not validate_parent(nodes, parent_id) then return nil, 'bad_parent' end
    if node.kind == 'leaf' and node.path ~= nil and M.find_duplicate_path(nodes, parent_id, node.path) then
        return nil, 'duplicate'
    end
    local rec = copy_node(node)
    if not rec.id or rec.id == '' then rec.id = ids:new_id('b') end
    if find(nodes, rec.id) then return nil, 'duplicate_id' end
    if rec.kind ~= 'folder' and rec.kind ~= 'leaf' then return nil, 'bad_kind' end
    if rec.kind == 'leaf' and (type(rec.path) ~= 'string' or rec.path == '') then return nil, 'bad_path' end
    local new_nodes, key = compute_key(nodes, parent_id, nil, position, ids, now)
    rec.parent_id = parent_id
    rec.sort_key = key
    stamp_into(rec, ids, now)
    new_nodes = copy_nodes(new_nodes)
    new_nodes[#new_nodes + 1] = rec
    return new_nodes, rec
end

function M.create_folder(nodes, parent_id, title, position, ids, now)
    return M.add_node(nodes, parent_id, { kind = 'folder', title = title or '' }, position, ids, now)
end

function M.add_leaf(nodes, parent_id, fields, position, ids, now)
    if type(fields) ~= 'table' or type(fields.path) ~= 'string' or fields.path == '' then return nil, 'bad_path' end
    local node = copy_node(fields)
    node.kind = 'leaf'
    node.items = nil
    node.quick_mark = nil
    return M.add_node(nodes, parent_id, node, position, ids, now)
end

function M.rename(nodes, id, title, ids, now)
    local n = find(nodes, id)
    if not n then return nodes, nil end
    local c = copy_node(n)
    c.title = title
    stamp_into(c, ids, now)
    return replace_map(nodes, { [id] = c }), c
end

--- 移动节点到新父级/位置；失败返回 nil, err（cycle/bad_parent/duplicate）。
function M.move(nodes, id, new_parent_id, position, ids, now)
    local n = find(nodes, id)
    if not n then return nil, 'missing' end
    if not validate_parent(nodes, new_parent_id) then return nil, 'bad_parent' end
    if new_parent_id ~= nil and M.is_descendant(nodes, new_parent_id, id) then return nil, 'cycle' end
    if n.kind == 'leaf' and M.find_duplicate_path(nodes, new_parent_id, n.path, id) then return nil, 'duplicate' end
    -- 先在“其余节点”中计算目标位置（同父时排除自己）
    local without = {}
    for _, x in ipairs(nodes) do if x.id ~= id then without[#without + 1] = x end end
    local new_nodes, key = compute_key(without, new_parent_id, nil, position, ids, now)
    local c = copy_node(n)
    c.parent_id = new_parent_id
    c.sort_key = key
    stamp_into(c, ids, now)
    new_nodes = copy_nodes(new_nodes)
    new_nodes[#new_nodes + 1] = c
    return new_nodes, c
end

--- 删除节点及其子树：写墓碑并移除节点。
function M.remove(nodes, tombstones, id, now, by)
    if not find(nodes, id) then return nodes, tombstones, {} end
    local ids = M.subtree_ids(nodes, id)
    local dead = {}
    for _, sid in ipairs(ids) do dead[sid] = true end
    local out_t = {}
    for _, t in ipairs(tombstones or {}) do out_t[#out_t + 1] = { id = t.id, deleted_at = t.deleted_at, deleted_by = t.deleted_by } end
    for _, sid in ipairs(ids) do
        out_t[#out_t + 1] = { id = sid, deleted_at = now or 0, deleted_by = by or 'unknown' }
    end
    local out_n = {}
    for _, n in ipairs(nodes) do if not dead[n.id] then out_n[#out_n + 1] = n end end
    return out_n, out_t, ids
end

function M.clear(nodes, tombstones, now, by)
    local out_t = {}
    for _, t in ipairs(tombstones or {}) do out_t[#out_t + 1] = { id = t.id, deleted_at = t.deleted_at, deleted_by = t.deleted_by } end
    for _, n in ipairs(nodes or {}) do
        out_t[#out_t + 1] = { id = n.id, deleted_at = now or 0, deleted_by = by or 'unknown' }
    end
    return {}, out_t
end

--- 复制子树到新父级/位置（新 id 子树）。失败返回 nil, err。
function M.copy_subtree(nodes, id, new_parent_id, position, ids, now)
    local src = find(nodes, id)
    if not src then return nil, 'missing' end
    if not validate_parent(nodes, new_parent_id) then return nil, 'bad_parent' end
    if new_parent_id ~= nil and M.is_descendant(nodes, new_parent_id, id) then return nil, 'cycle' end
    if src.kind == 'leaf' and M.find_duplicate_path(nodes, new_parent_id, src.path) then return nil, 'duplicate' end
    local clones = {}
    local function clone(old)
        local c = copy_node(old)
        c.id = ids:new_id('b')
        stamp_into(c, ids, now)
        clones[#clones + 1] = c
        if old.kind == 'folder' then
            for _, child in ipairs(M.children(nodes, old.id)) do
                local cc = clone(child)
                cc.parent_id = c.id
            end
        end
        return c
    end
    local root_clone = clone(src)
    local new_nodes, key = compute_key(nodes, new_parent_id, nil, position, ids, now)
    root_clone.parent_id = new_parent_id
    root_clone.sort_key = key
    stamp_into(root_clone, ids, now)
    new_nodes = copy_nodes(new_nodes)
    for _, c in ipairs(clones) do new_nodes[#new_nodes + 1] = c end
    return new_nodes, root_clone
end

--- 收集组内叶子：mode='subtree' 递归全部；其它只取直接叶子。按兄弟顺序深度优先。
function M.collect_leaves(nodes, folder_id, mode)
    local out = {}
    local function walk(id)
        for _, child in ipairs(M.children(nodes, id)) do
            if child.kind == 'folder' then
                if mode == 'subtree' then walk(child.id) end
            else
                out[#out + 1] = child
            end
        end
    end
    walk(folder_id)
    return out
end

--- 等价于旧 flatten_around(id, mode) 的纯版本：父容器 parent_id 下按显示顺序展平叶子并定位被点项。
function M.flatten_around(nodes, parent_id, clicked_id, mode)
    local leaves = {}
    local function walk(id)
        for _, child in ipairs(M.children(nodes, id)) do
            if child.kind == 'folder' then
                if mode == 'subtree' then walk(child.id) end
            else
                leaves[#leaves + 1] = child
            end
        end
    end
    walk(parent_id)
    local clicked_pos = 0
    for i, n in ipairs(leaves) do if n.id == clicked_id then clicked_pos = i; break end end
    return { leaves = leaves, clicked = clicked_pos }
end

function M.find_quick_folder(nodes)
    for _, n in ipairs(nodes or {}) do
        if n.kind == 'folder' and n.quick_mark == true then return n end
    end
    return nil
end

--- 找/建/升级快速收藏分组（根级；升级同名分组时写 quick_mark）。返回 nodes, folder_id, change（existing/upgraded/created）。
function M.ensure_quick_folder(nodes, folder_title, ids, now)
    local q = M.find_quick_folder(nodes)
    if q then return nodes, q.id, 'existing' end
    for _, n in ipairs(M.children(nodes, nil)) do
        if n.kind == 'folder' and n.title == folder_title and not n.quick_mark then
            local c = copy_node(n)
            c.quick_mark = true
            stamp_into(c, ids, now)
            return replace_map(nodes, { [n.id] = c }), n.id, 'upgraded'
        end
    end
    local new_nodes, rec = M.create_folder(nodes, nil, folder_title or '快速收藏', 1, ids, now)
    if not new_nodes then return nodes, nil, 'error' end
    rec.quick_mark = true
    stamp_into(rec, ids, now)
    return new_nodes, rec.id, 'created'
end

--- 快速收藏一个叶子（重复 path 返回 nil 项）；返回 nodes, folder_id, leaf_id, status。
function M.add_to_quick_folder(nodes, fields, folder_title, ids, now)
    local new_nodes, folder_id, change = M.ensure_quick_folder(nodes, folder_title, ids, now)
    if not folder_id then return nodes, nil, nil, 'error' end
    if M.find_duplicate_path(new_nodes, folder_id, fields.path) then
        return new_nodes, folder_id, nil, 'duplicate'
    end
    local nodes2, rec = M.add_leaf(new_nodes, folder_id, fields, nil, ids, now)
    if not nodes2 then return nodes, folder_id, nil, 'error' end
    return nodes2, folder_id, rec.id, (change == 'created') and 'created' or 'added'
end

--- 导出为嵌套交换节点（剪贴板/复用 JSON，不带 id/合并元数据）。
function M.export_node(nodes, id)
    local n = find(nodes, id)
    if not n then return nil end
    if n.kind == 'leaf' then
        return { title = n.title or '', path = n.path or '' }
    end
    local items = {}
    for _, child in ipairs(M.children(nodes, id)) do
        items[#items + 1] = M.export_node(nodes, child.id)
    end
    local out = { title = n.title or '', items = items }
    if n.quick_mark then out.quick_mark = true end
    return out
end

function M.export_nodes(nodes, source_ids)
    local out = {}
    for _, id in ipairs(source_ids or {}) do
        local e = M.export_node(nodes, id)
        if e then out[#out + 1] = e end
    end
    return out
end

--- 批量导入嵌套交换节点；在 working 副本上完成全部插入，只返回一次新数组。
--- 返回 new_nodes, { inserted, skipped, reasons, last_id, ids }；重复 path 跳过。
function M.import_nodes(nodes, parent_id, export_nodes, position, ids, now)
    local working = copy_nodes(nodes)
    local result = { inserted = 0, skipped = 0, reasons = {}, last_id = nil, ids = {} }
    local function note(reason)
        result.skipped = result.skipped + 1
        result.reasons[reason] = (result.reasons[reason] or 0) + 1
    end
    local top_inserted = 0
    local function add_one(parent, node, pos)
        if type(node) ~= 'table' then note('bad_node'); return end
        if type(node.title) ~= 'string' or node.title == '' then note('bad_title'); return end
        if type(node.items) == 'table' then
            local with_folder, folder_rec = M.create_folder(working, parent, node.title, pos, ids, now)
            if not with_folder then note('bad_parent'); return end
            working = with_folder
            result.inserted = result.inserted + 1
            result.ids[#result.ids + 1] = folder_rec.id
            result.last_id = folder_rec.id
            for _, child in ipairs(node.items) do add_one(folder_rec.id, child, nil) end
            return
        end
        if type(node.path) ~= 'string' or node.path == '' then note('bad_path'); return end
        if M.find_duplicate_path(working, parent, node.path) then note('duplicate'); return end
        local with_leaf, rec = M.add_leaf(working, parent, { title = node.title, path = node.path }, pos, ids, now)
        if not with_leaf then note('insert_failed'); return end
        working = with_leaf
        result.inserted = result.inserted + 1
        result.ids[#result.ids + 1] = rec.id
        result.last_id = rec.id
    end
    local base = position or (#M.children(working, parent_id) + 1)
    for _, node in ipairs(export_nodes or {}) do
        add_one(parent_id, node, base + top_inserted)
        top_inserted = top_inserted + 1
    end
    return working, result
end

return M
