-- 唯一 ActionSpec 注册表 + 配置动作串解析 + 按钮布局。
-- 不依赖 uosc：只产出按钮/更多菜单的 ActionSpec 列表，由 UI 适配层转成 uosc 菜单项。

local M = {}

M.KEYS = {
    filter = '←/→',
    search = 'Ctrl+f',
    rename = 'F2',
    copy = 'Ctrl+c',
    cut = 'Ctrl+x',
    paste = 'Ctrl+v',
    move = 'Ctrl+m',
    new_group = 'Ctrl+n',
    add_to_playlist = 'Ctrl+p',
    delete = 'Del',
    bookmark = 'Ctrl+d',
    reorder = 'Ctrl+Home/End/PgUp/PgDw/↑/↓',
}

local K = M.KEYS

local function spec(id, icon, label_key, key, history_order, bookmark_order, scopes)
    return {
        id = id,
        icon = icon,
        label_key = label_key,
        key = key,
        order = { history = history_order, bookmark = bookmark_order },
        scopes = scopes,
        available = true, -- 以后可按状态判定；当前都可用（仍保留字段）
    }
end

-- 顺序与旧菜单的“自动补充未显示操作”默认顺序保持一致：
-- history: mark, delete, playlist, copy
-- bookmark: rename, delete, new_group, playlist, copy, cut, paste, move
M.specs = {
    mark = spec('mark', 'star', 'bookmark_add', K.bookmark, 1, nil, { history = true }),
    rename = spec('rename', 'edit', 'rename', K.rename, nil, 1, { bookmark = true }),
    delete = spec('delete', 'delete', 'del', K.delete, 2, 2, { history = true, bookmark = true }),
    new_group = spec('new_group', 'create_new_folder', 'create_folder_below', K.new_group, nil, 3, { bookmark = true }),
    playlist = spec('playlist', 'playlist_add', 'add_to_playlist', K.add_to_playlist, 3, 4, { history = true, bookmark = true }),
    copy = spec('copy', 'content_copy', 'copy', K.copy, 4, 5, { history = true, bookmark = true }),
    cut = spec('cut', 'content_cut', 'cut', K.cut, nil, 6, { bookmark = true }),
    paste = spec('paste', 'content_paste', 'paste', K.paste, nil, 7, { bookmark = true }),
    move = spec('move', 'drive_file_move', 'move', K.move, nil, 8, { bookmark = true }),
}

M.scope_orders = {
    history = { 'mark', 'delete', 'playlist', 'copy' },
    bookmark = { 'rename', 'delete', 'new_group', 'playlist', 'copy', 'cut', 'paste', 'move' },
}

function M.get_spec(id)
    return M.specs[id]
end

function M.for_scope(scope)
    local out = {}
    local order = M.scope_orders[scope] or {}
    for _, id in ipairs(order) do
        local s = M.specs[id]
        if s and s.scopes[scope] then out[#out + 1] = s end
    end
    return out
end

local function is_known(id)
    return M.specs[id] ~= nil
end

--- 解析动作配置串为 AST：
---   {kind='op', id='mark'} / {kind='group', ids={'a','b'}} / {kind='auto'}（空分组 []）
--- 未知操作、全未知非空分组静默丢弃（返回 warnings）。
function M.parse_config(raw)
    local ast, warnings = {}, {}
    if type(raw) ~= 'string' then return ast, warnings end
    local pos, len = 1, #raw
    while pos <= len do
        local c = raw:sub(pos, pos)
        if c == '[' then
            local close = raw:find(']', pos + 1, true)
            if not close then
                warnings[#warnings + 1] = 'unclosed group in actions config'
                break
            end
            local content = raw:sub(pos + 1, close - 1)
            local ids = {}
            local seen = {}
            for name in content:gmatch('[^%[%],%s]+') do
                if is_known(name) then
                    if not seen[name] then seen[name] = true; ids[#ids + 1] = name end
                else
                    warnings[#warnings + 1] = 'unknown action in group: ' .. name
                end
            end
            if content:match('^%s*$') then
                ast[#ast + 1] = { kind = 'auto' }
            elseif #ids > 0 then
                ast[#ast + 1] = { kind = 'group', ids = ids }
            end
            pos = close + 1
        elseif c == ',' or c:match('%s') then
            pos = pos + 1
        elseif c == ']' then
            warnings[#warnings + 1] = 'unexpected ] in actions config'
            pos = pos + 1
        else
            local name = raw:match('[^,%s%[%]]+', pos)
            if not name then break end
            if is_known(name) then
                ast[#ast + 1] = { kind = 'op', id = name }
            else
                warnings[#warnings + 1] = 'unknown action: ' .. name
            end
            pos = pos + #name
        end
    end
    return ast, warnings
end

local function available(spec, scope, ctx)
    if not (spec and spec.scopes[scope]) then return false end
    if type(spec.available) == 'function' then return spec.available(ctx or {}) ~= false end
    return spec.available ~= false
end

--- 把 AST 布局成按钮序列：
---   { {type='action', id='mark'}, {type='more', ids={'playlist','copy'}}, ... }
--- `[]`（auto）只补充“整个配置里从未出现过的”当前 scope 可用操作（与旧语义一致）。
function M.layout(scope, ast, ctx)
    local order = M.scope_orders[scope] or {}
    local available_set = {}
    for _, id in ipairs(order) do
        local s = M.specs[id]
        if available(s, scope, ctx) then available_set[id] = true end
    end
    -- 配置里已提到过的操作（直接或分组内）——用于决定 [] 自动补充哪些
    local mentioned = {}
    for _, token in ipairs(ast or {}) do
        if token.kind == 'op' then
            mentioned[token.id] = true
        elseif token.kind == 'group' then
            for _, id in ipairs(token.ids or {}) do mentioned[id] = true end
        end
    end
    local shown = {}
    local buttons = {}
    for _, token in ipairs(ast or {}) do
        if token.kind == 'op' then
            if available_set[token.id] and not shown[token.id] then
                shown[token.id] = true
                buttons[#buttons + 1] = { type = 'action', id = token.id }
            end
        elseif token.kind == 'group' then
            local ids = {}
            for _, id in ipairs(token.ids or {}) do
                if available_set[id] and not shown[id] then
                    shown[id] = true
                    ids[#ids + 1] = id
                end
            end
            if #ids > 0 then buttons[#buttons + 1] = { type = 'more', ids = ids, source = 'group' } end
        elseif token.kind == 'auto' then
            local ids = {}
            for _, id in ipairs(order) do
                if available_set[id] and not mentioned[id] and not shown[id] then
                    shown[id] = true
                    ids[#ids + 1] = id
                end
            end
            if #ids > 0 then buttons[#buttons + 1] = { type = 'more', ids = ids, source = 'auto' } end
        end
    end
    return buttons
end

--- 从布局中提取“更多”按钮的合法操作 id 集（按给定组 ids 过滤 scope 与可用性）。
function M.more_ids(scope, ids_opt, ctx)
    local out = {}
    local seen = {}
    for _, id in ipairs(ids_opt or {}) do
        local s = M.specs[id]
        if available(s, scope, ctx) and not seen[id] then
            seen[id] = true
            out[#out + 1] = id
        end
    end
    return out
end

--- 当前 scope/ast 中“从未被配置提及”的操作 id（旧 [] 自动补充语义）。
function M.auto_ids(scope, ast, ctx)
    local order = M.scope_orders[scope] or {}
    local mentioned = {}
    for _, token in ipairs(ast or {}) do
        if token.kind == 'op' then mentioned[token.id] = true
        elseif token.kind == 'group' then
            for _, id in ipairs(token.ids or {}) do mentioned[id] = true end
        end
    end
    local out = {}
    for _, id in ipairs(order) do
        local s = M.specs[id]
        if s and available(s, scope, ctx) and not mentioned[id] then out[#out + 1] = id end
    end
    return out
end

return M
