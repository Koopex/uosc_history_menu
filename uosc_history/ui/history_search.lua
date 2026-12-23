-- 历史搜索会话与 search_menu 构建（P4d 从 history_menu 独立出来）。
-- 搜索仍走 domain.view.history_search；渲染（ViewNode -> uosc items）由 history_menu 注入。

local M = {}

local uosc = require('infra.uosc')

local Menu = {}
Menu.__index = Menu

--- opts: i18n, script_name, history, view_options(filter), render_results(results) -> items, build_actions(path)
function M.new(opts)
    local self = setmetatable({}, Menu)
    self.i18n = opts.i18n
    self.script_name = opts.script_name
    self.history = opts.history
    self.view_options = opts.view_options
    self.render_results = opts.render_results
    self.build_actions = opts.build_actions
    self.session = nil
    return self
end

function Menu:reset()
    self.session = nil
end

function Menu:get_session()
    return self.session
end

local function build_props(self, results, select_index, filter)
    filter = filter or self.history:get_filter()
    local I18N = self.i18n
    local prefix = filter == 'all' and I18N.title_all
        or (filter == 'by_folder' and I18N.title_folders or I18N.title_dedup)
    return {
        type = 'history',
        id = 'search_menu',
        title = string.format('%s - %s(%d)', prefix, I18N.search_results, #results),
        items = self.render_results(results),
        selected_index = select_index or 0,
        item_actions = self.build_actions(nil),
        on_search = 'callback',
        search_debounce = 'submit',
        callback = { self.script_name, 'history_menu_event' },
        bind_keys = { 'ctrl+d', 'ctrl+p' },
    }
end

function Menu:open(results, select_index, filter)
    local props = build_props(self, results, select_index, filter)
    if uosc.current_id() == props.id then
        uosc.update_menu(props)
    else
        uosc.open_menu(props)
    end
end

--- 开始新的搜索（uosc search 事件 / 搜索框回车）。
function Menu:search(query, filter)
    filter = filter or self.history:get_filter()
    local results = self.history:search(query, self.view_options(filter))
    self.session = { query = query, filter = filter, results = results }
    self:open(results, 0, filter)
end

--- 保留 query/filter 重跑（删除/收藏返回后恢复搜索）。
function Menu:rerun(query, filter, select_index)
    filter = filter or self.history:get_filter()
    local results = self.history:search(query, self.view_options(filter))
    self.session = { query = query, filter = filter, results = results }
    self:open(results, select_index or 0, filter)
    return results
end

--- 搜索菜单内删除等操作后刷新：用当前 query/filter 重跑并按 index 重新选中。
function Menu:refresh(select_index)
    local session = self.session
    if not session then return nil end
    local results = self.history:search(session.query, self.view_options(session.filter))
    session.results = results
    local sel = math.min(select_index or 1, math.max(#results, 1))
    self:open(results, sel, session.filter)
    return results
end

return M
