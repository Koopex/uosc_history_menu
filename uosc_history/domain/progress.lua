-- 纯进度/提示工具：重播阈值、卸载位置折算、条目 hint。

local text = require('domain.text')

local M = {}

M.RESUME_BACKTRACK_SECONDS = 3

--- 结束时根据 time-pos 折算恢复位置（与原 tracker 语义一致：>=3 秒时少回退 3 秒，否则 0）。
function M.on_unload_pos(pos)
    pos = tonumber(pos) or 0
    if pos >= M.RESUME_BACKTRACK_SECONDS then
        return math.floor(pos - M.RESUME_BACKTRACK_SECONDS)
    end
    return 0
end

function M.apply_restart_threshold(pos, duration, threshold)
    return text.apply_restart_threshold(pos, duration, threshold)
end

function M.entry_hint(entry, labels, format_time_fn)
    labels = labels or {}
    format_time_fn = format_time_fn or text.format_time
    if entry.status == 'playing' then
        return labels.playing or 'Playing'
    end
    if entry.live then
        return labels.live or 'Live'
    end
    if entry.duration and entry.duration > 0 then
        local played = entry.pos or 0
        return format_time_fn(played) .. ' / ' .. format_time_fn(entry.duration)
    end
    return ''
end

--- 直播启发式：mpv 在 3 秒内对 duration 发出第二次通知，仅说明这可能是动态时长流；
--- 该判断只用于 live 字段提示，不影响加载/结束/进度定稿的正确性。
function M.classify_live(notification_count, elapsed_seconds, window_seconds)
    window_seconds = window_seconds or 3
    return (tonumber(notification_count) or 0) >= 2
        and (tonumber(elapsed_seconds) or math.huge) <= window_seconds
end

return M
