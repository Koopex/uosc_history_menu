-- 播放会话（P5）：取代 core/tracker.lua 的布尔标志。
-- source 枚举显式记录「为什么加载这个文件」，所有回调都校验当前 session。

local text = require('domain.text')
local paths = require('domain.paths')
local progress = require('domain.progress')
local resume_policy = require('domain.resume')
local uosc = require('infra.uosc')

local M = {}

local Playback = {}
Playback.__index = Playback

local PROMPT_SOURCES = {
    user_open = true,
    playlist_auto = true,
}

--- opts: mp, mp_utils, config, runtime, i18n, history(service), utils(our lib/utils), script_name
function M.new(opts)
    local self = setmetatable({}, Playback)
    self.mp = assert(opts.mp, 'mp required')
    self.mp_utils = assert(opts.mp_utils, 'mp_utils required')
    self.config = opts.config or {}
    self.runtime = opts.runtime or { log = true }
    self.i18n = opts.i18n or {}
    self.history = assert(opts.history, 'history service required')
    self.utils = opts.utils or {}
    self.script_name = opts.script_name or self.mp.get_script_name()
    self.now = opts.now or os.time

    self.seq = 0
    self.state = 'idle'       -- idle | loading | loaded
    self.entry = nil          -- 当前 playing 记录（v5 record）
    self.source = nil
    self.captured_pos = nil
    self.pending_request = nil
    self.resume_prompt_used = false -- 每个 mpv 会话只提示一次
    return self
end

function Playback:_reset_session()
    self.entry = nil
    self.captured_pos = nil
    self.source = nil
    self.state = 'idle'
end

function Playback:get_new_entry()
    return self.entry
end

function Playback:_build_options(request)
    local opts = {}
    if request.pos ~= nil then opts[#opts + 1] = 'start=' .. request.pos end
    if request.media_title and request.media_title ~= '' then
        local opt = self.utils.loadfile_title_option(request.media_title)
        if opt then opts[#opts + 1] = opt end
    end
    if request.audio_path then
        opts[#opts + 1] = 'audio-files=' .. self.utils.loadfile_value_option(request.audio_path)
    end
    if request.referer and request.referer ~= '' then
        -- mpv 的 HTTP Referer 选项名是 --referrer；通过 per-file 选项仅对本次加载生效
        opts[#opts + 1] = 'referrer=' .. self.utils.loadfile_value_option(request.referer)
    end
    return table.concat(opts, ',')
end

--- 显式加载入口：request.source 决定是否跳过同文件夹续播提示等策略。
function Playback:load(request)
    request = request or {}
    local source = request.source
    if not source then
        if request.auto_next then source = 'resume_next' else source = 'history' end
    end
    self.seq = self.seq + 1
    self.pending_request = {
        seq = self.seq, source = source,
        path = request.path, pos = request.pos, media_title = request.media_title,
        audio_path = request.audio_path, url = request.url, auto_next = request.auto_next,
        referer = request.referer,
    }
    local cmd = { 'loadfile', request.path, 'replace', -1 }
    local optstr = self:_build_options(request)
    if optstr ~= '' then cmd[5] = optstr end
    self.mp.command_native(cmd)
end

--- 分组连播：点击项用 load 进入队列；before 项先按逆序 append-play 再 playlist-move 到开头。
--- plan = { after = {node...}, before = {node...}, total = N }，节点为 bookmark_service 产出的 v5 leaf。
function Playback:load_group(request, plan)
    request = request or {}
    request.source = 'group_play'
    self:load(request)
    local function append_entry(node)
        local opts = { 'start=0' }
        local opt = self.utils.loadfile_title_option(node.title or '')
        if opt then opts[#opts + 1] = opt end
        self.mp.commandv('loadfile', node.path, 'append-play', -1, table.concat(opts, ','))
    end
    for _, node in ipairs(plan.after or {}) do append_entry(node) end
    for i = #(plan.before or {}), 1, -1 do append_entry(plan.before[i]) end
    for i = 1, #(plan.before or {}) do
        self.mp.commandv('playlist-move', tostring(plan.total - 1), tostring(i - 1))
    end
end

--- 把一组条目追加到当前播放列表（history/bookmark 的“加入播放列表”动作）。
--- entries: { { path=..., title=... }, ... }；返回实际追加数（按 path 去重）。
function Playback:append_to_playlist(entries)
    local seen, count = {}, 0
    for _, item in ipairs(entries or {}) do
        local path = item.path
        if path and path ~= '' and not seen[path] then
            seen[path] = true
            local cmd = { 'loadfile', path, 'append', -1 }
            local title = item.title
            if not title or title == '' then title = self.utils.title_from_path(path) end
            local opt = self.utils.loadfile_title_option(title)
            if opt then cmd[5] = opt end
            self.mp.command_native(cmd)
            count = count + 1
        end
    end
    return count
end

-----------------------------------------------------------------------------
-- URL 元数据 / 直播启发式
-----------------------------------------------------------------------------

function Playback:_handle_url(draft)
    draft.url = true
    draft.play_url = draft.path
    local headers = self.mp.get_property('options/http-header-fields', '')
    local parsed = text.parse_http_headers(headers)
    if parsed.referer then draft.referer = parsed.referer end
    if not parsed.referer then
        for _, track in ipairs(self.mp.get_property_native('track-list') or {}) do
            if track.type == 'audio' and track.external then
                draft.audio_path = track['external-filename']
            end
        end
    end
    -- 直播启发式：3 秒内 duration 第二次通知（见 domain.progress.classify_live）
    local notifications, first_at = 0, nil
    local function current()
        return self.entry or draft
    end
    local function ob_duration(_, d)
        notifications = notifications + 1
        if first_at == nil then first_at = self.now() end
        local elapsed = self.now() - first_at
        if d ~= nil and progress.classify_live(notifications, elapsed, 3) then
            current().live = true
            self.mp.unobserve_property(ob_duration)
        elseif notifications >= 2 or elapsed > 3 then
            self.mp.unobserve_property(ob_duration)
        end
        if notifications == 1 then
            self.mp.add_timeout(3, function() self.mp.unobserve_property(ob_duration) end)
        end
    end
    self.mp.observe_property('duration', 'number', ob_duration)
end

-----------------------------------------------------------------------------
-- 同文件夹续播策略（纯逻辑 + 少量 UI）
-----------------------------------------------------------------------------

local function entry_hint(entry, i18n, utils)
    return progress.entry_hint(entry, i18n, utils and utils.format_time or text.format_time)
end

function Playback:_build_next_target(next_path)
    local _, next_name = self.mp_utils.split_path(next_path)
    local next_item
    for _, e in ipairs(self.history:entries()) do
        if e.path == next_path then next_item = e; break end
    end
    return {
        path = next_path, media_title = next_name, pos = 0,
        duration = next_item and next_item.duration, url = false, audio_path = nil,
    }
end

function Playback:_show_resume_menu(target, target_hint, target_is_next, draft)
    uosc.open_menu({
        title = self.i18n.resume_in_folder,
        selected_index = 1,
        items = {
            {
                title = target.media_title, hint = target_hint, active = true, icon = 'history',
                value = {
                    path = target.path, pos = target.pos, duration = target.duration,
                    url = target.url, audio_path = target.audio_path,
                    media_title = target.media_title, auto_next = target_is_next,
                },
            },
            {
                title = draft.media_title or '', hint = self.i18n.now,
                muted = true, selectable = false, icon = '', italic = true,
            },
        },
        callback = { self.script_name, 'history_menu_event' },
    })
end

function Playback:_find_next_in_folder(entry, draft)
    if not entry or not entry.path or entry.url then return nil, false end
    local dir_path, name = self.mp_utils.split_path(entry.path)
    if dir_path == '' or dir_path == '.' then return nil, false end
    local names = self.mp_utils.readdir(dir_path, 'files')
    if not names then return nil, false end
    local nxt, found = resume_policy.find_next_file(names, name)
    if not found then return nil, false end
    if not nxt then return nil, true end
    local nxt_path = dir_path .. nxt
    if paths.same_path(nxt_path, draft.path) then return nil, true end
    return nxt_path, true
end

function Playback:_offer_resume_next(entry, draft)
    local next_path, found = self:_find_next_in_folder(entry, draft)
    if next_path then
        self:_show_resume_menu(self:_build_next_target(next_path), self.i18n.from_start, true, draft)
        return
    end
    if found then return end
    if not paths.same_path(entry.path, draft.path) then
        self:_show_resume_menu(entry, entry_hint(entry, self.i18n, self.utils), false, draft)
    end
end

function Playback:_check_resume_in_folder(draft)
    if self.config.resume_in_folder ~= true then return end
    local new_upper = self.utils.get_folder_info(draft.path, self.mp_utils)
    local candidate = resume_policy.choose_candidate(
        self.history:entries(), draft.path, new_upper,
        function(p) return self.utils.get_folder_info(p, self.mp_utils) end,
        self.config.restart_threshold or 90
    )
    if not candidate then return end
    if candidate.kind == 'next' then
        self:_offer_resume_next(candidate.entry, draft)
    elseif candidate.kind == 'restore' then
        self:_show_resume_menu(candidate.entry, entry_hint(candidate.entry, self.i18n, self.utils), false, draft)
    end
end

-----------------------------------------------------------------------------
-- mpv 生命周期
-----------------------------------------------------------------------------

function Playback:on_file_loaded()
    local request = self.pending_request
    self.pending_request = nil
    self.seq = self.seq + 1
    local source = request and request.source or 'playlist_auto'
    self.source = source
    self.captured_pos = nil
    self.entry = nil
    self.state = 'loaded'

    if not self.runtime.log then return end
    local draft = {
        media_title = self.mp.get_property('media-title', ''),
        datetime = os.date('%Y/%m/%d  %H:%M'),
        path = self.mp.get_property('path', ''),
        duration = math.floor(self.mp.get_property_number('duration', 0)),
    }
    if self.utils.is_url(draft.path) then self:_handle_url(draft) end

    -- 续播提示只对 user_open / playlist_auto 生效，每个 mpv 会话一次；在写入当前 playing 记录之前查历史
    if PROMPT_SOURCES[source] and self.config.resume_in_folder and not self.resume_prompt_used then
        self.resume_prompt_used = true
        self:_check_resume_in_folder(draft)
    end

    if draft.path and draft.path ~= '' then
        local rec = self.history:open_playing(draft)
        if rec then self.entry = rec end
    end
end

function Playback:capture_current()
    if not self.runtime.log then return end
    if self.entry then return end
    if self.mp.get_property_bool('idle-active', 'false') then return end
    self.pending_request = { seq = self.seq + 1, source = 'capture_current' }
    self:on_file_loaded()
end

function Playback:on_unload()
    if not self.entry then return end
    local pos = self.mp.get_property_number('time-pos', 0)
    self.captured_pos = progress.on_unload_pos(pos)
end

function Playback:on_end_file()
    local entry = self.entry
    self.entry = nil
    if not self.runtime.log then
        if entry and entry.id then self.history:discard(entry.id) end
        self.captured_pos = nil
        self.source = nil
        self.state = 'idle'
        return
    end
    if entry and entry.id then
        local duration = entry.duration or 0
        if duration <= 0 then
            local d = self.mp.get_property_number('duration', 0)
            if d and d > 0 then duration = math.floor(d) end
        end
        local title = self.mp.get_property('media-title', entry.media_title or '')
        if not title or title == '' then title = entry.media_title end
        self.history:finalize(entry.id, {
            pos = self.captured_pos or 0,
            duration = duration,
            media_title = title,
            url = entry.url,
            live = entry.live,
            audio_path = entry.audio_path,
            referer = entry.referer,
            ended_at = self.now(),
        })
    end
    self.captured_pos = nil
    self.source = nil
    self.state = 'idle'
end

function Playback:clear_new_entry()
    if self.entry and self.entry.id then
        self.history:discard(self.entry.id)
    end
    self:_reset_session()
end

function Playback:finalize_pending()
    if not (self.entry and self.entry.id) then return end
    if self.captured_pos == nil then return end
    local entry = self.entry
    local duration = entry.duration or 0
    if duration <= 0 then
        local d = self.mp.get_property_number('duration', 0)
        if d and d > 0 then duration = math.floor(d) end
    end
    self.history:finalize(entry.id, {
        pos = self.captured_pos, duration = duration, media_title = entry.media_title,
        url = entry.url, live = entry.live, audio_path = entry.audio_path, referer = entry.referer,
    })
    self:_reset_session()
end

return M
