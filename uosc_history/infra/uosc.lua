-- uosc 菜单协议网关：集中所有 script-message-to uosc 命令与 user-data/uosc/menu/* 读取。
-- 其它模块不直接出现 uosc 协议字面量。

local M = {}

local mp, utils

function M.init(params)
    mp = params.mp
    utils = params.utils
end

local function send(...)
    mp.commandv('script-message-to', 'uosc', ...)
end

function M.open_menu(props, submenu_id)
    local json = utils.format_json(props)
    if submenu_id ~= nil then
        send('open-menu', json, submenu_id)
    else
        send('open-menu', json)
    end
end

function M.update_menu(props, submenu_id)
    local json = utils.format_json(props)
    if submenu_id ~= nil then
        send('update-menu', json, submenu_id)
    else
        send('update-menu', json)
    end
end

function M.close_menu()
    send('close-menu')
end

function M.select_menu_item(menu, index, submenu_id)
    if submenu_id ~= nil then
        send('select-menu-item', menu, tostring(index), submenu_id)
    else
        send('select-menu-item', menu, tostring(index))
    end
end

function M.set_button(name, value)
    send('set-button', name, utils.format_json(value))
end

function M.current_type()
    return mp.get_property_native('user-data/uosc/menu/type')
end

function M.current_id()
    return mp.get_property_native('user-data/uosc/menu/id')
end

function M.current_menu()
    return M.current_type(), M.current_id()
end

return M
