-- 历史菜单（P4c）：domain.view 构建视图，app.history_service 处理写操作。
-- 外部 uosc 协议保持：type='history'，id=all/recent/by_folder/search_menu，callback 走 history_menu_event。

local M = {}

local I18N, config, runtime, history, bookmark_ui, clipboard
local mp_utils, pure_utils, script_name
local mp
local bookmark_service
local uosc = require('infra.uosc')
local actions_mod = require('app.actions')
local item_actions = require('ui.item_actions')
local more_mod = require('ui.more_menu')
local clip_codec = require('infra.clipboard_codec')
local search_mod = require('ui.history_search')

local pending = {}
local index_map = {}
local last_view_roots = {}
local more_menu
local search_ui
local view_options, build_actions, render_search_results
local before_open_cb

local function reset_state()
    pending = { mark_return = nil }
    if search_ui then search_ui:reset() end
    index_map = {}
    last_view_roots = {}
end

function M.init(params)
    I18N = params.i18n
    config = params.config
    runtime = params.runtime
    history = params.history
    bookmark_ui = params.bookmark_ui
    bookmark_service = params.bookmarks
    clipboard = params.clipboard
    mp_utils = params.mp_utils
    mp = params.mp
    pure_utils = params.utils
    script_name = params.script_name
    before_open_cb = params.before_open
    more_menu = more_mod.new({
        scope = 'history', i18n = I18N, script_name = script_name,
        config = config, callback_event = 'history_menu_event',
    })
    search_ui = search_mod.new({
        i18n = I18N, script_name = script_name, history = history,
        view_options = function(filter) return view_options(filter) end,
        render_results = function(results) return render_search_results(results) end,
        build_actions = function(path) return build_actions(path) end,
    })
    reset_state()
end

function M.set_bookmark_ui(ui) bookmark_ui = ui end

view_options = function(filter)
    return {
        filter = filter or history:get_filter(),
        labels = { unknown = I18N.unknown, playing = I18N.playing, live = I18N.live, recovered = I18N.recovered },
        use_filename = config.use_filename,
        source_view_flat = config.source_view_flat,
        split_path = mp_utils.split_path,
        format_time = pure_utils.format_time,
    }
end

--- 历史菜单底部按键提示
local function history_footnote()
    if not (pure_utils and pure_utils.KEYS and pure_utils.key_footnote) then return '' end
    return pure_utils.key_footnote({
        { label = I18N.switch_filter, key = pure_utils.KEYS.filter },
        { label = I18N.search, key = pure_utils.KEYS.search },
        { label = I18N.bookmark_add, key = pure_utils.KEYS.bookmark },
        { label = I18N.copy, key = pure_utils.KEYS.copy },
        { label = I18N.add_to_playlist, key = pure_utils.KEYS.add_to_playlist },
        { label = I18N.del, key = pure_utils.KEYS.delete },
    })
end

build_actions = function(path)
    local layout = actions_mod.layout('history', config.history_actions)
    return item_actions.to_uosc_buttons(layout, I18N, path)
end

local function leaf_title(v)
    if not v then return '' end
    if config.use_filename and not v.url then
        local _, name = mp_utils.split_path(v.path)
        return name
    end
    return v.media_title or I18N.unknown
end

local function node_value(node)
    local target = node.target or {}
    local value = {
        kind = target.kind == 'history' and 'history' or 'history_group',
        target_kind = target.kind,
        target_id = target.id,
        view_node_id = node.id,
        peers = target.peer_ids or (target.id and { target.id } or {}),
        latest_id = target.latest_id,
    }
    local entry_id = target.latest_id or (target.kind == 'history' and target.id) or nil
    local entry = entry_id and history:get_entry(entry_id) or nil
    if entry then
        value.path = entry.path
        value.pos = entry.pos
        value.duration = entry.duration
        value.url = entry.url
        value.audio_path = entry.audio_path
        value.referer = entry.referer
        value.media_title = entry.media_title
        value.status = entry.status
        value.created_at = entry.created_at
    end
    return value
end

local function convert_node(node)
    local value = node_value(node)
    local item = {
        id = node.id,
        title = ((node.icon and (node.icon .. '  ')) or '') .. (node.title or ''),
        hint = node.hint,
        value = value,
    }
    if node.children and #node.children > 0 then
        item.items = {}
        for _, child in ipairs(node.children) do
            item.items[#item.items + 1] = convert_node(child)
        end
        item.callback = { script_name, 'history_menu_event' }
        item.footnote = history_footnote()
    else
        item.actions = build_actions(value.path)
    end
    return item
end

local function collect_index_map(nodes, menu_id)
    index_map[menu_id] = nodes
    for _, n in ipairs(nodes) do
        if n.children and #n.children > 0 then collect_index_map(n.children, n.id) end
    end
end

render_search_results = function(results)
    index_map = {}
    collect_index_map(results, 'search_menu')
    local items = {}
    for _, node in ipairs(results) do items[#items + 1] = convert_node(node) end
    return items
end

local function menu_title_for(filter, count)
    if filter == 'all' then return I18N.title_all .. ' (' .. tostring(count) .. ')', 'all' end
    if filter == 'by_folder' then return I18N.title_folders .. ' (' .. tostring(count) .. ')', 'by_folder' end
    return I18N.title_dedup .. ' (' .. tostring(count) .. ')', 'recent'
end

local function build_props(filter, select_index)
    filter = filter or history:get_filter()
    local view = history:get_view(view_options(filter))
    last_view_roots = view
    index_map = {}
    collect_index_map(view, filter == 'by_folder' and 'by_folder' or (filter == 'all' and 'all' or 'recent'))
    local items = {}
    for _, node in ipairs(view) do items[#items + 1] = convert_node(node) end
    local title, id = menu_title_for(filter, #items)
    local props = {
        type = 'history',
        id = id,
        title = title,
        selected_index = select_index or 1,
        items = items,
        item_actions = build_actions(nil),
        footnote = history_footnote(),
        callback = { script_name, 'history_menu_event' },
        bind_keys = { 'ctrl+d', 'ctrl+p' },
    }
    if config.search_sorting then
        props.on_search = 'callback'
        props.search_debounce = 'submit'
    end
    return props, view
end

function M.open(filter, select_index, submenu_id)
    if before_open_cb then before_open_cb() end
    local props = build_props(filter, select_index)
    uosc.open_menu(props, submenu_id)
    if submenu_id and select_index then
        uosc.select_menu_item('history', select_index, submenu_id)
    end
end

function M.update(filter, select_index, submenu_id)
    local props = build_props(filter, select_index)
    uosc.update_menu(props, submenu_id)
end

function M.toggle()
    if uosc.current_type() ~= 'history' then
        M.open(history:get_filter(), 1)
    else
        uosc.close_menu()
    end
end

local function find_view_node(nodes, id)
    for _, n in ipairs(nodes or {}) do
        if n.id == id then return n end
        if n.children then
            local f = find_view_node(n.children, id)
            if f then return f end
        end
    end
    return nil
end

--- 解析事件目标：优先 selected_item.value；只有 index 时按最近一次渲染的菜单视图回查（仅兼容兜底）。
local function resolve_target(event)
    local v = (event.selected_item and event.selected_item.value) or event.value
    if v and (v.path or v.peers or v.target_id or v.kind) then return v, nil end
    local idx = (event.selected_item and event.selected_item.index) or event.index
    local list = event.menu_id and index_map[event.menu_id] or nil
    if list and idx and list[idx] then
        local node = list[idx]
        return node_value(node), node
    end
    return nil, nil
end

local function resolve_view_node(event, value)
    if not value or not value.view_node_id then return nil end
    local session = search_ui:get_session()
    if event.menu_id == 'search_menu' and session then
        local n = find_view_node(session.results, value.view_node_id)
        if n then return n end
    end
    local n = find_view_node(last_view_roots, value.view_node_id)
    if n then return n end
    if session then return find_view_node(session.results, value.view_node_id) end
    return nil
end

local function copy_to_clipboard(text)
    if clipboard and clipboard.set(text) then
        mp.osd_message(I18N.copied)
        return true
    end
    mp.osd_message(I18N.clipboard_error)
    return false
end

local function build_bookmark_export(node)
    if node.children then
        local items = {}
        for _, c in ipairs(node.children) do items[#items + 1] = build_bookmark_export(c) end
        return { title = node.title or '', items = items }
    end
    local target = node.target or {}
    local entry = target.id and history:get_entry(target.id) or nil
    return { title = node.title or '', path = entry and entry.path or (node.path or '') }
end

local function handle_copy(event, v, node)
    local nodes
    if node and node.children then
        nodes = { build_bookmark_export(node) }
    else
        local path = v and v.path
        if not path then return end
        nodes = { { title = leaf_title(v), path = path } }
    end
    local op_id = bookmark_service and bookmark_service:new_clip_id() or ('clip_local_' .. tostring(os.time()))
    local envelope = clip_codec.encode_export('copy', op_id, nodes)
    copy_to_clipboard(mp_utils.format_json(envelope))
end

local function handle_playlist(event, v, node)
    local entries = {}
    local function push(entry)
        if entry and entry.path then entries[#entries + 1] = { path = entry.path, title = entry.media_title or '' } end
    end
    if node and node.children then
        local function walk(n)
            if n.children then
                for _, c in ipairs(n.children) do walk(c) end
            else
                local entry = n.target and n.target.id and history:get_entry(n.target.id)
                push(entry)
            end
        end
        walk(node)
    else
        local ids = (v and v.peers) or (v and v.target_id and { v.target_id }) or {}
        for _, id in ipairs(ids) do
            push(history:get_entry(id))
        end
        -- 兼容不是稳定 id 的旧式 value（无 peers 但有 path）
        if #entries == 0 and v and v.path then entries[1] = { path = v.path, title = v.media_title or '' } end
    end
    local count = 0
    if M._append_playlist and #entries > 0 then count = M._append_playlist(entries) or 0 end
    if count > 0 then mp.osd_message(I18N.playlist_append:format(count), 2.5) end
end

local function load_history_value(v)
    if not v or not v.path then return end
    local pos = pure_utils.apply_restart_threshold(v.pos, v.duration, config.restart_threshold) or v.pos or 0
    local params = {
        path = v.path, pos = pos, url = v.url, audio_path = v.audio_path,
        media_title = v.media_title, auto_next = v.auto_next, referer = v.referer,
        source = v.auto_next and 'resume_next' or 'history',
    }
    if M._load_file then M._load_file(params) end
    uosc.close_menu()
end

local function refresh_after_delete(event, index)
    if event.menu_id == 'search_menu' and search_ui:get_session() then
        search_ui:refresh(index)
    else
        local filter = history:get_filter()
        local submenu_id = nil
        if type(event.menu_id) == 'string' and event.menu_id:sub(1, 10) == 'by_folder.' then
            filter = 'by_folder'; submenu_id = event.menu_id
        elseif event.menu_id == 'all' or event.menu_id == 'recent' or event.menu_id == 'by_folder' then
            filter = event.menu_id
        end
        M.update(filter, index, submenu_id)
    end
end

local function handle_delete(event, v, reopen)
    if not v then return end
    local ids = v.peers
    if not ids or #ids == 0 then
        if v.target_id then ids = { v.target_id } elseif v.id then ids = { v.id } end
    end
    if not ids or #ids == 0 then return end
    local idx = (event.selected_item and event.selected_item.index) or event.index or 1
    history:remove_ids(ids)
    if reopen then
        if event.menu_id == 'search_menu' and search_ui:get_session() then
            search_ui:refresh(idx)
        else
            local filter = history:get_filter()
            local submenu_id = nil
            if type(event.menu_id) == 'string' and event.menu_id:sub(1, 10) == 'by_folder.' then
                filter = 'by_folder'; submenu_id = event.menu_id
            elseif event.menu_id == 'all' or event.menu_id == 'recent' or event.menu_id == 'by_folder' then
                filter = event.menu_id
            end
            M.open(filter, idx, submenu_id)
        end
    else
        refresh_after_delete(event, idx)
    end
end

local function begin_mark(v, node, event)
    if not bookmark_ui then return end
    local idx = (event.selected_item and event.selected_item.index) or event.index or 1
    local ret_ctx = {
        filter = history:get_filter(),
        index = idx,
        menu_id = event.menu_id,
        is_search = event.menu_id == 'search_menu',
    }
    if event.menu_id == 'search_menu' and search_ui:get_session() then
        local session = search_ui:get_session()
        ret_ctx.search_query = session.query
        ret_ctx.search_filter = session.filter
    end
    pending.mark_return = ret_ctx
    if node and node.children then
        bookmark_ui.start_add_bookmark_node(build_bookmark_export(node), ret_ctx)
    else
        if not v or not v.path then return end
        bookmark_ui.start_add_bookmark({ title = leaf_title(v), path = v.path }, ret_ctx)
    end
end

--- 收藏完成后由 bookmark_ui 调用：回到历史菜单并尽量定位原条目。
function M.return_from_mark(ctx)
    ctx = ctx or pending.mark_return
    pending.mark_return = nil
    if not ctx then return end
    if ctx.is_search and ctx.search_query then
        local filter = ctx.search_filter or history:get_filter()
        search_ui:rerun(ctx.search_query, filter, ctx.index)
    else
        local submenu_id = type(ctx.menu_id) == 'string' and ctx.menu_id:sub(1, 10) == 'by_folder.' and ctx.menu_id or nil
        M.open(ctx.filter or history:get_filter(), ctx.index, submenu_id)
    end
end

local function open_more_menu(event, value, node, ops)
    local index = (event.selected_item and event.selected_item.index) or event.index
    more_menu:open({
        filter = history:get_filter(),
        menu_id = event.menu_id,
        index = index,
        is_search = event.menu_id == 'search_menu',
        value = value,
        view_node_id = value and value.view_node_id,
    }, ops)
end

local function return_from_more(ctx)
    if not ctx then return end
    local session = search_ui:get_session()
    if ctx.is_search and session then
        search_ui:open(session.results or {}, ctx.index, session.filter)
    else
        local submenu_id = type(ctx.menu_id) == 'string' and ctx.menu_id:sub(1, 10) == 'by_folder.' and ctx.menu_id or nil
        M.open(ctx.filter or history:get_filter(), ctx.index, submenu_id)
    end
end

local function handle_action(action, event, value, node, reopen)
    if action == 'delete' then
        handle_delete(event, value, reopen)
    elseif action == 'mark' then
        begin_mark(value, node, event)
    elseif action == 'copy' then
        handle_copy(event, value, node)
        if event.menu_id == 'history_more' then
            -- caller handles token/return
        end
    elseif action == 'playlist' then
        handle_playlist(event, value, node)
    end
end

local function handle_more_activate(event)
    local ctx, is_back, op = more_menu:take(event)
    if not ctx then return end
    if is_back then
        return_from_more(ctx)
        return
    end
    if not op then return end
    local target_event = {
        type = 'activate', menu_id = ctx.menu_id, index = ctx.index, value = ctx.value,
        selected_item = { index = ctx.index, value = ctx.value },
    }
    local node = resolve_view_node({ menu_id = ctx.menu_id }, ctx.value)
    if op == 'delete' then
        handle_delete(target_event, ctx.value, true)
    elseif op == 'mark' then
        begin_mark(ctx.value, node, target_event)
    elseif op == 'copy' then
        handle_copy(target_event, ctx.value, node)
        return_from_more(ctx)
    elseif op == 'playlist' then
        handle_playlist(target_event, ctx.value, node)
        return_from_more(ctx)
    end
end

M.handlers = {}

function M.handlers.activate(event)
    if event.menu_id == 'history_more' then
        handle_more_activate(event)
        return
    end
    local action = event.action
    local value, node = resolve_target(event)
    if value and not node then node = resolve_view_node(event, value) end
    if action == 'delete' or action == 'mark' or action == 'copy' or action == 'playlist' then
        handle_action(action, event, value, node, event.menu_id == 'history_more')
        return
    end
    local more_ids = item_actions.parse_more_action(action)
    if action == 'more' or more_ids then
        open_more_menu(event, value, node, more_ids)
        return
    end
    -- 默认点击条目（或续播提示里的 value）：加载播放
    load_history_value(event.value or value)
end

function M.handlers.key(event)
    if event.menu_id == 'history_more' then return end
    local key = event.id
    if key == 'del' then
        local v, node = resolve_target(event)
        handle_delete(event, v, false)
    elseif key == 'left' or key == 'right' then
        local cur = history:get_filter()
        local next_filter
        if key == 'right' then
            if cur == 'all' then next_filter = 'recent'
            elseif cur == 'recent' then next_filter = 'by_folder' end
        else
            if cur == 'by_folder' then next_filter = 'recent'
            elseif cur == 'recent' then next_filter = 'all' end
        end
        if next_filter and next_filter ~= cur then
            history:set_filter(next_filter)
            M.update(next_filter, 1)
        end
    elseif key == 'ctrl+c' then
        local v, node = resolve_target(event)
        handle_copy(event, v, node)
    elseif key == 'ctrl+d' then
        local v, node = resolve_target(event)
        begin_mark(v, node, event)
    elseif key == 'ctrl+p' then
        local v, node = resolve_target(event)
        handle_playlist(event, v, node)
    end
end

function M.handlers.search(event)
    if event.menu_id == 'history_more' then return end
    search_ui:search(event.query)
end

function M.handle_event(json)
    local event = mp_utils.parse_json(json)
    if not event or not event.type then return end
    local handler = M.handlers[event.type]
    if type(handler) == 'function' then handler(event) end
end

return M
