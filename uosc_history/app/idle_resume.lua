-- 空闲状态按暂停恢复上次播放的控制器（原 main 中的 observe_pause/resume_state 闭包）。
-- 只用回调句柄管理观察者；load 开始/结束时立即 stop，避免劫持下一文件（例如 pause=yes）。

local M = {}

local IdleResume = {}
IdleResume.__index = IdleResume

--- opts: mp, resume (function), is_idle (optional function)
function M.new(opts)
    local self = setmetatable({}, IdleResume)
    self.mp = assert(opts.mp, 'mp required')
    self.resume_cb = assert(opts.resume, 'resume callback required')
    self.is_idle = opts.is_idle or function()
        return self.mp.get_property_bool('idle-active', false)
    end
    self._cb = nil
    self._resumable = false
    return self
end

function IdleResume:is_observing()
    return self._cb ~= nil
end

function IdleResume:start()
    self._resumable = false
    if self._cb then return end
    self._cb = function(_, pause)
        self:_on_pause(pause)
    end
    self.mp.observe_property('pause', 'bool', self._cb)
end

function IdleResume:stop()
    if self._cb then
        local cb = self._cb
        self._cb = nil
        self.mp.unobserve_property(cb)
    end
end

function IdleResume:_on_pause(pause)
    -- idle 状态下任意 pause 属性变化（用户按空格）都恢复上次播放；加载一开始
    -- main 就会调用 stop()，所以下一文件的 pause=yes 不会命中这里。
    if self._resumable and self.is_idle() then
        -- 先摘掉观察者并消费标记，再发 load；即使 resume 同步触发回调也不会二次加载
        self._resumable = false
        self:stop()
        self.resume_cb()
        return
    end
    self._resumable = true
end

function IdleResume:on_file_loaded()
    self:stop()
end

--- 任意新的 load 开始时调用：立刻摘掉观察者（在 mpv 触发 pause=yes 回调之前）。
function IdleResume:on_load_started()
    self:stop()
end

function IdleResume:on_end_file(reason)
    self._resumable = false
    if reason ~= 'error' then self:start() end
end

return M
