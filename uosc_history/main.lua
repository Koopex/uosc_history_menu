-- uosc_history_menu - 入口/组合根（P4c）
-- 只做：读配置 → 建 Store/Data/服务/UI → 注册 mpv 绑定与事件。

local mp = require('mp')
local mp_utils = require('mp.utils')

local script_name = mp.get_script_name()
local script_dir = mp.get_script_directory()
local clock = os.time

local config_mod = require('config')
local config = config_mod.read(script_name)
config.data_path = config_mod.expand_path(config.data_path)
if config.bookmark_path and config.bookmark_path ~= '' then
    config.bookmark_path = config_mod.expand_path(config.bookmark_path)
end

-- 运行时偏好（持久化寄存器由 core.preferences 管理；不再是 config 的字段）
local runtime = { log = true, filter = 'recent', quick_mark = false }

local lang = config.language or 'en'
local ok_i18n, I18N = pcall(require, 'i18n.' .. lang)
if not ok_i18n or type(I18N) ~= 'table' then
    I18N = require('i18n.en')
end

local utils = require('lib.utils')
local clipboard = require('lib.clipboard')
local builder = require('ui.dialogs')
builder.init({ script_name = script_name })
local Playback = require('app.playback')
local IdleResume = require('app.idle_resume')

local uosc = require('infra.uosc')
uosc.init({ mp = mp, utils = mp_utils })

local ids_mod = require('infra.ids')
local store_mod = require('infra.store')
local fs_mod = require('infra.fs')
local prefs_mod = require('core.preferences')
local Data = require('app.data')
local HistoryService = require('app.history_service')
local BookmarkService = require('app.bookmark_service')
local history_ui = require('ui.history_menu')
local bookmark_ui = require('ui.bookmark_menu')
local bookmark_picker = require('ui.bookmark_picker')

local mpv_pid = mp.get_property_number('pid', 0) or 0
local ids = ids_mod.new({ clock = clock, pid = mpv_pid })

local store = nil
local prefs = nil
local data = nil
local history_service = nil
local bookmark_service = nil
local playback = nil
local idle_resume = nil
local resume = nil
local data_loaded = false
local store_error_osd_shown = false
local poll_timer = nil
local poll_timer_saw_menu = false

clipboard.init({ mp = mp, utils = mp_utils })

local function load_file(params)
    if idle_resume then idle_resume:on_load_started() end
    if playback then playback:load(params) end
end

local function load_group(request, plan)
    if idle_resume then idle_resume:on_load_started() end
    if playback then playback:load_group(request, plan) end
end

local function append_playlist(entries)
    if playback then return playback:append_to_playlist(entries) end
    return 0
end

history_ui._load_file = load_file
history_ui._append_playlist = append_playlist
bookmark_ui._load_file = load_file
bookmark_ui._append_playlist = append_playlist

-----------------------------------------------------------------------------
-- 外部合并后刷新当前正开着的历史/收藏菜单（对话框/更多/选择器不动）
-----------------------------------------------------------------------------

local function refresh_open_menu()
    if not (history_service and bookmark_service) then return end
    local ok, err = pcall(function()
        local menu_type, menu_id = uosc.current_menu()
        if menu_type == 'history' then
            if menu_id == 'search_menu' then return end
            local filter = history_service:get_filter()
            local submenu_id = nil
            if type(menu_id) == 'string' and menu_id:sub(1, 10) == 'by_folder.' then
                filter = 'by_folder'; submenu_id = menu_id
            elseif menu_id == 'all' or menu_id == 'recent' or menu_id == 'by_folder' then
                filter = menu_id
            end
            history_ui.update(filter, nil, submenu_id)
        elseif menu_type == 'bookmarks' then
            local sub = nil
            if type(menu_id) == 'string' and menu_id ~= 'bookmarks' then sub = menu_id end
            bookmark_ui.open(true, sub)
        end
    end)
    if not ok then mp.msg.warn('refresh menu failed: ' .. tostring(err)) end
end
history_ui._refresh_open_menu = refresh_open_menu
bookmark_ui._refresh_open_menu = refresh_open_menu

------------------------------------------------------------------------------
-- 外部变更轮询：只在历史/收藏菜单打开时运行；菜单未打开时不做磁盘轮询。
------------------------------------------------------------------------------

local function external_poll_active()
    local menu_type = uosc.current_type()
    return menu_type == 'history' or menu_type == 'bookmarks'
end

local function stop_external_poll_timer()
    if poll_timer then
        local timer = poll_timer
        poll_timer = nil
        poll_timer_saw_menu = false
        pcall(function()
            if timer.kill then timer:kill() elseif mp.cancel_timer then mp.cancel_timer(timer) end
        end)
    end
end

local function ensure_external_poll_timer()
    if poll_timer then return end
    poll_timer_saw_menu = false
    poll_timer = mp.add_periodic_timer(1.0, function()
        if not store then return end
        if not external_poll_active() then
            -- 菜单打开期间构建菜单 props 可能超过 1 秒，此时 uosc 还没把 type 属性写上；
            -- 必须等真实看到过一次打开状态后，才能把“看不到菜单”当作关闭并停掉 timer。
            if poll_timer_saw_menu then stop_external_poll_timer() end
            return
        end
        poll_timer_saw_menu = true
        local ok, err = pcall(function() store:check_external(false) end)
        if not ok then mp.msg.warn('external change check failed: ' .. tostring(err)) end
    end)
end

local function before_menu_open()
    if store then
        local ok, err = pcall(function() store:check_external(true) end)
        if not ok then mp.msg.warn('external change check failed: ' .. tostring(err)) end
    end
    ensure_external_poll_timer()
end

-----------------------------------------------------------------------------
-- 加载数据 / 组合
-----------------------------------------------------------------------------

local function load_data()
    if data_loaded then return end
    data_loaded = true

    prefs = prefs_mod.new({
        ids = ids, now = clock,
        on_change = function() if data then data:touch() end end,
    })
    local fs = fs_mod.new({ mp_utils = mp_utils })
    local function schedule(delay, fn) return mp.add_timeout(delay, fn) end
    local function cancel(token)
        if token then pcall(function() token:kill() end) end
    end
    store = store_mod.new({
        data_path = config.data_path,
        bookmark_path = config.bookmark_path,
        fs = fs, ids = ids, now = clock,
        schedule = schedule, cancel = cancel,
        subprocess = function(req) return mp_utils.subprocess(req) end,
        on_state = function(state)
            if data then data:apply_state(state) end
        end,
        on_error = function(msg)
            mp.msg.error(msg)
            if not store_error_osd_shown then
                store_error_osd_shown = true
                mp.osd_message(I18N.data_write_error or msg, 3)
            end
        end,
    })
    local info = store:open()
    local state = store:get_state()
    prefs:load(state.preferences or {})

    local plog = prefs:get('log'); if plog ~= nil then runtime.log = plog end
    local pfilter = prefs:get('filter'); if pfilter ~= nil then runtime.filter = pfilter end
    local pquick = prefs:get('quick_mark'); if pquick ~= nil then runtime.quick_mark = pquick end

    data = Data.new({
        state = state, store = store, prefs = prefs,
        on_revision = refresh_open_menu,
    })
    history_service = HistoryService.new({
        data = data, ids = ids, now = clock,
        max_entries = config.max_entries or 0, filter = runtime.filter,
    })
    history_service.on_filter_change = function(f)
        runtime.filter = f
        prefs:set('filter', f)
    end
    bookmark_service = BookmarkService.new({ data = data, ids = ids, now = clock })

    playback = Playback.new({
        mp = mp, mp_utils = mp_utils, config = config, runtime = runtime, i18n = I18N,
        history = history_service, utils = utils, script_name = script_name, now = clock,
    })
    idle_resume = IdleResume.new({
        mp = mp,
        resume = function() if resume then resume() end end,
        is_idle = function() return mp.get_property_bool('idle-active', false) end,
    })
    history_ui.init({
        mp = mp, mp_utils = mp_utils, utils = utils, script_name = script_name,
        i18n = I18N, config = config, runtime = runtime,
        history = history_service, bookmarks = bookmark_service, bookmark_ui = bookmark_ui,
        clipboard = clipboard, builder = builder, load_file = load_file, before_open = before_menu_open,
    })
    bookmark_picker.init({
        mp_utils = mp_utils, script_name = script_name, i18n = I18N,
        bookmarks = bookmark_service, builder = builder,
    })
    bookmark_ui.init({
        mp = mp, mp_utils = mp_utils, utils = utils, script_name = script_name,
        i18n = I18N, config = config, runtime = runtime,
        bookmarks = bookmark_service, history = history_service,
        history_ui = history_ui, clipboard = clipboard, builder = builder, picker = bookmark_picker,
        load_file = load_file, load_group = load_group, before_open = before_menu_open,
    })
    history_ui.set_bookmark_ui(bookmark_ui)
    bookmark_ui.set_history_ui(history_ui)
    if history_service:apply_limit() then
        mp.msg.info('history trimmed to max_entries=' .. tostring(config.max_entries))
    end

    for _, w in ipairs(info.warnings or {}) do mp.msg.warn('[store] ' .. tostring(w)) end
    if info.status ~= 'ok' and info.status ~= 'missing' then
        mp.msg.warn('[store] status=' .. tostring(info.status))
    end
    if info.read_only then
        mp.osd_message(I18N.data_read_only or 'History data is read-only (see log)', 4)
    end
    if info.recovered_from == 'bak' then
        mp.osd_message(I18N.data_recovered or 'History recovered from backup', 4)
    end
end

-----------------------------------------------------------------------------
-- 操作处理函数
-----------------------------------------------------------------------------

local function toggle_history() history_ui.toggle() end
local function toggle_bookmarks() bookmark_ui.toggle() end

local function enable_history()
    if runtime.log then
        mp.osd_message(I18N.log_disabled)
        mp.msg.info(I18N.log_disabled)
        runtime.log = false
        if playback then playback:clear_new_entry() end
        if prefs then prefs:set('log', runtime.log) end
    else
        mp.osd_message(I18N.log_enabled)
        mp.msg.info(I18N.log_enabled)
        runtime.log = true
        if playback then playback:capture_current() end
        if prefs then prefs:set('log', runtime.log) end
    end
end

local function clear_history()
    uosc.open_menu(builder.confirm_dialog(I18N.clear_history, I18N.yes, I18N.no, { script_name, 'clear_confirmed_history' }))
end

local function clear_bookmarks()
    uosc.open_menu(builder.confirm_dialog(I18N.clear_bookmarks, I18N.yes, I18N.no, { script_name, 'clear_confirmed_bookmarks' }))
end

local function add_bookmarks()
    if mp.get_property_bool('idle-active', 'false') then return end
    local new_entry = playback and playback:get_new_entry() or nil
    local title, path
    if new_entry and next(new_entry) then
        path = new_entry.path
        if config.use_filename and not new_entry.url then
            _, title = mp_utils.split_path(path)
        else
            title = new_entry.media_title
        end
    else
        path = mp.get_property('path', '')
        if config.use_filename then
            title = mp.get_property('filename', '')
        else
            title = mp.get_property('media-title', '')
        end
    end
    bookmark_ui.start_add_bookmark({ title = title, path = path }, nil)
end

local function add_playlist()
    local count = mp.get_property_number('playlist-count', 0)
    if not count or count < 1 then return end
    local playlist = mp.get_property_native('playlist') or {}
    local items = {}
    for _, entry in ipairs(playlist) do
        if entry and entry.filename and entry.filename ~= '' then
            local title = entry.title
            if not title or title == '' then
                if utils.is_url(entry.filename) then title = entry.filename
                else title = utils.title_from_path(entry.filename) end
            end
            items[#items + 1] = { title = title, path = entry.filename }
        end
    end
    if #items == 0 then return end
    if runtime.quick_mark then bookmark_ui.add_playlist_quick(items)
    else bookmark_ui.start_add_playlist(items) end
end

local function toggle_quick_mark()
    runtime.quick_mark = not runtime.quick_mark
    mp.osd_message(runtime.quick_mark and I18N.quick_mark_enable or I18N.quick_mark_disable)
    if prefs then prefs:set('quick_mark', runtime.quick_mark) end
end

-----------------------------------------------------------------------------
-- 确认回调
-----------------------------------------------------------------------------

local function clear_confirmed_history(json)
    uosc.close_menu()
    local ok, event = pcall(mp_utils.parse_json, json)
    if not ok or type(event) ~= 'table' then return end
    if event.value == 'yes' then
        if history_service then history_service:clear() end
        mp.osd_message(I18N.cleared)
    end
end

local function clear_confirmed_bookmarks(json)
    uosc.close_menu()
    local ok, event = pcall(mp_utils.parse_json, json)
    if not ok or type(event) ~= 'table' then return end
    if event.value == 'yes' then
        if bookmark_service then bookmark_service:clear() end
        mp.osd_message(I18N.cleared)
    end
end

-----------------------------------------------------------------------------
-- 文件生命周期
-----------------------------------------------------------------------------

resume = function()
    local entries = history_service and history_service:entries() or {}
    if #entries > 0 then
        uosc.close_menu()
        local e = entries[1]
        load_file({
            path = e.path,
            pos = utils.apply_restart_threshold(e.pos, e.duration, config.restart_threshold),
            url = e.url, audio_path = e.audio_path, media_title = e.media_title,
            referer = e.referer, source = 'resume',
        })
        mp.set_property('pause', 'no')
    end
end

local function on_file_loaded()
    load_data()
    if playback then playback:on_file_loaded() end
    if idle_resume then idle_resume:on_file_loaded() end
end

local function on_end_file(event)
    if playback then playback:on_end_file() end
    if idle_resume then idle_resume:on_end_file(event.reason) end
end

local function on_unload(hook) if playback then playback:on_unload(hook) end end

local function on_shutdown()
    stop_external_poll_timer()
    if playback then pcall(function() playback:finalize_pending() end) end
    if store then
        local res, err = store:flush_on_shutdown()
        if res ~= 'saved' and res ~= 'clean' then
            mp.msg.warn('[store] shutdown flush: ' .. tostring(res) .. ' ' .. tostring(err or ''))
        end
    end
end

-----------------------------------------------------------------------------
-- 启动 / 绑定
-----------------------------------------------------------------------------

local buttons = {
    { name = 'history', value = { icon = 'history', tooltip = I18N.tooltip,
        command = 'script-binding ' .. script_name .. '/history' } },
    { name = 'bookmarks', value = { icon = 'folder_special', tooltip = I18N.title_bookmarks,
        command = 'script-binding ' .. script_name .. '/bookmarks' } },
    { name = 'add_bookmarks', value = { icon = 'star', tooltip = I18N.bookmark_add,
        command = 'script-binding ' .. script_name .. '/add_bookmarks' } },
    { name = 'add_playlist', value = { icon = 'playlist_add', tooltip = I18N.bookmark_playlist,
        command = 'script-binding ' .. script_name .. '/add_playlist' } },
}

local function startup()
    for _, b in ipairs(buttons) do uosc.set_button(b.name, b.value) end
    load_data()
    if mp.get_property_bool('idle-active', 'false') then
        if idle_resume then idle_resume:start() end
        if config.startup_action == 'menu' then toggle_history()
        elseif config.startup_action == 'resume' then resume() end
    end
end

mp.add_key_binding(nil, 'history', toggle_history)
mp.add_key_binding(nil, 'enable_history', enable_history)
mp.add_key_binding(nil, 'clear_history', clear_history)
mp.add_key_binding(nil, 'bookmarks', toggle_bookmarks)
mp.add_key_binding(nil, 'add_bookmarks', add_bookmarks)
mp.add_key_binding(nil, 'add_playlist', add_playlist)
mp.add_key_binding(nil, 'clear_bookmarks', clear_bookmarks)
mp.add_key_binding(nil, 'toggle_quick_mark', toggle_quick_mark)

mp.register_script_message('clear_confirmed_history', clear_confirmed_history)
mp.register_script_message('clear_confirmed_bookmarks', clear_confirmed_bookmarks)
mp.register_script_message('history_menu_event', function(json) history_ui.handle_event(json) end)
mp.register_script_message('bookmark_menu_event', function(json) bookmark_ui.handle_event(json) end)
mp.register_script_message('bookmark_pick_event', function(json) bookmark_picker.handle_event(json) end)

mp.add_hook('on_unload', 50, on_unload)
mp.register_event('file-loaded', on_file_loaded)
mp.register_event('end-file', on_end_file)
mp.register_event('shutdown', on_shutdown)

startup()
