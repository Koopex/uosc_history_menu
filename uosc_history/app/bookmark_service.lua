-- 收藏应用服务：封装 domain.bookmarks/domain.view，把变更提交给 app.data。
-- 所有 UI/历史来源的写操作都应走这里，稳定 id 而非显示下标。

local B = require('domain.bookmarks')
local V = require('domain.view')

local M = {}

local Service = {}
Service.__index = Service

--- opts: data, ids, now
function M.new(opts)
    opts = opts or {}
    local self = setmetatable({}, Service)
    self.data = assert(opts.data, 'data required')
    self.ids = assert(opts.ids, 'ids required')
    self.now = opts.now or os.time
    self.clipboard = nil   -- { op_id, mode, nodes=<nested export>, source_ids={...} }
    return self
end

function Service:_state()
    return self.data.state
end

function Service:nodes()
    return self:_state().bookmark_nodes or {}
end

function Service:tombstones()
    return self:_state().bookmark_tombstones or {}
end

function Service:find(id)
    return B.find(self:nodes(), id)
end

function Service:children(parent_id)
    return B.children(self:nodes(), parent_id)
end

function Service:subtree_ids(id)
    return B.subtree_ids(self:nodes(), id)
end

function Service:is_descendant(id, ancestor_id)
    return B.is_descendant(self:nodes(), id, ancestor_id)
end

function Service:find_duplicate_path(parent_id, path, exclude_id)
    return B.find_duplicate_path(self:nodes(), parent_id, path, exclude_id)
end

function Service:_commit(nodes, tombstones)
    self.data:update_bookmarks(nodes, tombstones or self:tombstones())
end

function Service:add_node(parent_id, node, position)
    local nodes, rec_or_err = B.add_node(self:nodes(), parent_id, node, position, self.ids, self.now())
    if not nodes then return nil, rec_or_err end
    self:_commit(nodes)
    return rec_or_err
end

function Service:add_leaf(parent_id, fields, position)
    local nodes, rec_or_err = B.add_leaf(self:nodes(), parent_id, fields, position, self.ids, self.now())
    if not nodes then return nil, rec_or_err end
    self:_commit(nodes)
    return rec_or_err
end

function Service:create_folder(parent_id, title, position)
    local nodes, rec_or_err = B.create_folder(self:nodes(), parent_id, title, position, self.ids, self.now())
    if not nodes then return nil, rec_or_err end
    self:_commit(nodes)
    return rec_or_err
end

function Service:rename(id, title)
    local nodes, rec = B.rename(self:nodes(), id, title, self.ids, self.now())
    if not rec then return nil end
    self:_commit(nodes)
    return rec
end

function Service:move(id, new_parent_id, position)
    local nodes, rec_or_err = B.move(self:nodes(), id, new_parent_id, position, self.ids, self.now())
    if not nodes then return nil, rec_or_err end
    self:_commit(nodes)
    return rec_or_err
end

function Service:remove(id)
    local nodes, tombstones, removed_ids = B.remove(self:nodes(), self:tombstones(), id, self.now(), self.ids.instance_id)
    if #removed_ids == 0 then return false end
    self:_commit(nodes, tombstones)
    return true
end

function Service:clear()
    if #self:nodes() == 0 then return false end
    local nodes, tombstones = B.clear(self:nodes(), self:tombstones(), self.now(), self.ids.instance_id)
    self:_commit(nodes, tombstones)
    return true
end

function Service:copy_subtree(id, new_parent_id, position)
    local nodes, rec_or_err = B.copy_subtree(self:nodes(), id, new_parent_id, position, self.ids, self.now())
    if not nodes then return nil, rec_or_err end
    self:_commit(nodes)
    return rec_or_err
end

function Service:collect_leaves(folder_id, mode)
    return B.collect_leaves(self:nodes(), folder_id, mode)
end

function Service:flatten_around(parent_id, clicked_id, mode)
    return B.flatten_around(self:nodes(), parent_id, clicked_id, mode)
end

function Service:find_quick_folder()
    return B.find_quick_folder(self:nodes())
end

function Service:ensure_quick_folder(folder_title)
    local nodes, folder_id, change = B.ensure_quick_folder(self:nodes(), folder_title, self.ids, self.now())
    if change ~= 'existing' then self:_commit(nodes) end
    return folder_id, change
end

function Service:add_to_quick_folder(fields, folder_title)
    local nodes, folder_id, leaf_id, status = B.add_to_quick_folder(self:nodes(), fields, folder_title, self.ids, self.now())
    if status == 'added' or status == 'created' then self:_commit(nodes) end
    if status == 'duplicate' and nodes ~= self:nodes() then self:_commit(nodes) end -- ensure_quick_folder 升级同名分组也要保存
    return folder_id, leaf_id, status
end

function Service:get_view(options)
    return V.bookmarks_view(self:nodes(), self:tombstones(), options or {})
end

function Service:new_clip_id()
    return self.ids:new_id('clip')
end

function Service:export_nodes(source_ids)
    return B.export_nodes(self:nodes(), source_ids or {})
end

function Service:get_clipboard()
    return self.clipboard
end

function Service:clear_clipboard()
    self.clipboard = nil
end

--- 复制/剪切：给节点做嵌套快照并生成 op_id（内存态；系统剪贴板文本由 UI/codec 写）。
function Service:set_clipboard(mode, source_ids)
    local nodes_export = B.export_nodes(self:nodes(), source_ids or {})
    if #nodes_export == 0 then return nil end
    self.clipboard = {
        op_id = self:new_clip_id(),
        mode = (mode == 'cut') and 'cut' or 'copy',
        nodes = nodes_export,
        source_ids = source_ids or {},
    }
    return self.clipboard
end

--- 批量导入嵌套节点，只提交一次（Data revision / mark_dirty 一次）。
function Service:import_nodes(parent_id, export_nodes, position)
    if not B.find(self:nodes(), parent_id) and parent_id ~= nil then
        return { inserted = 0, skipped = #(export_nodes or {}), reasons = { bad_parent = 1 }, last_id = nil, ids = {} }
    end
    local nodes, result = B.import_nodes(self:nodes(), parent_id, export_nodes, position, self.ids, self.now())
    if result.inserted > 0 then self:_commit(nodes) end
    return result
end

--- 粘贴入口：parsed 为 infra.clipboard_codec.import_text 的结构。
--- op_id 等于当前内存剪贴板且双方都是 cut → 按 id 移动源节点；否则一律当副本导入。
function Service:paste_from_import(parsed, parent_id, position)
    if type(parsed) ~= 'table' or type(parsed.nodes) ~= 'table' or #parsed.nodes == 0 then
        return { kind = 'invalid', inserted = 0, skipped = 0 }
    end
    local clip = self.clipboard
    if parsed.kind == 'envelope' and clip and clip.mode == 'cut'
        and parsed.op == 'cut' and parsed.op_id == clip.op_id then
        local moved_ids, errors = {}, {}
        local pos = position
        local any_source = false
        for _, id in ipairs(clip.source_ids or {}) do
            if self:find(id) then
                any_source = true
                local rec, err = self:move(id, parent_id, pos)
                if rec then
                    moved_ids[#moved_ids + 1] = rec.id
                    if pos ~= nil then pos = pos + 1 end
                else
                    errors[#errors + 1] = err or 'move_failed'
                end
            end
        end
        if #moved_ids > 0 then self.clipboard = nil end
        if #moved_ids > 0 or any_source then
            return { kind = 'moved', moved = moved_ids, errors = errors, last_id = moved_ids[#moved_ids] }
        end
        -- 源节点都已经不存在：op_id 匹配也不算 cut，继续走副本导入
    end
    local result = self:import_nodes(parent_id, parsed.nodes, position)
    return {
        kind = 'imported', inserted = result.inserted, skipped = result.skipped,
        reasons = result.reasons, last_id = result.last_id,
    }
end

return M
