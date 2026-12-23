-- 收藏文件夹选择器（P4d 从 bookmark_menu 独立出来）。
-- 菜单/子菜单 id 使用稳定节点 id：pick_folder:<id>；回调消息 bookmark_pick_event。

local M = {}

local I18N, script_name, bookmarks, builder
local mp_utils = require('mp.utils')
local uosc = require('infra.uosc')

local picker = nil
local dialog = nil

function M.init(params)
    I18N = params.i18n
    script_name = params.script_name
    bookmarks = params.bookmarks
    builder = params.builder
    mp_utils = params.mp_utils or mp_utils
    picker = nil
    dialog = nil
end

local function current_pick_folder_from_menu(menu_id)
    if menu_id == 'pick_folder' then return nil end
    return type(menu_id) == 'string' and menu_id:match('^pick_folder:(.+)$') or nil
end

local function top_button(title, value, icon, separator)
    return { title = title, value = value, icon = icon, separator = separator or nil }
end

local function open_picker_props(update, submenu_id)
    local msg = { create = I18N.create_bookmark_folder, add_here = I18N.add_here }
    local filter_query = picker and picker.query or nil
    local function items_for(parent_id)
        local items = {
            top_button(msg.create, { pick_new_folder = true, parent_id = parent_id }, 'create_new_folder'),
            top_button(msg.add_here, { pick_add_here = true, parent_id = parent_id }, 'add', true),
        }
        for _, n in ipairs(bookmarks:children(parent_id)) do
            if n.kind == 'folder' then
                local title = n.title or ''
                local matched = not filter_query or filter_query == '' or title:lower():find(filter_query:lower(), 1, true) ~= nil
                if matched then
                    items[#items + 1] = {
                        id = 'pick_folder:' .. n.id,
                        title = '📁  ' .. title,
                        items = items_for(n.id),
                    }
                end
            end
        end
        return items
    end
    local props = {
        type = 'pick_folder', id = 'pick_folder',
        title = picker and picker.title or I18N.select_folder,
        items = items_for(nil),
        on_search = 'callback', search_debounce = 'submit',
        callback = { script_name, 'bookmark_pick_event' },
    }
    if update then uosc.update_menu(props, submenu_id) else uosc.open_menu(props, submenu_id) end
end

--- opts: { title, on_pick = function(parent_folder_id) ... end }
function M.open(opts)
    picker = opts or {}
    open_picker_props(false, nil)
end

function M.handle_event(json)
    local event = mp_utils.parse_json(json)
    if not event or not event.type then return end
    if event.type == 'activate' then
        local v = event.value or (event.selected_item and event.selected_item.value)
        if type(v) ~= 'table' or not picker then return end
        if v.pick_new_folder then
            dialog = { menu_id = 'pick_create_folder', parent_id = event.menu_id and current_pick_folder_from_menu(event.menu_id) or nil }
            uosc.open_menu(builder.input_dialog(I18N.create_bookmark_folder, I18N.create_folder_tip,
                { script_name, 'bookmark_pick_event' }, 'pick_create_folder'))
        elseif v.pick_add_here then
            local parent_id = event.menu_id and current_pick_folder_from_menu(event.menu_id) or nil
            local on_pick = picker and picker.on_pick
            picker = nil
            if on_pick then on_pick(parent_id) end
        end
    elseif event.type == 'search' then
        if event.menu_id == 'pick_create_folder' then
            if not event.query or event.query == '' or not dialog then return end
            local parent_id = dialog.parent_id
            dialog = nil
            local folder = bookmarks:create_folder(parent_id, event.query)
            if folder then
                picker.query = nil
                open_picker_props(false, 'pick_folder:' .. folder.id)
            end
        elseif picker then
            picker.query = event.query
            open_picker_props(true, event.menu_id)
        end
    end
end

return M
