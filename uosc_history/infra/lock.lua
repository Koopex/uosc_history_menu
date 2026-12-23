-- 跨进程写锁（仅保护很短的“读盘 → 合并 → 写盘”临界区）。
-- Windows：写唯一临时锁文件后 os.rename(tmp, lock)；目标存在时 rename 失败 = 原子“仅当不存在才创建”。
-- POSIX：对同名目录做原子 mkdir；owner 信息写在其内的 owner 文件。
-- 两种方式都带 owner token，release 只删自己的锁；超过 TTL 的锁可被安全回收（先 rename 成唯一 stale 名）。

local M = {}

local Lock = {}
Lock.__index = Lock

local function parse_owner(content)
    if type(content) ~= 'string' then return nil end
    local instance, at, nonce = content:match('^([^:\r\n]+):(%d+):([^\r\n]+)')
    if not instance then return nil end
    return { instance_id = instance, acquired_at = tonumber(at) or 0, nonce = nonce }
end

--- opts: lock_path, instance_id, now, ttl, fs, subprocess, platform
function M.new(opts)
    opts = opts or {}
    local self = setmetatable({}, Lock)
    self.lock_path = opts.lock_path
    self.instance_id = opts.instance_id or 'instance'
    self.now = opts.now or os.time
    self.ttl = opts.ttl or 10
    self.fs = opts.fs
    self.subprocess = opts.subprocess
    self.platform = opts.platform
        or (package.config:sub(1, 1) == '\\' and 'windows' or 'posix')
    self.is_windows = self.platform == 'windows'
    self.counter = 0
    self.held = false
    self.held_token = nil
    return self
end

function Lock:_next_nonce()
    self.counter = self.counter + 1
    return tostring(self.now()) .. '_' .. tostring(self.counter)
end

--- 读取当前锁的 owner token；不存在/不可读返回 nil, raw。
function Lock:owner()
    local path = self.is_windows and self.lock_path or (self.lock_path .. '/owner')
    if not self.fs:exists(path) then return nil end
    local content = self.fs:read(path)
    return parse_owner(content), content
end

function Lock:_is_stale(owner)
    if not owner then return false end
    return (self.now() - (owner.acquired_at or 0)) >= self.ttl
end

function Lock:_reclaim_stale()
    local owner = self:owner()
    if not owner or not self:_is_stale(owner) then return false end
    local grave = self.lock_path .. '.stale.' .. self.instance_id .. '.' .. self:_next_nonce()
    local ok = self.fs:rename(self.lock_path, grave)
    if not ok then return false end
    if self.is_windows then
        self.fs:remove(grave)
    else
        self.fs:remove(grave .. '/owner')
        self.fs:remove(grave)
    end
    return true
end

function Lock:_try_windows()
    local tmp = self.lock_path .. '.tmp.' .. self.instance_id .. '.' .. self:_next_nonce()
    local token = self.instance_id .. ':' .. tostring(self.now()) .. ':' .. self:_next_nonce()
    local ok = self.fs:write(tmp, token)
    if not ok then return false, 'cannot write lock temp' end
    local renamed = os.rename(tmp, self.lock_path)
    if renamed then
        self.held = true
        self.held_token = token
        return true
    end
    self.fs:remove(tmp)
    return false, 'busy'
end

function Lock:_try_posix()
    if not self.subprocess then return false, 'no subprocess port for POSIX lock' end
    local res = self.subprocess({ args = { 'mkdir', self.lock_path }, cancellable = false })
    if res and res.status == 0 then
        local token = self.instance_id .. ':' .. tostring(self.now()) .. ':' .. self:_next_nonce()
        local ok = self.fs:write(self.lock_path .. '/owner', token)
        if not ok then
            os.remove(self.lock_path)
            return false, 'cannot write lock owner'
        end
        self.held = true
        self.held_token = token
        return true
    end
    return false, 'busy'
end

--- 尝试获取锁；不等待。成功返回 true；被占/错误返回 false, reason。
function Lock:try_acquire()
    if self.held then return true end
    for _ = 1, 3 do
        local ok, reason
        if self.is_windows then ok, reason = self:_try_windows()
        else ok, reason = self:_try_posix() end
        if ok then return true end
        if reason ~= 'busy' then return false, reason end
        local owner = self:owner()
        if not owner then
            -- 锁刚被释放/内容暂不可读：再试一次
        elseif self:_is_stale(owner) then
            self:_reclaim_stale()
        else
            return false, 'busy'
        end
    end
    return false, 'busy'
end

--- 释放自己持有的锁；不删别人的锁。
function Lock:release()
    if not self.held then return true end
    self.held = false
    local token = self.held_token
    self.held_token = nil
    if self.is_windows then
        local content = self.fs:exists(self.lock_path) and self.fs:read(self.lock_path) or nil
        if content == token then
            self.fs:remove(self.lock_path)
        end
    else
        local owner_path = self.lock_path .. '/owner'
        local content = self.fs:exists(owner_path) and self.fs:read(owner_path) or nil
        if content == token then
            self.fs:remove(owner_path)
            os.remove(self.lock_path)
        end
    end
    return true
end

--- 调试/测试用：强制设置锁文件内容（不经过获取流程）。
function Lock:force_lock(owner_content)
    self.fs:write(self.is_windows and self.lock_path or (self.lock_path .. '/owner'), owner_content)
end

return M
