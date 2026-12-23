-- 运行时偏好的 LWW 寄存器：值 + updated_at/updated_seq/updated_by。
-- 存储里的 preferences 与当前会话的 config 分离：外部合并只更新寄存器，不强行改本实例当前设置。

local M = {}
local Prefs = {}
Prefs.__index = Prefs

local function copy(t)
    if type(t) ~= 'table' then return t end
    local r = {}
    for k, v in pairs(t) do r[k] = copy(v) end
    return r
end

function M.new(opts)
    opts = opts or {}
    local self = setmetatable({}, Prefs)
    self.registers = {}
    self.ids = opts.ids
    self.now = opts.now or os.time
    self.on_change = opts.on_change
    return self
end

function Prefs:load(registers)
    self.registers = copy(registers or {})
end

function Prefs:get(key)
    local reg = self.registers[key]
    if reg ~= nil then return reg.value end
    return nil
end

function Prefs:set(key, value)
    local stamp = self.ids:stamp(self.now())
    self.registers[key] = {
        value = value,
        updated_at = stamp.updated_at,
        updated_seq = stamp.updated_seq,
        updated_by = stamp.updated_by,
    }
    if self.on_change then self.on_change() end
end

function Prefs:export()
    return copy(self.registers)
end

--- 外部状态合并后的寄存器（不触发 on_change，也不改调用方的 config 当前值）。
function Prefs:merge_external(registers)
    self.registers = copy(registers or {})
end

return M
