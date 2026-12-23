-- 文件系统适配：读写、内容指纹、安全替换（临时文件 → 目标转 .bak → 换入）、目录创建、目录列举。
-- 生产环境注入 mp.utils；纯 Lua 测试可只给目录/读取/哈希等能力。

local M = {}

local FS = {}
FS.__index = FS

function M.new(opts)
    opts = opts or {}
    local self = setmetatable({}, FS)
    self.mp_utils = opts.mp_utils
    self.platform = opts.platform
        or (package.config:sub(1, 1) == '\\' and 'windows' or 'posix')
    self.is_windows = self.platform == 'windows'
    self._dir_exists_fn = opts.dir_exists
    self._mkdir_fn = opts.mkdir
    self._list_dir_fn = opts.list_dir
    self._known_dirs = {}
    return self
end

function M.dirname(path)
    return path:match('^(.*)[/\\][^/\\]+$') or ''
end

function M.basename(path)
    return path:match('([^/\\]+)$') or path
end

function FS:hash(s)
    local h = 5381
    for i = 1, #s do
        h = (h * 33 + string.byte(s, i)) % 4294967296
    end
    return string.format('%08x', h)
end

--- 返回文件内容；文件不存在/读失败返回 nil, err。
function FS:read(path)
    local f, err = io.open(path, 'rb')
    if not f then return nil, err end
    local content = f:read('*a')
    f:close()
    if content == nil then return nil, 'read failed' end
    return content
end

function FS:exists(path)
    local f = io.open(path, 'rb')
    if f then f:close(); return true end
    return false
end

--- 内容指纹（读文件并哈希）。不存在或读失败返回 nil。
function FS:fingerprint(path)
    local content, err = self:read(path)
    if content == nil then return nil, err end
    return self:hash(content)
end

--- 轻量元数据指纹（mtime/ctime/size），供 Store 轮询先做廉价变更判断。
--- 返回 'missing' 表示文件不存在；返回 nil 表示当前环境没有可用的 stat 能力（调用方退回内容哈希）。
function FS:meta_fingerprint(path)
    if not (self.mp_utils and self.mp_utils.file_info) then return nil end
    local info = self.mp_utils.file_info(path)
    if not info then return 'missing' end
    return tostring(info.mtime or '') .. ':' .. tostring(info.ctime or '')
        .. ':' .. tostring(info.size or '')
end

--- 写普通文件（调用方负责保证目标唯一，如临时文件）。返回 true 或 nil, err。
function FS:write(path, content)
    local f, err = io.open(path, 'wb')
    if not f then return nil, err end
    local ok, werr = f:write(content)
    local cok, cerr = f:close()
    if not ok then return nil, werr end
    if not cok then return nil, cerr end
    return true
end

function FS:remove(path)
    local ok, err = os.remove(path)
    if ok then return true end
    return nil, err
end

--- 仅当目标不存在时的原子改名尝试。返回 true 或 nil, err。
function FS:rename(from, to)
    local ok, err = os.rename(from, to)
    if ok then return true end
    return nil, err
end

function FS:dir_exists(dir)
    if self._known_dirs[dir] then return true end
    local exists
    if self._dir_exists_fn then
        exists = self._dir_exists_fn(dir)
    elseif self.mp_utils and self.mp_utils.file_info then
        local info = self.mp_utils.file_info(dir)
        exists = info and info.is_dir or false
    else
        -- 没有判定手段时不冒险启动子进程；生产环境 mp_utils 始终存在。
        exists = true
    end
    if exists then self._known_dirs[dir] = true end
    return exists
end

function FS:mkdir(dir)
    if self._mkdir_fn then return self._mkdir_fn(dir) end
    if not (self.mp_utils and self.mp_utils.subprocess) then
        return nil, 'no subprocess port for mkdir'
    end
    local res
    if self.is_windows then
        -- 路径通过 stdin 传入 PowerShell 脚本，不拼进命令源码。
        local script = '$p=[Console]::In.ReadLine(); if ($p -and -not (Test-Path -LiteralPath $p)) { New-Item -ItemType Directory -Force -LiteralPath $p | Out-Null }'
        res = self.mp_utils.subprocess({
            args = { 'powershell', '-NoProfile', '-NonInteractive', '-Command', script },
            stdin_data = dir,
            cancellable = false,
            capture_stdout = true,
        })
    else
        res = self.mp_utils.subprocess({
            args = { 'mkdir', '-p', dir },
            cancellable = false,
            capture_stdout = true,
        })
    end
    if res and res.status == 0 then return true end
    return nil, 'mkdir failed: ' .. tostring(res and res.error_string or 'unknown')
end

function FS:ensure_dir(dir)
    if not dir or dir == '' then return true end
    if self:dir_exists(dir) then return true end
    local ok, err = self:mkdir(dir)
    if not ok then return nil, err end
    self._known_dirs[dir] = true
    return true
end

function FS:list_dir(dir)
    if self._list_dir_fn then return self._list_dir_fn(dir) end
    if self.mp_utils and self.mp_utils.readdir then
        local names, err = self.mp_utils.readdir(dir, 'files')
        if not names then return nil, err end
        return names
    end
    -- 纯 Lua 回退（只用在使用测试运行器/无 mpv 的场合）。
    local cmd
    if self.is_windows then
        cmd = 'dir /b /a-d "' .. dir .. '" 2>nul'
    else
        cmd = "ls -1A " .. "'" .. dir:gsub("'", "'\\''") .. "'" .. " 2>/dev/null"
    end
    local p = io.popen(cmd, 'r')
    if not p then return nil, 'popen failed' end
    local names = {}
    for line in p:lines() do
        if line ~= '' then names[#names + 1] = line end
    end
    p:close()
    return names
end

--- 安全替换：target 存在则先 target→backup，再 tmp→target；失败尽量恢复 backup。
--- 调用方需保证 tmp_path 与 target 同目录（同卷）。
function FS:replace_file(tmp_path, target, backup_path)
    if not self:exists(target) then
        local ok, err = os.rename(tmp_path, target)
        if ok then return true end
        return nil, 'rename failed: ' .. tostring(err)
    end
    if backup_path then
        if self:exists(backup_path) then
            local ok, err = os.remove(backup_path)
            if not ok then return nil, 'backup remove failed: ' .. tostring(err) end
        end
        local ok, err = os.rename(target, backup_path)
        if not ok then return nil, 'backup rename failed: ' .. tostring(err) end
        local ok2, err2 = os.rename(tmp_path, target)
        if not ok2 then
            os.rename(backup_path, target)
            return nil, 'replace rename failed: ' .. tostring(err2)
        end
        return true
    else
        local ok, err = os.remove(target)
        if not ok then return nil, 'remove target failed: ' .. tostring(err) end
        local ok2, err2 = os.rename(tmp_path, target)
        if not ok2 then return nil, 'replace rename failed: ' .. tostring(err2) end
        return true
    end
end

return M
