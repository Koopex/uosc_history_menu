-- 纯历史记录领域操作（不依赖 mp/io/uosc；不修改输入数组/记录）。
-- 记录形态见 infra/codec 的 v5 history_entries。

local M = {}

local function copy_entry(e)
    local r = {}
    for k, v in pairs(e) do r[k] = v end
    return r
end
M.copy_entry = copy_entry

function M.sorted(entries)
    local out = {}
    for i, e in ipairs(entries or {}) do out[i] = e end
    table.sort(out, function(a, b)
        local ca, cb = a.created_at or 0, b.created_at or 0
        if ca ~= cb then return ca > cb end
        return tostring(a.id) > tostring(b.id)
    end)
    return out
end

function M.get_by_id(entries, id)
    for _, e in ipairs(entries or {}) do
        if e.id == id then return e end
    end
    return nil
end

function M.index_of(entries, id)
    for i, e in ipairs(entries or {}) do
        if e.id == id then return i end
    end
    return nil
end

function M.is_tombstoned(tombstones, id)
    for _, t in ipairs(tombstones or {}) do
        if t.id == id then return true end
    end
    return false
end

function M.tombstone(id, now, by)
    return { id = id, deleted_at = now or 0, deleted_by = by or 'unknown' }
end

--- 加入墓碑并从活条目中移除；返回新 entries, tombstones。id_list 可含不存在的 id。
function M.tombstone_ids(entries, tombstones, id_list, now, by)
    local dead = {}
    for _, t in ipairs(tombstones or {}) do dead[t.id] = true end
    local out_t = {}
    for i, t in ipairs(tombstones or {}) do out_t[i] = { id = t.id, deleted_at = t.deleted_at, deleted_by = t.deleted_by } end
    for _, id in ipairs(id_list or {}) do
        if id and not dead[id] then
            dead[id] = true
            out_t[#out_t + 1] = M.tombstone(id, now, by)
        end
    end
    local out_e = {}
    for _, e in ipairs(entries or {}) do
        if not dead[e.id] then out_e[#out_e + 1] = e end
    end
    return out_e, out_t
end

--- 按原始数组下标删除（多个索引时内部降序处理）。
function M.remove_indices(entries, tombstones, indices, now, by)
    local ids = {}
    local seen = {}
    for _, i in ipairs(indices or {}) do
        local e = entries[i]
        if e and not seen[e.id] then
            seen[e.id] = true
            ids[#ids + 1] = e.id
        end
    end
    return M.tombstone_ids(entries, tombstones, ids, now, by)
end

function M.clear(entries, tombstones, now, by)
    local ids = {}
    for _, e in ipairs(entries or {}) do ids[#ids + 1] = e.id end
    return M.tombstone_ids(entries, tombstones, ids, now, by)
end

--- max<=0 不限制；裁剪掉的旧条目写墓碑，避免多实例合并复活。
function M.apply_limit(entries, tombstones, max, now, by)
    entries = entries or {}
    tombstones = tombstones or {}
    if not max or max <= 0 or #entries <= max then return entries, tombstones end
    local ids = {}
    for i = max + 1, #entries do ids[#ids + 1] = entries[i].id end
    return M.tombstone_ids(entries, tombstones, ids, now, by)
end

--- 构造一条 playing 记录（两阶段第一阶段）。draft 可含 path/media_title/datetime/duration/url/live/audio_path/referer/pos/created_at。
function M.make_playing(draft, ids, now)
    draft = draft or {}
    now = now or 0
    local stamp = ids:stamp(now)
    local rec = {
        id = draft.id or ids:new_id('h'),
        path = (draft.url == true and draft.play_url) or draft.path,
        media_title = type(draft.media_title) == 'string' and draft.media_title or '',
        datetime = type(draft.datetime) == 'string' and draft.datetime or '',
        created_at = draft.created_at or now,
        status = 'playing',
        pos = math.max(0, math.floor(tonumber(draft.pos) or 0)),
        duration = math.max(0, math.floor(tonumber(draft.duration) or 0)),
        url = draft.url == true,
        live = draft.live == true,
        updated_at = stamp.updated_at,
        updated_seq = stamp.updated_seq,
        updated_by = stamp.updated_by,
    }
    if type(draft.audio_path) == 'string' and draft.audio_path ~= '' then rec.audio_path = draft.audio_path end
    if type(draft.referer) == 'string' and draft.referer ~= '' then rec.referer = draft.referer end
    return rec
end

function M.insert(entries, rec)
    local out = {}
    for i, e in ipairs(entries or {}) do out[i] = e end
    out[#out + 1] = rec
    return M.sorted(out)
end

--- 把同 id 记录定稿为 ended；返回新 entries 与更新后的记录（找不到返回原 entries, nil）。
function M.finalize(entries, id, patch, ids, now)
    local idx = M.index_of(entries, id)
    if not idx then return entries, nil end
    local rec = copy_entry(entries[idx])
    patch = patch or {}
    if patch.pos ~= nil then rec.pos = math.max(0, math.floor(tonumber(patch.pos) or rec.pos or 0)) end
    if patch.duration ~= nil then rec.duration = math.max(0, math.floor(tonumber(patch.duration) or rec.duration or 0)) end
    if patch.media_title ~= nil then rec.media_title = patch.media_title end
    if patch.url ~= nil then rec.url = patch.url == true end
    if patch.live ~= nil then rec.live = patch.live == true end
    if patch.audio_path ~= nil then rec.audio_path = patch.audio_path ~= '' and patch.audio_path or nil end
    if patch.referer ~= nil then rec.referer = patch.referer ~= '' and patch.referer or nil end
    rec.status = 'ended'
    rec.ended_at = patch.ended_at or now or 0
    local stamp = ids:stamp(now or 0)
    rec.updated_at = stamp.updated_at
    rec.updated_seq = stamp.updated_seq
    rec.updated_by = stamp.updated_by
    local out = {}
    for i, e in ipairs(entries) do out[i] = (i == idx) and rec or e end
    return out, rec
end

--- 去重：按 entries 顺序（应为最新在前），每个 path 第一项为最近；peers 是原 entries 的下标。
function M.compute_dedup(entries)
    local seen = {}
    local items = {}
    for i, e in ipairs(entries or {}) do
        if e.path and e.path ~= '' then
            if not seen[e.path] then
                seen[e.path] = #items + 1
        items[#items + 1] = { entry = e, member_indexes = { i } }
            else
                local it = items[seen[e.path]]
        it.member_indexes[#it.member_indexes + 1] = i
            end
        end
    end
    return items
end

return M
