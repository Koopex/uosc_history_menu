-- 历史记录应用服务：封装 domain.history/domain.view，把变更提交给 app.data。
-- 不直接访问 mp/io/uosc；UI 只通过这里的稳定 id API 操作历史。

local H = require('domain.history')
local V = require('domain.view')

local M = {}

local Service = {}
Service.__index = Service

--- opts: data, ids, now, max_entries, filter
function M.new(opts)
    opts = opts or {}
    local self = setmetatable({}, Service)
    self.data = assert(opts.data, 'data required')
    self.ids = assert(opts.ids, 'ids required')
    self.now = opts.now or os.time
    self.max_entries = opts.max_entries or 0
    self.filter = opts.filter or 'recent'
    self.on_filter_change = nil
    return self
end

function Service:_state()
    return self.data.state
end

function Service:entries()
    return self:_state().history_entries or {}
end

function Service:tombstones()
    return self:_state().history_tombstones or {}
end

function Service:get_entry(id)
    return H.get_by_id(self:entries(), id)
end

function Service:is_tombstoned(id)
    return H.is_tombstoned(self:tombstones(), id)
end

function Service:get_filter()
    return self.filter
end

function Service:set_filter(f)
    if f == self.filter then return end
    self.filter = f
    if self.on_filter_change then self.on_filter_change(f) end
end

function Service:_apply_limit(entries, tombstones)
    return H.apply_limit(entries, tombstones, self.max_entries, self.now(), self.ids.instance_id)
end

--- 两阶段第一阶段：插入 playing 记录。
function Service:open_playing(draft)
    if not draft or type(draft.path) ~= 'string' or draft.path == '' then return nil end
    local rec = H.make_playing(draft, self.ids, self.now())
    local entries = H.insert(self:entries(), rec)
    local tombstones = self:tombstones()
    entries, tombstones = self:_apply_limit(entries, tombstones)
    self.data:update_history(entries, tombstones)
    return H.get_by_id(entries, rec.id) or rec
end

--- 两阶段第二阶段：同 id 定稿 ended。返回更新后的记录或 nil。
function Service:finalize(id, patch)
    if not id or self:is_tombstoned(id) then return nil end
    local entries, rec = H.finalize(self:entries(), id, patch, self.ids, self.now())
    if not rec then return nil end
    self.data:update_history(entries, self:tombstones())
    return rec
end

--- 取消一条 playing/未完成记录（写墓碑）。
function Service:discard(id)
    if not id then return false end
    if not H.get_by_id(self:entries(), id) then return false end
    local entries, tombstones = H.tombstone_ids(self:entries(), self:tombstones(), { id }, self.now(), self.ids.instance_id)
    self.data:update_history(entries, tombstones)
    return true
end

--- 删除一组记录 id（去重视图 peers 现在都是稳定 id）。
function Service:remove_ids(id_list)
    if not id_list or #id_list == 0 then return false end
    local entries, tombstones = H.tombstone_ids(self:entries(), self:tombstones(), id_list, self.now(), self.ids.instance_id)
    if #entries == #self:entries() and #tombstones == #self:tombstones() then return false end
    self.data:update_history(entries, tombstones)
    return true
end

function Service:clear()
    if #self:entries() == 0 then return false end
    local entries, tombstones = H.clear(self:entries(), self:tombstones(), self.now(), self.ids.instance_id)
    self.data:update_history(entries, tombstones)
    return true
end

function Service:apply_limit()
    local entries, tombstones = self:_apply_limit(self:entries(), self:tombstones())
    if entries ~= self:entries() then
        self.data:update_history(entries, tombstones)
        return true
    end
    return false
end

function Service:get_view(view_spec)
    return V.history_view(self:entries(), view_spec)
end

function Service:search(query, view_spec)
    return V.history_search(self:entries(), query, view_spec)
end

-- 旧命名兼容（tracker 迁移期用）
Service.get_entries = Service.entries
Service.discard_playing = Service.discard

function Service:add(entry)
    if type(entry) ~= 'table' or not entry.path then return nil end
    local rec = H.copy_entry(entry)
    if not rec.id then rec.id = self.ids:new_id('h') end
    if rec.status == nil then rec.status = 'ended' end
    if rec.updated_at == nil then
        local stamp = self.ids:stamp(self.now())
        rec.updated_at, rec.updated_seq, rec.updated_by = stamp.updated_at, stamp.updated_seq, stamp.updated_by
    end
    local entries = H.insert(self:entries(), rec)
    self.data:update_history(entries, self:tombstones())
    return rec
end

return M
