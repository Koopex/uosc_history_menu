-- 稳定 id、实例身份与合并用时间戳/序号。
-- 只在这里接触 math.random；其它模块通过注入的 ids 对象获取 id 与 stamp。

local M = {}

local function hex(n, digits)
    return string.format('%0' .. digits .. 'x', n % (16 ^ digits))
end

local function seed_once(pid)
    local addr = tostring({}):match('(%x+)$') or '0'
    local salt = os.time() + math.floor((os.clock() % 1) * 1000000)
        + (tonumber(addr, 16) or 0) % 1000003 + (tonumber(pid) or 0) * 7919
    math.randomseed(salt)
end

local Instance = {}
Instance.__index = Instance

--- opts: instance_id, short, clock, random, seq, seed, pid（并发 mpv 进程唯一身份；同秒启动也不会撞名）
function M.new(opts)
    opts = opts or {}
    if not opts.instance_id and opts.seed ~= false then seed_once(opts.pid) end
    local self = setmetatable({}, Instance)
    self.clock = opts.clock or os.time
    self.random = opts.random or math.random
    self.seq = opts.seq or 0
    if opts.instance_id then
        self.instance_id = opts.instance_id
    else
        local r = ''
        for _ = 1, 8 do r = r .. hex(math.floor(self.random() * 16), 1) end
        local pid_part = (opts.pid and tonumber(opts.pid) and opts.pid ~= 0) and ('_' .. tostring(opts.pid)) or ''
        self.instance_id = string.format('inst_%d_%s%s', self.clock(), r, pid_part)
    end
    if opts.short then
        self.short = opts.short
    elseif opts.pid and tonumber(opts.pid) and opts.pid ~= 0 then
        self.short = string.format('%06x', opts.pid % 0x1000000)
    else
        self.short = self.instance_id:sub(-6)
    end
    if not self.short:match('^[%w]+$') then
        self.short = hex(math.floor(self.random() * 0xFFFFFF), 6)
    end
    return self
end

function Instance:next_seq()
    self.seq = self.seq + 1
    return self.seq
end

--- 生成一个由本实例保证唯一的 id：h_<short>_<9位序号> / b_... / op_...
function Instance:new_id(prefix)
    local s = self:next_seq()
    return string.format('%s_%s_%09d', prefix, self.short, s)
end

--- 生成记录/节点更新时的合并元数据（同时消费一个实例序号）。
function Instance:stamp(now)
    return {
        updated_at = now or self.clock(),
        updated_seq = self:next_seq(),
        updated_by = self.instance_id,
    }
end

function Instance:now()
    return self.clock()
end

function Instance:token()
    return string.format('%s:%d', self.instance_id, self:next_seq())
end

return M
