-- 把 app/actions.lua 的布局结果转成 uosc 菜单的 actions / “更多操作”条目。
-- 按钮名编解码只在这里：op 用动作 id；分组/自动更多用 "more:id1,id2,..."。

local actions_mod = require('app.actions')

local M = {}

function M.label(spec, I18N)
    if not spec then return '' end
    I18N = I18N or {}
    return I18N[spec.label_key] or spec.label_key or spec.id or ''
end

function M.label_with_key(spec, I18N)
    local label = M.label(spec, I18N)
    if spec and spec.key and spec.key ~= '' then
        label = label .. ' (' .. spec.key .. ')'
    end
    return label
end

local function with_path(label, path)
    if path and path ~= '' then return label .. '\n' .. path end
    return label
end

--- layout → uosc item_actions；opts.skip_path 可给某些动作跳过悬停路径（旧行为：收藏的 paste 不显示）。
function M.to_uosc_buttons(layout, I18N, path, opts)
    opts = opts or {}
    local skip = opts.skip_path or {}
    local out = {}
    for _, b in ipairs(layout or {}) do
        if b.type == 'action' then
            local spec = actions_mod.get_spec(b.id)
            if spec then
                local label = M.label_with_key(spec, I18N)
                if not skip[b.id] then label = with_path(label, path) end
                out[#out + 1] = { name = b.id, icon = spec.icon, label = label }
            end
        elseif b.type == 'more' then
            local ids = b.ids or {}
            if #ids > 0 then
                local label = with_path((I18N and I18N.more_actions) or 'More actions', path)
                out[#out + 1] = { name = 'more:' .. table.concat(ids, ','), icon = 'more_horiz', label = label }
            end
        end
    end
    return out
end

--- 解析按钮 name 里的 "more:<ids>"；不返回 nil 表示包含显式 id 列表。
function M.parse_more_action(action)
    if type(action) ~= 'string' or action:sub(1, 5) ~= 'more:' then return nil end
    local ids = {}
    for id in action:sub(6):gmatch('[^,]+') do ids[#ids + 1] = id end
    if #ids == 0 then return nil end
    return ids
end

--- “更多操作”菜单的条目（不含“返回”首项）：按注册表过滤 scope 后生成。
function M.build_more_items(scope, ids, I18N)
    local out = {}
    for _, id in ipairs(actions_mod.more_ids(scope, ids)) do
        local spec = actions_mod.get_spec(id)
        out[#out + 1] = {
            title = M.label(spec, I18N),
            icon = spec.icon,
            hint = spec.key,
            value = { more_op = id },
        }
    end
    return out
end

return M
