-- 唯一持久化出口：
--   * 加载状态（missing/ok/corrupt/version_too_new）、备份(.bak)回退、坏档隔离
--   * 本地状态快照 + dirty 防抖 + 跨进程写锁内「重读磁盘 → merge → 安全替换」
--   * 外部变更轮询合入（状态合并，不丢本地未保存修改）
--   * 退出时拿不到锁/写失败的 .pending-<instance>.json 兜底

local fs_mod = require('infra.fs')
local codec = require('infra.codec')
local merge = require('infra.merge')
local lock_mod = require('infra.lock')

local Store = {}
Store.__index = Store

local M = {}

local function noop() end

local function deep_state_copy(state)
    local function cp(t)
        if type(t) ~= 'table' then return t end
        local r = {}
        for k, v in pairs(t) do r[k] = cp(v) end
        return r
    end
    return cp(state)
end

--- opts:
---   data_path (必需), bookmark_path (可选)
---   fs, codec, merge, ids, now
---   schedule(delay_seconds, fn) -> timer token, cancel(token) (可选；无则仅手动 flush)
---   lock (可选已有 Lock 实例), lock_factory (可选)
---   debounce=0.5, lock_ttl=10, retry_delay=0.1
---   export? 不需要：mark_dirty 时直接把最新状态传进来
---   on_state(state, info) 合并/加载到外部状态时回调（apply 到 app，不要在里面再 mark_dirty）
---   log(level, msg)
function M.new(opts)
    opts = opts or {}
    assert(type(opts.data_path) == 'string', 'data_path required')
    local self = setmetatable({}, Store)
    self.data_path = opts.data_path
    self.revision_path = self.data_path .. '.rev'
    self.bookmark_path = (opts.bookmark_path and opts.bookmark_path ~= '') and opts.bookmark_path or nil
    self.fs = opts.fs or fs_mod.new()
    self.codec = opts.codec or codec
    self.merge = opts.merge or merge
    self.ids = opts.ids
    self.now = opts.now or os.time
    self.schedule = opts.schedule
    self.cancel = opts.cancel
    self.on_state = opts.on_state
    self.log = opts.log or noop
    self.debounce = opts.debounce or 0.5
    self.lock_ttl = opts.lock_ttl or 10
    self.retry_delay = opts.retry_delay or 0.1
    self.lock = opts.lock or lock_mod.new({
        lock_path = opts.lock_path or (self.data_path .. '.lock'),
        instance_id = self.ids and self.ids.instance_id or 'instance',
        now = self.now,
        ttl = self.lock_ttl,
        fs = self.fs,
        subprocess = opts.subprocess,
    })
    self.state = codec.empty_state()
    self.dirty = false
    self.revision = 0
    self.read_only = false
    self.status = 'new'
    self.last_fingerprint = nil
    self.last_bookmark_fingerprint = nil
    self.last_meta = nil
    self.last_bookmark_meta = nil
    self.last_revision = nil
    self.meta_poll_count = 0
    self.meta_hash_every = opts.meta_hash_every or 15
    self.warnings = {}
    self.warnings_extra = {}
    self.pending_files = {}
    self.timer = nil
    self.flush_counter = 0
    self.retry_attempt = 0
    self._flushing = false
    self._opened = false
    return self
end

function Store:_ctx()
    return { ids = self.ids, now = self.now }
end

function Store:_info(extra)
    local t = {
        status = self.status,
        read_only = self.read_only,
        dirty = self.dirty,
        revision = self.revision,
        last_fingerprint = self.last_fingerprint,
    }
    if extra then for k, v in pairs(extra) do t[k] = v end end
    return t
end

local function merge_bookmark_parts(state, bm)
    state.bookmark_nodes = bm.bookmark_nodes or {}
    state.bookmark_tombstones = bm.bookmark_tombstones or {}
    return state
end

function Store:_decode_main(content)
    local state, warnings_or_err = self.codec.decode(content, self:_ctx())
    if not state then
        local err = warnings_or_err
        if type(err) == 'string' and err:match('^version_too_new') then
            return nil, 'version_too_new', err
        end
        return nil, 'corrupt', err
    end
    return state, 'ok', warnings_or_err
end

function Store:_decode_bookmark_file(content)
    local bm, warnings_or_err = self.codec.decode_bookmarks_file(content, self:_ctx())
    if not bm then
        local err = warnings_or_err
        if type(err) == 'string' and err:match('^version_too_new') then
            return nil, 'version_too_new', err
        end
        return nil, 'corrupt', err
    end
    return bm, 'ok', warnings_or_err
end

--- 记录/合并 pending 文件（*.pending-<instance>.json）。
function Store:_load_pending(state, dir, warnings)
    local base = fs_mod.basename(self.data_path)
    local names = self.fs:list_dir(dir)
    if not names then return state end
    local prefix = base .. '.pending-'
    local found = {}
    for _, name in ipairs(names) do
        if name:sub(1, #prefix) == prefix and name:sub(-5) == '.json' then
            found[#found + 1] = name
        end
    end
    table.sort(found)
    for _, name in ipairs(found) do
        local path = dir .. '/' .. name
        local content = self.fs:read(path)
        if content then
            local pstate, warnings_or_err = self.codec.decode(content, self:_ctx())
            if pstate then
                state = self.merge.merge_states(state, pstate)
                self.pending_files[#self.pending_files + 1] = path
                if type(warnings_or_err) == 'table' then
                    for _, w in ipairs(warnings_or_err) do warnings[#warnings + 1] = w end
                end
            else
                warnings[#warnings + 1] = 'pending file ' .. name .. ' skipped: ' .. tostring(warnings_or_err)
            end
        end
    end
    return state
end

function Store:_quarantine(path)
    local stamp = os.date('%Y%m%d-%H%M%S', self.now())
    local target = path .. '.corrupt-' .. stamp .. '.json'
    local n = 1
    while self.fs:exists(target) do
        n = n + 1
        target = path .. '.corrupt-' .. stamp .. '-' .. n .. '.json'
    end
    local ok, err = self.fs:rename(path, target)
    if ok then return target end
    return nil, err
end

--- 打开并加载。加载后 self.state 是完整的本地状态（主文件 + 独立收藏文件 + pending 合入）。
--- 返回 info 表：status, read_only, warnings, recovered_from, pending_merged ...
function Store:open()
    self.warnings = {}
    self.pending_files = {}
    self.state = self.codec.empty_state()
    self.read_only = false
    self.dirty = false
    self.last_fingerprint = nil
    self.last_meta = nil
    self.last_bookmark_meta = nil
    self.last_revision = nil
    self.meta_poll_count = 0
    self.warnings_extra = {}
    local recovered_from = nil
    local main_migrated_from = nil
    local dir = fs_mod.dirname(self.data_path)
    if dir == '' then dir = '.' end
    self.fs:ensure_dir(dir)
    local main_content = nil
    if self.fs:exists(self.data_path) then
        local c, rerr = self.fs:read(self.data_path)
        if c == nil then
            self.status = 'read_error'
            self.read_only = true
            self.warnings[#self.warnings + 1] = 'cannot read data file: ' .. tostring(rerr)
        else
            main_content = c
        end
    end
    if self.status == 'new' then
        if main_content == nil then
            self.status = 'missing'
            self.state = self.codec.empty_state()
        else
            local state, kind, detail = self:_decode_main(main_content)
            if state then
                self.status = 'ok'
                main_migrated_from = state._migrated_from
                state._migrated_from = nil
                self.state = state
                self.last_fingerprint = self.fs:hash(main_content)
                if type(detail) == 'table' then
                    for _, w in ipairs(detail) do self.warnings[#self.warnings + 1] = w end
                end
            elseif kind == 'version_too_new' then
                self.status = 'version_too_new'
                self.read_only = true
                self.warnings[#self.warnings + 1] = 'data file version is newer than this plugin: ' .. tostring(detail)
            else
                -- corrupt：隔离坏档，尝试 .bak
                self.status = 'corrupt'
                local quarantined, qerr = self:_quarantine(self.data_path)
                if not quarantined then
                    self.read_only = true
                    self.warnings[#self.warnings + 1] = 'cannot quarantine corrupt data file: ' .. tostring(qerr)
                else
                    self.warnings[#self.warnings + 1] = 'corrupt data file quarantined as ' .. quarantined .. ' (' .. tostring(detail) .. ')'
                end
                local backup_path = self.data_path .. '.bak'
                local bcontent = self.fs:exists(backup_path) and self.fs:read(backup_path) or nil
                if bcontent then
                    local bstate, bkind, bdetail = self:_decode_main(bcontent)
                    if bstate then
                        self.state = bstate
                        recovered_from = 'bak'
                        self.dirty = true
                        self.status = 'ok'
                        self.warnings[#self.warnings + 1] = 'recovered from backup: ' .. backup_path
                        if type(bdetail) == 'table' then
                            for _, w in ipairs(bdetail) do self.warnings[#self.warnings + 1] = w end
                        end
                    else
                        self.warnings[#self.warnings + 1] = 'backup unusable: ' .. tostring(bdetail)
                    end
                end
                if not recovered_from then
                    -- 没有任何可用数据：保持只读告警态，不自动覆盖
                    self.read_only = true
                    self.state = self.codec.empty_state()
                end
            end
        end
    end

    -- 独立收藏文件（若配置了 bookmark_path）
    if not self.read_only and self.bookmark_path then
        local bm_taken = false
        if self.fs:exists(self.bookmark_path) then
            local bc = self.fs:read(self.bookmark_path)
            if bc then
                local bm, bkind, bdetail = self:_decode_bookmark_file(bc)
                if bm then
                    merge_bookmark_parts(self.state, bm)
                    self.last_bookmark_fingerprint = self.fs:hash(bc)
                    if bm._migrated_from then
                        local bvbak = self.bookmark_path .. '.v4.bak'
                        if not self.fs:exists(bvbak) then self.fs:write(bvbak, bc) end
                        self.dirty = true
                    end
                    bm_taken = true
                    if type(bdetail) == 'table' then
                        for _, w in ipairs(bdetail) do self.warnings[#self.warnings + 1] = w end
                    end
                elseif bkind == 'version_too_new' then
                    self.warnings[#self.warnings + 1] = 'bookmark file version too new: ' .. tostring(bdetail)
                    self.read_only = true
                else
                    -- 收藏文件损坏：隔离坏档，尝试 .bak
                    local quarantined, qerr = self:_quarantine(self.bookmark_path)
                    if not quarantined then
                        self.read_only = true
                        self.warnings[#self.warnings + 1] = 'cannot quarantine corrupt bookmark file: ' .. tostring(qerr)
                    else
                        self.warnings[#self.warnings + 1] = 'corrupt bookmark file quarantined as ' .. quarantined .. ' (' .. tostring(bdetail) .. ')'
                    end
                    local bbackup = self.bookmark_path .. '.bak'
                    local bbc = self.fs:exists(bbackup) and self.fs:read(bbackup) or nil
                    if bbc then
                        local bbm, bbkind, bbdetail = self:_decode_bookmark_file(bbc)
                        if bbm then
                            merge_bookmark_parts(self.state, bbm)
                            self.last_bookmark_fingerprint = self.fs:hash(bbc)
                            self.dirty = true
                            bm_taken = true
                            self.warnings[#self.warnings + 1] = 'bookmarks recovered from backup: ' .. bbackup
                        else
                            self.warnings[#self.warnings + 1] = 'bookmark backup unusable: ' .. tostring(bbdetail)
                        end
                    end
                    if not bm_taken and not self.read_only then
                        self.read_only = true
                    end
                end
            end
        end
        if not bm_taken and not self.read_only then
            -- 收藏文件不存在/为空：保留主文件里的 bookmark_* 作为迁移源（首次 flush 会写到独立文件）
            -- 然后校验主文件里是否真有收藏数据；没有则留空。
        end
    end

    if not self.read_only then
        -- 合入本目录里之前退出留下的 pending 文件
        self.state = self:_load_pending(self.state, dir, self.warnings)
        if #self.pending_files > 0 then
            self.dirty = true
            self.warnings[#self.warnings + 1] = 'merged ' .. #self.pending_files .. ' pending file(s) from previous instances'
        end
    end

    self.last_meta = self.fs:meta_fingerprint(self.data_path)
    if self.bookmark_path then self.last_bookmark_meta = self.fs:meta_fingerprint(self.bookmark_path) end
    self.last_revision = self:_read_revision()
    self.revision = self.revision + 1
    self._opened = true
    -- 旧版本文件（v1–v4）整份迁移后：首次写 v5 前留 .v4.bak，并尽快写出 v5 状态。
    if main_migrated_from then
        local backup_v4 = self.data_path .. '.v4.bak'
        if main_content and not self.fs:exists(backup_v4) then
            self.fs:write(backup_v4, main_content)
            self.warnings[#self.warnings + 1] = 'saved pre-migration backup: ' .. backup_v4
        end
        self.dirty = true
    end
    local info = self:_info({ warnings = self.warnings, recovered_from = recovered_from })
    if self.dirty and not self.read_only then
        self:_schedule_flush(self.debounce)
    end
    if self.on_state and (self.dirty or recovered_from or #self.pending_files > 0) then
        -- open 后由 main 自己 apply self.state；这里不强制回调
    end
    return info
end

function Store:get_state()
    return self.state
end

function Store:_schedule_flush(delay)
    if not self.schedule or self.read_only then return end
    if self.timer and self.cancel then self.cancel(self.timer); self.timer = nil end
    local token
    token = self.schedule(delay or self.debounce, function()
        if self.timer == token then self.timer = nil end
        self:flush()
    end)
    self.timer = token
end

--- 本地发生修改：state 必须是完整的 v5 本地状态（含本地墓碑）。
function Store:mark_dirty(state)
    if state then self.state = state end
    self.dirty = true
    self.revision = self.revision + 1
    self.retry_attempt = 0
    if not self.read_only then self:_schedule_flush(self.debounce) end
end

--- 测试/外部合并后由 store 内部更新状态而不置 dirty。
function Store:_adopt_state(state, info)
    self.state = state
    self.revision = self.revision + 1
    if self.on_state then self.on_state(state, info or {}) end
end

function Store:_tmp_path(target)
    self.flush_counter = self.flush_counter + 1
    local short = self.ids and self.ids.short or 'x'
    return target .. '.tmp.' .. short .. '.' .. self.flush_counter
end

function Store:_write_atomic(target, content)
    local tmp = self:_tmp_path(target)
    local ok, err = self.fs:write(tmp, content)
    if not ok then return nil, 'write temp failed: ' .. tostring(err) end
    local rok, rerr = self.fs:replace_file(tmp, target, target .. '.bak')
    if not rok then return nil, 'replace failed: ' .. tostring(rerr) end
    return true
end

--- 极小 revision 侧车文件：每次成功 flush 后写一个唯一 token，供其他实例用一次小读取探测变更。
function Store:_read_revision()
    local content = self.fs:read(self.revision_path)
    if not content then return nil end
    content = content:match('^%s*(.-)%s*$') or ''
    if content == '' then return nil end
    return content
end

function Store:_write_revision(content)
    local token = string.format('%s:%d:%s',
        self.ids and self.ids.instance_id or 'instance',
        self.flush_counter or 0,
        self.fs:hash(content or ''))
    local ok, err = self.fs:write(self.revision_path, token)
    if ok then
        self.last_revision = token
    else
        self.log('error', '[store] revision write failed: ' .. tostring(err))
    end
    return ok, token
end

function Store:_build_merged(disk_state, disk_bm, local_state)
    if self.bookmark_path then
        local local_core = {
            version = 5, preferences = local_state.preferences,
            history_entries = local_state.history_entries,
            history_tombstones = local_state.history_tombstones,
            bookmark_nodes = {}, bookmark_tombstones = {},
        }
        local disk_core = {
            version = 5, preferences = disk_state.preferences,
            history_entries = disk_state.history_entries,
            history_tombstones = disk_state.history_tombstones,
            bookmark_nodes = {}, bookmark_tombstones = {},
        }
        local merged = self.merge.merge_states(disk_core, local_core)
        local bm_local = {
            version = 5, preferences = {},
            history_entries = {}, history_tombstones = {},
            bookmark_nodes = local_state.bookmark_nodes, bookmark_tombstones = local_state.bookmark_tombstones,
        }
        local bm_disk = {
            version = 5, preferences = {},
            history_entries = {}, history_tombstones = {},
            bookmark_nodes = disk_bm and disk_bm.bookmark_nodes or {},
            bookmark_tombstones = disk_bm and disk_bm.bookmark_tombstones or {},
        }
        local merged_bm = self.merge.merge_states(bm_disk, bm_local)
        merged.bookmark_nodes = merged_bm.bookmark_nodes
        merged.bookmark_tombstones = merged_bm.bookmark_tombstones
        return merged
    end
    return self.merge.merge_states(disk_state, local_state)
end

function Store:_read_disk_for_merge()
    local disk_state = self.codec.empty_state()
    local main_content, main_fp
    if self.fs:exists(self.data_path) then
        local c, err = self.fs:read(self.data_path)
        if c == nil then return nil, 'cannot read data file: ' .. tostring(err) end
        main_content = c
        local st, kind, detail = self:_decode_main(c)
        if not st then return nil, 'disk ' .. tostring(kind) .. ': ' .. tostring(detail) end
        disk_state = st
        main_fp = self.fs:hash(c)
    end
    local disk_bm = nil
    local bm_fp
    if self.bookmark_path and self.fs:exists(self.bookmark_path) then
        local c, err = self.fs:read(self.bookmark_path)
        if c == nil then return nil, 'cannot read bookmark file: ' .. tostring(err) end
        local bm, kind, detail = self:_decode_bookmark_file(c)
        if not bm then return nil, 'bookmark disk ' .. tostring(kind) .. ': ' .. tostring(detail) end
        disk_bm = bm
        bm_fp = self.fs:hash(c)
    end
    return disk_state, disk_bm, main_fp, bm_fp
end

function Store:_flush_locked()
    local disk_state, disk_bm, main_fp, bm_fp = self:_read_disk_for_merge()
    if not disk_state then
        return nil, disk_bm -- 失败时第二返回值是错误字符串
    end
    local merged = self:_build_merged(disk_state, disk_bm, self.state)
    local changed = self.codec.encode(merged) ~= self.codec.encode(self.state)
    local main_state = merged
    if self.bookmark_path then
        -- 写收藏文件（成功后才写主文件）
        local bm_content = self.codec.encode_bookmarks_file(merged.bookmark_nodes, merged.bookmark_tombstones)
        local bok, berr = self:_write_atomic(self.bookmark_path, bm_content)
        if not bok then return nil, 'bookmark write failed: ' .. tostring(berr) end
        self.last_bookmark_fingerprint = self.fs:hash(bm_content)
        self.last_bookmark_meta = self.fs:meta_fingerprint(self.bookmark_path)
        main_state = {
            version = 5, preferences = merged.preferences,
            history_entries = merged.history_entries, history_tombstones = merged.history_tombstones,
            bookmark_nodes = {}, bookmark_tombstones = {},
        }
    end
    local content = self.codec.encode(main_state)
    local ok, err = self:_write_atomic(self.data_path, content)
    if not ok then return nil, err end
    self.state = merged
    self.last_fingerprint = self.fs:hash(content)
    self.last_meta = self.fs:meta_fingerprint(self.data_path)
    self:_write_revision(content)
    self.dirty = false
    self.retry_attempt = 0
    self.revision = self.revision + 1
    -- 归档已合入的 pending 文件（主文件成功后）
    for _, p in ipairs(self.pending_files) do
        local applied = p .. '.applied'
        if self.fs:exists(applied) then self.fs:remove(applied) end
        self.fs:rename(p, applied)
    end
    self.pending_files = {}
    if changed and self.on_state then self.on_state(merged, { source = 'flush' }) end
    return true
end

function Store:_note_error(msg)
    self.log('error', '[store] ' .. msg)
    if self.on_error then pcall(self.on_error, msg) end
end

--- 同步尝试一次保存。成功 true；拿不到锁/失败 false, err（dirty 保持，调度重试）。
function Store:flush()
    if self.read_only then return false, 'read_only' end
    if not self.dirty then return true end
    if self._flushing then return false, 'already_flushing' end
    local dir = fs_mod.dirname(self.data_path)
    if dir == '' then dir = '.' end
    self.fs:ensure_dir(dir)
    self._flushing = true
    local locked, reason = self.lock:try_acquire()
    if not locked then
        self._flushing = false
        self:_note_error('flush deferred: lock ' .. tostring(reason))
        self:_schedule_retry()
        return false, 'lock: ' .. tostring(reason)
    end
    local ok, err = self:_flush_locked()
    self.lock:release()
    self._flushing = false
    if not ok then
        self:_note_error('flush failed: ' .. tostring(err))
        self:_schedule_retry()
        return false, err
    end
    return true
end

function Store:_schedule_retry()
    if not self.schedule then return end
    self.retry_attempt = self.retry_attempt + 1
    local delay = self.retry_delay * (2 ^ math.min(self.retry_attempt - 1, 4))
    self:_schedule_flush(delay)
end

--- 轻量轮询（A + revision）：先读极小 `<data>.rev` 侧车文件，再结合 mtime/ctime/size 元数据判断；
--- 只有变化（或强制/兜底）时才读内容哈希；只有内容确实不同才读取/解码/合并。
--- B：仅菜单打开时调度调用；打开菜单时 force_full=true 对齐一次。
--- 返回 true, info 若本地状态因外部变更而变化；否则 false。
function Store:check_external(force_full)
    if self.read_only then return false end
    local rev = self:_read_revision()
    local rev_same = (rev == self.last_revision)
    local meta = self.fs:meta_fingerprint(self.data_path)
    local bmeta = nil
    if self.bookmark_path then bmeta = self.fs:meta_fingerprint(self.bookmark_path) end
    local meta_available = meta ~= nil and (not self.bookmark_path or bmeta ~= nil)
    local meta_same = meta_available and meta == self.last_meta
        and (not self.bookmark_path or bmeta == self.last_bookmark_meta)
    local cheap_unchanged
    if rev ~= nil and rev_same then
        -- revision 匹配且元数据没有变化（若元数据可用）→ 无需读取任何数据文件。
        -- 元数据变化但 revision 未变，可能是旧版实例未写 rev：仍走内容哈希/合并路径。
        cheap_unchanged = (not meta_available) or meta_same
    elseif rev == nil and rev_same then
        -- 双方都没有 revision 侧车（例如旧数据首次升级后尚未 flush）：退回元数据判断。
        cheap_unchanged = meta_available and meta_same
    else
        cheap_unchanged = false
    end
    local must_hash = force_full or not cheap_unchanged
    if not must_hash then
        self.meta_poll_count = self.meta_poll_count + 1
        -- 低频内容哈希兜底，覆盖旧版实例不写 rev、侧车丢失等混合情况。
        if self.meta_poll_count < (self.meta_hash_every or 15) then return false end
        self.meta_poll_count = 0
    else
        self.meta_poll_count = 0
    end

    -- 元数据/revision 变化或强制检查时先只做内容哈希，内容相同就不需要 JSON 解码/merge/encode。
    local fp = self.fs:fingerprint(self.data_path)
    local bmfp = nil
    if self.bookmark_path then bmfp = self.fs:fingerprint(self.bookmark_path) end
    local same_content = (fp == self.last_fingerprint)
        and (not self.bookmark_path or bmfp == self.last_bookmark_fingerprint)
    if same_content then
        self.last_meta = meta
        if self.bookmark_path then self.last_bookmark_meta = bmeta end
        self.last_revision = rev
        return false
    end

    -- 内容确实变了：解码磁盘状态并合并。
    local disk_state, disk_bm, main_fp, bm_fp = self:_read_disk_for_merge()
    if not disk_state then return false end
    self.last_revision = rev
    local merged = self:_build_merged(disk_state, disk_bm, self.state)
    local before = self.codec.encode(self.state)
    local after = self.codec.encode(merged)
    self.last_fingerprint = main_fp
    if self.bookmark_path then self.last_bookmark_fingerprint = bm_fp end
    self.last_meta = self.fs:meta_fingerprint(self.data_path) or meta
    if self.bookmark_path then self.last_bookmark_meta = self.fs:meta_fingerprint(self.bookmark_path) or bmeta end
    if before == after then return false end
    self:_adopt_state(merged, { source = 'external' })
    if self.dirty and not self.read_only then self:_schedule_flush(0) end
    return true
end

--- 同步在退出/关键动作时调用：flush；失败则把本地完整状态写入唯一 pending 文件，下次启动合入。
--- 返回 'saved' | 'pending' | 'clean' | 'failed', err
function Store:flush_on_shutdown()
    if self.timer and self.cancel then self.cancel(self.timer); self.timer = nil end
    if not self.dirty then return 'clean' end
    if not self.read_only then
        local ok, err = self:flush()
        if ok then return 'saved' end
    end
    local dir = fs_mod.dirname(self.data_path)
    if dir == '' then dir = '.' end
    self.fs:ensure_dir(dir)
    local pending = self.data_path .. '.pending-' .. (self.ids and self.ids.instance_id or 'instance') .. '.json'
    local content = self.codec.encode(self.state)
    local ok, err = self.fs:write(pending, content)
    if ok then
        self:_note_error('saved pending state to ' .. pending)
        return 'pending'
    end
    self:_note_error('could not save pending state: ' .. tostring(err))
    return 'failed', err
end

function Store:is_dirty()
    return self.dirty
end

return M
