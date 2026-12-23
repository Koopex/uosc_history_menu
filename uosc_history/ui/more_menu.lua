-- 「更多操作」菜单（P4d）：历史/收藏共用的 ActionContext token 菜单。
-- 调用方在 init 时创建实例；open 只负责签发 token + 构建菜单，take 负责取回并一次性消费上下文。

local M = {}

local uosc = require('infra.uosc')
local contexts_mod = require('app.contexts')
local item_actions = require('ui.item_actions')
local actions_mod = require('app.actions')

local Menu = {}
Menu.__index = Menu

--- opts: scope='history'|'bookmark', i18n, script_name, config, callback_event
function M.new(opts)
    local self = setmetatable({}, Menu)
    self.scope = opts.scope
    self.i18n = opts.i18n
    self.script_name = opts.script_name
    self.config = opts.config
    self.callback_event = opts.callback_event or (opts.scope .. '_menu_event')
    self.contexts = contexts_mod.new({ limit = 256 })
    return self
end

function Menu:reset()
    self.contexts:clear()
end

local function default_ops(self)
    local ast = self.scope == 'history' and self.config.history_actions or self.config.bookmark_actions
    return actions_mod.auto_ids(self.scope, ast)
end

--- ctx 为稳定目标描述（history: filter/menu_id/index/is_search/value/view_node_id；bookmark: folder_id/target/index）
function Menu:open(ctx, ops_ids)
    local token = self.contexts:issue(ctx)
    local ids = ops_ids or default_ops(self)
    local items = {
        { title = self.i18n.back, icon = 'arrow_back', value = { more_back = true, context_token = token }, separator = true },
    }
    for _, item in ipairs(item_actions.build_more_items(self.scope, ids, self.i18n)) do
        item.value.context_token = token
        items[#items + 1] = item
    end
    uosc.open_menu({
        type = self.scope .. '_more',
        id = self.scope .. '_more',
        title = self.i18n.more_actions,
        items = items,
        search_style = 'disabled',
        callback = { self.script_name, self.callback_event },
    })
end

--- 从 more 菜单事件取出上下文。返回 ctx, is_back, more_op；无效/已消费 token 返回 nil。
function Menu:take(event)
    local v = event and event.value
    if type(v) ~= 'table' then return nil end
    local token = v.context_token
    local ctx = self.contexts:get(token)
    if not ctx then return nil end
    if v.more_back then
        self.contexts:consume(token)
        return ctx, true, nil
    end
    if not v.more_op then return nil end
    self.contexts:consume(token)
    return ctx, false, v.more_op
end

return M
