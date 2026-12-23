-- 内存中的规范 v5 状态容器 + Store 桥接。
-- 服务层（history_service/bookmark_service）只通过这里提交变更并 mark_dirty；
-- Store 外部合并后通过 apply_state 替换整个规范状态。

local M = {}

local Data = {}
Data.__index = Data

local function copy_list(list)
    local out = {}
    for i, v in ipairs(list or {}) do out[i] = v end
    return out
end

local function empty_state()
    return {
        version = 5,
        preferences = {},
        history_entries = {},
        history_tombstones = {},
        bookmark_nodes = {},
        bookmark_tombstones = {},
    }
end

--- opts: state, store, prefs, on_change(optional after local mutation), on_revision(optional)
function M.new(opts)
    opts = opts or {}
    local self = setmetatable({}, Data)
    self.state = opts.state or empty_state()
    self.state.preferences = self.state.preferences or {}
    self.store = opts.store
    self.prefs = opts.prefs
    self.on_change = opts.on_change
    self.on_revision = opts.on_revision
    self.revision = 0
    return self
end

function Data:get_state()
    return self.state
end

--- 给 Store 的完整本地状态快照（preferences 以 prefs 模块为准）。
function Data:export_state()
    local s = self.state
    local preferences = self.prefs and self.prefs:export() or s.preferences or {}
    return {
        version = 5,
        preferences = preferences,
        history_entries = copy_list(s.history_entries),
        history_tombstones = copy_list(s.history_tombstones),
        bookmark_nodes = copy_list(s.bookmark_nodes),
        bookmark_tombstones = copy_list(s.bookmark_tombstones),
    }
end

--- 本地修改提交：Store mark_dirty + 通知上层（可选）。
function Data:touch()
    self.revision = self.revision + 1
    if self.store then
        self.store:mark_dirty(self:export_state())
    end
    if self.on_change then self.on_change(self) end
end

function Data:update_history(entries, tombstones)
    self.state.history_entries = entries or {}
    self.state.history_tombstones = tombstones or self.state.history_tombstones or {}
    self:touch()
end

function Data:update_bookmarks(nodes, tombstones)
    self.state.bookmark_nodes = nodes or {}
    self.state.bookmark_tombstones = tombstones or self.state.bookmark_tombstones or {}
    self:touch()
end

--- Store 外部合并/加载后的规范状态（不触发 mark_dirty，只通知 revision）。
function Data:apply_state(state)
    self.state = state or empty_state()
    self.state.preferences = self.state.preferences or {}
    self.revision = self.revision + 1
    if self.on_revision then self.on_revision(self) end
end

return M
