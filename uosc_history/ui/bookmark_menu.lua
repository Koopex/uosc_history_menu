-- 收藏菜单（P4c）：domain.view 构建树，app.bookmark_service 处理所有写操作。
-- 菜单/选择器 id 均使用稳定节点 id（bookmarks:<id> / pick_folder:<id>），不再解析位置下标。

local M = {}

local mp, mp_utils, pure_utils, script_name, I18N, config, runtime
local bookmarks, history, history_ui, clipboard, builder
local picker_ui
local before_open_cb
local load_group_cb
local uosc = require('infra.uosc')
local actions_mod = require('app.actions')
local item_actions = require('ui.item_actions')
local more_mod = require('ui.more_menu')
local clip_codec = require('infra.clipboard_codec')

local render_map = {}
local dialog = nil
local more_menu

local function reset_state()
    render_map = {}
    dialog = nil
end

function M.init(params)
    mp = params.mp
    mp_utils = params.mp_utils
    pure_utils = params.utils
    script_name = params.script_name
    I18N = params.i18n
    config = params.config
    runtime = params.runtime
    bookmarks = params.bookmarks
    history = params.history
    history_ui = params.history_ui
    clipboard = params.clipboard
    builder = params.builder
    picker_ui = params.picker
    before_open_cb = params.before_open
    more_menu = more_mod.new({
        scope = 'bookmark', i18n = I18N, script_name = script_name,
        config = config, callback_event = 'bookmark_menu_event',
    })
    load_group_cb = params.load_group
    reset_state()
end

function M.set_history_ui(ui) history_ui = ui end

local function current_folder_from_menu(menu_id)
    if menu_id == 'bookmarks' then return nil end
    local id = type(menu_id) == 'string' and menu_id:match('^bookmarks:(.+)$')
    if id == '__recovered' then return nil end
    return id
end

local function bookmark_footnote()
    if not (pure_utils and pure_utils.KEYS and pure_utils.key_footnote) then return '' end
    local operations = pure_utils.key_footnote({
        { label = I18N.rename, key = pure_utils.KEYS.rename },
        { label = I18N.delete, key = pure_utils.KEYS.delete },
        { label = I18N.create_folder_below, key = pure_utils.KEYS.new_group },
        { label = I18N.copy, key = pure_utils.KEYS.copy },
        { label = I18N.cut, key = pure_utils.KEYS.cut },
        { label = I18N.paste, key = pure_utils.KEYS.paste },
        { label = I18N.move, key = pure_utils.KEYS.move },
    })
    local extras = pure_utils.key_footnote({
        { label = I18N.add_to_playlist, key = pure_utils.KEYS.add_to_playlist },
        { label = I18N.reorder, key = pure_utils.KEYS.reorder },
    })
    return operations .. '\n' .. extras
end

local function bookmark_actions(path)
    local layout = actions_mod.layout('bookmark', config.bookmark_actions)
    return item_actions.to_uosc_buttons(layout, I18N, path, { skip_path = { paste = true } })
end

local function top_button(title, value, icon, separator)
    return { title = title, value = value, icon = icon, separator = separator or nil }
end

local function build_items(nodes, parent_id, menu_id, footnote)
    local items = {}
    local ids = {}
    local offset = 0
    if config.bookmark_new_group_button then
        items[1] = top_button(I18N.create_bookmark_folder, { new_group = true, parent_id = parent_id }, 'create_new_folder', true)
        ids[1] = false
        offset = 1
    end
    for _, node in ipairs(nodes or {}) do
        if node.kind == 'bookmark_folder' then
            local fid = node.synthetic and nil or node.target.id
            local child_menu = node.synthetic and 'bookmarks:__recovered' or ('bookmarks:' .. fid)
            local child_items, child_ids = build_items(node.children or {}, fid, child_menu, footnote)
            local it = {
                id = child_menu,
                title = '📁  ' .. (node.title or I18N.unknown),
                items = child_items,
                callback = { script_name, 'bookmark_menu_event' },
                footnote = footnote,
                on_move = 'callback', on_paste = 'callback',
            }
            if fid then it.value = { kind = 'bookmark', id = fid, folder = true } end
            items[#items + 1] = it
            ids[#ids + 1] = fid or false
        else
            local id = node.target.id
            local it = {
                id = 'bookmark:' .. id,
                title = '🎬  ' .. (node.title or I18N.unknown),
                value = { kind = 'bookmark', id = id, folder = false, path = node.path },
                actions = bookmark_actions(node.path),
            }
            items[#items + 1] = it
            ids[#ids + 1] = id
        end
    end
    render_map[menu_id] = { parent_id = parent_id, ids = ids, offset = offset }
    return items, ids
end

function M.open(update, submenu_id)
    if not update and before_open_cb then before_open_cb() end
    render_map = {}
    local footnote = bookmark_footnote()
    local view = bookmarks:get_view({ labels = { unknown = I18N.unknown, recovered = I18N.recovered } })
    local items = build_items(view, nil, 'bookmarks', footnote)
    local clip = bookmarks:get_clipboard()
    if clip and clip.mode == 'cut' then
        local source_set = {}
        for _, id in ipairs(clip.source_ids or {}) do source_set[id] = true end
        local function mark_muted(list)
            for _, it in ipairs(list or {}) do
                if it.value and source_set[it.value.id] then it.muted = true end
                if it.items then mark_muted(it.items) end
            end
        end
        mark_muted(items)
    end
    local props = {
        type = 'bookmarks', id = 'bookmarks', title = I18N.title_bookmarks, items = items,
        on_move = 'callback', on_paste = 'callback', bind_keys = { 'f2', 'ctrl+x', 'ctrl+n', 'ctrl+p', 'ctrl+m' },
        callback = { script_name, 'bookmark_menu_event' },
        footnote = footnote,
    }
    if update then uosc.update_menu(props, submenu_id) else uosc.open_menu(props, submenu_id) end
end

function M.toggle()
    if uosc.current_type() ~= 'bookmarks' then M.open(false)
    else uosc.close_menu() end
end

--- 在 parent_id 的菜单中重新打开并尽量选中 select_id。
local function reopen_folder(parent_id, select_id)
    local submenu = parent_id and ('bookmarks:' .. parent_id) or nil
    M.open(false, submenu)
    local mid = submenu or 'bookmarks'
    local map = render_map[mid]
    if map and select_id then
        for i, id in ipairs(map.ids) do
            if id == select_id then
                uosc.select_menu_item('bookmarks', i, submenu)
                break
            end
        end
    end
end

local function find_index_in(items, id)
    for i, v in ipairs(items) do if v.id == id then return i end end
    return nil
end

local function position_after(parent_id, after_id)
    if not after_id then return nil end
    local idx = find_index_in(bookmarks:children(parent_id), after_id)
    return idx and (idx + 1) or nil
end

--- 用 service 一次批量导入一个嵌套节点；返回 {id=...} 或 nil, err。
local function import_export_node(parent_id, node, position)
    local result = bookmarks:import_nodes(parent_id, { node }, position)
    if result.inserted > 0 and result.last_id then return { id = result.last_id } end
    local reason = 'insert_failed'
    for r in pairs(result.reasons or {}) do reason = r; break end
    return nil, reason
end

local function build_values_from_bookmark(node)
    local latest
    for _, e in ipairs(history:entries()) do
        if e.path == node.path then latest = e; break end
    end
    local pos = latest and pure_utils.apply_restart_threshold(latest.pos, latest.duration, config.restart_threshold) or nil
    return {
        path = node.path,
        pos = pos,
        url = latest and latest.url or nil,
        audio_path = latest and latest.audio_path or nil,
        referer = latest and latest.referer or nil,
        media_title = latest and latest.media_title or node.title,
    }
end

local function play_group(parent_id, clicked_id, load_values)
    local mode = config.bookmark_play_group or 'no'
    local flat = bookmarks:flatten_around(parent_id, clicked_id, mode)
    local leaves, clicked_pos = flat.leaves, flat.clicked
    if clicked_pos == 0 or #leaves == 0 then
        load_values.source = 'bookmark'
        if M._load_file then M._load_file(load_values) end
        return
    end
    local after, before = {}, {}
    for i = 1, #leaves do
        if i < clicked_pos then before[#before + 1] = leaves[i]
        elseif i > clicked_pos then after[#after + 1] = leaves[i] end
    end
    if #leaves > 1 and load_group_cb then
        load_group_cb(load_values, { after = after, before = before, total = #leaves })
    else
        load_values.source = 'bookmark'
        if M._load_file then M._load_file(load_values) end
    end
end

local function handle_click(node)
    if not node or node.kind ~= 'leaf' then return end
    local lv = build_values_from_bookmark(node)
    lv.source = 'bookmark'
    local mode = config.bookmark_play_group or 'no'
    if mode == 'siblings' or mode == 'subtree' then
        play_group(node.parent_id, node.id, lv)
    else
        if M._load_file then M._load_file(lv) end
    end
    uosc.close_menu()
end

local function resolve_target(event)
    local v = (event.selected_item and event.selected_item.value) or event.value
    if type(v) == 'table' and v.id then
        return { id = v.id, folder = v.folder == true, path = v.path, value = v }
    end
    local idx = (event.selected_item and event.selected_item.index) or event.index
    local map = event.menu_id and render_map[event.menu_id] or nil
    if map and idx then
        local id = map.ids[idx]
        if id then
            local n = bookmarks:find(id)
            return { id = id, folder = n and n.kind == 'folder' or false, path = n and n.path, node = n }
        end
    end
    return nil
end

local function open_rename_dialog(target, event)
    local n = bookmarks:find(target.id)
    if not n then return end
    local folder_id = n.parent_id
    dialog = { menu_id = 'rename_bookmark', target_id = n.id, parent_id = folder_id }
    uosc.open_menu(builder.input_dialog(I18N.rename_title, I18N.rename_bookmark_hint,
        { script_name, 'bookmark_menu_event' }, 'rename_bookmark', n.title or ''))
end

local function open_new_group_dialog(parent_id, after_id)
    dialog = { menu_id = 'create_bookmark_folder', parent_id = parent_id, after_id = after_id }
    uosc.open_menu(builder.input_dialog(I18N.create_bookmark_folder, I18N.create_folder_tip,
        { script_name, 'bookmark_menu_event' }, 'create_bookmark_folder'))
end

local function copy_or_cut(target, mode)
    local n = bookmarks:find(target.id)
    if not n then return end
    local clip = bookmarks:set_clipboard(mode, { n.id })
    if not clip then mp.osd_message(I18N.clipboard_error); return end
    local text = clip_codec.encode_export_json(clip.mode, clip.op_id, clip.nodes)
    if not (clipboard and clipboard.set(text)) then
        bookmarks:clear_clipboard()
        mp.osd_message(I18N.clipboard_error)
        return
    end
    mp.osd_message(mode == 'cut' and I18N.cut_items or I18N.copied)
    if mode == 'cut' then
        local parent = n.parent_id
        reopen_folder(parent, nil)
    end
end

local function add_to_playlist(target)
    local n = bookmarks:find(target.id)
    if not n then return end
    local nodes
    if n.kind == 'folder' then
        nodes = bookmarks:collect_leaves(n.id, config.bookmark_play_group or 'no')
    else
        nodes = { n }
    end
    local entries = {}
    for _, node in ipairs(nodes) do
        if node.path and node.path ~= '' then
            entries[#entries + 1] = { path = node.path, title = node.title or pure_utils.title_from_path(node.path) }
        end
    end
    local count = 0
    if M._append_playlist then count = M._append_playlist(entries) or 0 end
    if count > 0 then mp.osd_message(I18N.playlist_append:format(count), 2.5) end
end

local function error_message_for(err)
    if err == 'cycle' then return I18N.cannot_move_into_self end
    if err == 'duplicate' then return I18N.bookmark_exists end
    if err == 'no_position_change' then return I18N.no_position_change end
    return I18N.clipboard_error
end

local function start_move(target)
    local n = bookmarks:find(target.id)
    if not n then return end
    picker_ui.open({
        title = I18N.select_move_target,
        on_pick = function(dest_id)
            local moved, err = bookmarks:move(n.id, dest_id, nil)
            if not moved then mp.osd_message(error_message_for(err)); return end
            mp.osd_message(I18N.moved)
            reopen_folder(dest_id, moved.id)
        end,
    })
end

local function start_add_bookmark(fields, return_ctx)
    if runtime.quick_mark then
        local _, lid, status = bookmarks:add_to_quick_folder(fields, I18N.quick_mark_folder)
        mp.osd_message(status == 'duplicate' and I18N.bookmark_exists or I18N.added)
        if return_ctx and history_ui then history_ui.return_from_mark(return_ctx) end
        return
    end
    picker_ui.open({
        title = I18N.select_folder,
        on_pick = function(folder_id)
            local leaf, err = bookmarks:add_leaf(folder_id, fields, nil)
            if not leaf then mp.osd_message(error_message_for(err)) else mp.osd_message(I18N.added) end
            if return_ctx and history_ui then history_ui.return_from_mark(return_ctx)
            elseif leaf then reopen_folder(folder_id, leaf.id) end
        end,
    })
end

local function start_add_bookmark_node(node, return_ctx)
    if runtime.quick_mark then
        local folder_id = bookmarks:ensure_quick_folder(I18N.quick_mark_folder)
        local rec, err = import_export_node(folder_id, node, nil)
        mp.osd_message(rec and I18N.added or error_message_for(err))
        if return_ctx and history_ui then history_ui.return_from_mark(return_ctx) end
        return
    end
    picker_ui.open({
        title = I18N.select_folder,
        on_pick = function(folder_id)
            local rec, err = import_export_node(folder_id, node, nil)
            mp.osd_message(rec and I18N.added or error_message_for(err))
            if return_ctx and history_ui then history_ui.return_from_mark(return_ctx)
            elseif rec then reopen_folder(folder_id, rec.id) end
        end,
    })
end

local function insert_playlist_items(folder_id, items)
    local count, first_id = 0, nil
    for _, item in ipairs(items) do
        local leaf = bookmarks:add_leaf(folder_id, { title = item.title, path = item.path }, nil)
        if leaf then count = count + 1; first_id = first_id or leaf.id end
    end
    return count, first_id
end

local function start_add_playlist(items)
    picker_ui.open({
        title = I18N.select_folder,
        on_pick = function(folder_id)
            local count, first_id = insert_playlist_items(folder_id, items)
            mp.osd_message(count > 0 and I18N.playlist_added:format(count) or I18N.bookmark_exists)
            if count > 0 then reopen_folder(folder_id, first_id) end
        end,
    })
end

local function add_playlist_quick(items)
    local quick_id = bookmarks:ensure_quick_folder(I18N.quick_mark_folder)
    local name = string.format(I18N.playlist_folder_title, os.date('%Y/%m/%d %H:%M'))
    local folder, err = bookmarks:create_folder(quick_id, name)
    if not folder then mp.osd_message(I18N.clipboard_error); return end
    local count = insert_playlist_items(folder.id, items)
    mp.osd_message(I18N.playlist_added:format(count))
end

-- 剪贴板粘贴（P6）：解析完全交给 infra.clipboard_codec.import_text；
-- cut 语义只由「系统剪贴板信封的 op_id == 当前内存剪贴板 op_id 且 mode=cut」决定。
local function do_paste(folder_id, target_id, text)
    if not text or text == '' then mp.osd_message(I18N.clipboard_empty); return end
    local parsed = clip_codec.import_text(text)
    if parsed.kind == 'empty' then mp.osd_message(I18N.clipboard_empty); return end
    if parsed.kind == 'invalid' then mp.osd_message(I18N.clipboard_unrecognized); return end
    if parsed.kind == 'path' then
        local path = parsed.value
        dialog = { menu_id = 'paste_title', parent_id = folder_id, after_id = target_id, path = path }
        local initial = pure_utils.is_url(path) and '' or (pure_utils.title_from_path(path) or '')
        uosc.open_menu(builder.input_dialog(I18N.import_title, I18N.paste_title_hint,
            { script_name, 'bookmark_menu_event' }, 'paste_title', initial))
        return
    end
    -- 防误操作：把 cut 源粘贴到它自己选中项上时保持原位提示
    local clip = bookmarks:get_clipboard()
    if parsed.kind == 'envelope' and clip and clip.mode == 'cut'
        and parsed.op == 'cut' and parsed.op_id == clip.op_id then
        for _, id in ipairs(clip.source_ids or {}) do
            if id == target_id then mp.osd_message(I18N.no_position_change); return end
        end
    end
    local pos = position_after(folder_id, target_id)
    local result = bookmarks:paste_from_import(parsed, folder_id, pos)
    if result.kind == 'invalid' then mp.osd_message(I18N.clipboard_unrecognized); return end
    if result.kind == 'moved' then
        if #(result.moved or {}) == 0 then
            mp.osd_message(error_message_for(result.errors and result.errors[1] or nil)); return
        end
        mp.osd_message(I18N.moved)
        reopen_folder(folder_id, result.last_id)
        return
    end
    local inserted, skipped = result.inserted or 0, result.skipped or 0
    if skipped > 0 then mp.osd_message(I18N.imported_skipped:format(inserted, skipped))
    else mp.osd_message(I18N.imported:format(inserted)) end
    if result.last_id then reopen_folder(folder_id, result.last_id) end
end

local function target_node(target)
    if not target or not target.id then return nil end
    return bookmarks:find(target.id)
end

local function perform_action(action, target, event, opts)
    opts = opts or {}
    if action == 'delete' then
        local n = target_node(target)
        if not n then return end
        local parent = n.parent_id
        bookmarks:remove(n.id)
        bookmarks:clear_clipboard()
        reopen_folder(parent, nil)
    elseif action == 'rename' then
        open_rename_dialog(target, event)
    elseif action == 'copy' or action == 'cut' then
        copy_or_cut(target, action)
    elseif action == 'move' then
        start_move(target)
    elseif action == 'playlist' then
        add_to_playlist(target)
    elseif action == 'new_group' then
        local folder_id = (event and event.menu_id) and current_folder_from_menu(event.menu_id) or (target and target.id and nil)
        open_new_group_dialog(folder_id, target and target.id or nil)
    elseif action == 'paste' then
        local folder_id = opts.folder_id or (event and current_folder_from_menu(event.menu_id)) or nil
        do_paste(folder_id, target and target.id or nil, clipboard and clipboard.get() or '')
    end
end

M.handlers = {}

function M.handlers.activate(event)
    local v = event.value or (event.selected_item and event.selected_item.value)
    if type(v) == 'table' and v.new_group then
        open_new_group_dialog(v.parent_id, nil)
        return
    end
    if event.menu_id == 'bookmark_more' then
        M._handle_more_activate(event)
        return
    end
    local action = event.action
    local target = resolve_target(event)
    if action then
        if action == 'more' or item_actions.parse_more_action(action) then
            more_menu:open({
                folder_id = current_folder_from_menu(event.menu_id), target = target,
                index = (event.selected_item and event.selected_item.index) or event.index,
            }, item_actions.parse_more_action(action))
            return
        end
        if action == 'paste' then
            do_paste(current_folder_from_menu(event.menu_id), target and target.id or nil, clipboard and clipboard.get() or '')
            return
        end
        perform_action(action, target, event, {})
        return
    end
    if target and not target.folder then
        local n = bookmarks:find(target.id)
        if n then handle_click(n) end
    end
end

function M.handlers.key(event)
    if event.menu_id == 'bookmark_more' then return end
    local target = resolve_target(event)
    if not target then return end
    local id = event.id
    if id == 'del' then perform_action('delete', target, event)
    elseif id == 'f2' then perform_action('rename', target, event)
    elseif id == 'ctrl+c' then perform_action('copy', target, event)
    elseif id == 'ctrl+x' then perform_action('cut', target, event)
    elseif id == 'ctrl+n' then perform_action('new_group', target, event)
    elseif id == 'ctrl+p' then perform_action('playlist', target, event)
    elseif id == 'ctrl+m' then perform_action('move', target, event) end
end

function M.handlers.move(event)
    if event.menu_id == 'bookmark_more' then return end
    local folder_id = current_folder_from_menu(event.menu_id)
    local from, to = event.from_index, event.to_index
    if not from or not to then return end
    local map = render_map[event.menu_id]
    local offset = map and map.offset or 0
    local ids = map and map.ids or {}
    if from <= offset then return end
    local moved_id = ids[from]
    if not moved_id then return end
    -- ids 与显示项按索引对齐（offset=1 时 ids[1] 是顶部按钮占位）；uosc 的 to_index 是去掉源项后的插入位置
    local target_pos = to - offset
    local count = #bookmarks:children(folder_id)
    if target_pos < 1 then target_pos = 1 elseif target_pos > count then target_pos = count end
    local rec, err = bookmarks:move(moved_id, folder_id, target_pos)
    if not rec then mp.osd_message(error_message_for(err)); return end
    reopen_folder(folder_id, rec.id)
end

function M.handlers.paste(event)
    if event.menu_id == 'bookmark_more' then return end
    local target = resolve_target(event)
    do_paste(current_folder_from_menu(event.menu_id), target and target.id or nil, event.value)
end

function M.handlers.search(event)
    if event.menu_id == 'bookmark_more' then return end
    if event.menu_id == 'rename_bookmark' and dialog and dialog.menu_id == 'rename_bookmark' then
        if not event.query or event.query == '' then return end
        local parent = dialog.parent_id; local target_id = dialog.target_id
        bookmarks:rename(target_id, event.query)
        dialog = nil
        reopen_folder(parent, target_id)
    elseif event.menu_id == 'create_bookmark_folder' and dialog and dialog.menu_id == 'create_bookmark_folder' then
        if not event.query or event.query == '' then return end
        local parent_id, after_id = dialog.parent_id, dialog.after_id
        dialog = nil
        local folder = bookmarks:create_folder(parent_id, event.query, position_after(parent_id, after_id))
        if folder then reopen_folder(parent_id, folder.id) end
    elseif event.menu_id == 'paste_title' and dialog and dialog.menu_id == 'paste_title' then
        if not event.query or event.query == '' then return end
        local parent_id, after_id, path = dialog.parent_id, dialog.after_id, dialog.path
        dialog = nil
        local leaf = bookmarks:add_leaf(parent_id, { title = event.query, path = path }, position_after(parent_id, after_id))
        if leaf then
            mp.osd_message(I18N.imported:format(1))
            reopen_folder(parent_id, leaf.id)
        end
    end
end

function M._handle_more_activate(event)
    local ctx, is_back, op = more_menu:take(event)
    if not ctx then return end
    if is_back then reopen_folder(ctx.folder_id, nil); return end
    if not op then return end
    local target = ctx.target
    local folder_id = ctx.folder_id
    if op == 'rename' then open_rename_dialog(target, { menu_id = 'bookmarks' })
    elseif op == 'delete' then perform_action('delete', target, { menu_id = folder_id and ('bookmarks:'..folder_id) or 'bookmarks' })
    elseif op == 'copy' then copy_or_cut(target, 'copy'); reopen_folder(folder_id, nil)
    elseif op == 'cut' then copy_or_cut(target, 'cut')
    elseif op == 'paste' then do_paste(folder_id, target and target.id or nil, clipboard and clipboard.get() or '')
    elseif op == 'move' then start_move(target)
    elseif op == 'new_group' then open_new_group_dialog(folder_id, target and target.id or nil)
    elseif op == 'playlist' then add_to_playlist(target); reopen_folder(folder_id, nil) end
end

function M.handle_event(json)
    local event = mp_utils.parse_json(json)
    if not event or not event.type then return end
    local handler = M.handlers[event.type]
    if type(handler) == 'function' then handler(event) end
end

-- 供 main / 历史菜单调用
function M.start_add_bookmark(fields, return_ctx)
    start_add_bookmark(fields, return_ctx)
end

function M.start_add_bookmark_node(node, return_ctx)
    start_add_bookmark_node(node, return_ctx)
end

function M.start_add_playlist(items)
    start_add_playlist(items)
end

function M.add_playlist_quick(items)
    add_playlist_quick(items)
end

function M.open_folder_selector()
    picker_ui.open({ title = I18N.select_folder })
end

return M
