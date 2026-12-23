-- 菜单回调上下文 registry：菜单项 value 只带 token；处理器用 token 取回上下文。
-- 每个菜单模块持有一个实例；token 一次性使用，菜单关闭/流程完成后 consume/clear。

local M = {}

local Contexts = {}
Contexts.__index = Contexts

function M.new(opts)
    opts = opts or {}
    local self = setmetatable({}, Contexts)
    self.tokens = {}
    self.order = {}
    self.seq = 0
    self.limit = opts.limit or 256
    return self
end

function Contexts:_trim()
    while #self.order > self.limit do
        local oldest = table.remove(self.order, 1)
        self.tokens[oldest] = nil
    end
end

--- 登记一个上下文，返回可放进菜单项 value 的 token。
function Contexts:issue(context)
    self.seq = self.seq + 1
    local token = 'ctx_' .. tostring(self.seq)
    self.tokens[token] = context
    self.order[#self.order + 1] = token
    self:_trim()
    return token
end

function Contexts:get(token)
    if not token then return nil end
    return self.tokens[token]
end

--- 取出并作废 token（一次性）。
function Contexts:consume(token)
    if not token then return nil end
    local ctx = self.tokens[token]
    if ctx then self.tokens[token] = nil end
    return ctx
end

function Contexts:release(token)
    if token then self.tokens[token] = nil end
end

function Contexts:clear()
    self.tokens = {}
    self.order = {}
end

function Contexts:count()
    local n = 0
    for _ in pairs(self.tokens) do n = n + 1 end
    return n
end

return M
