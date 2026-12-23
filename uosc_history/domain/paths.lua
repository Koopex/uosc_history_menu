-- 纯路径工具；需要 mpv split_path 的地方由调用方注入该函数。

local M = {}

function M.is_url(path)
    return type(path) == 'string'
        and (path:match('^https?://') ~= nil or path:match('^rtmp://') ~= nil)
end

function M.url_host(path)
    return path and path:match('^%a[%w+.-]*://([^/]+)')
end

function M.norm_key(p)
    return p and p:gsub('\\', '/') or ''
end

function M.same_path(a, b)
    return a ~= nil and b ~= nil and a:gsub('\\', '/') == b:gsub('\\', '/')
end

function M.is_season_name(name)
    return name ~= nil and name ~= '' and name:match('^[Ss]eason[^%a%d]*%d+') ~= nil
end

function M.dir_name(dir, split_path)
    if not dir or dir == '' then return nil end
    local _, name = split_path(dir:sub(1, -2))
    if name == '' then return nil end
    return name
end

--- 与旧 lib/utils.get_folder_info 语义一致：返回上层目录路径与分组标题。
function M.get_folder_info(path, split_path)
    local upper_p1 = split_path(path)
    local upper_p2, parent_d1 = split_path(upper_p1:sub(1, -2))
    if parent_d1 == '' then
        return upper_p1, upper_p1
    elseif not string.find(parent_d1, '^[Ss]eason[^%a%d]*%d+') then
        return upper_p1, parent_d1
    else
        local upper_p3, parent_d2 = split_path(upper_p2:sub(1, -2))
        if parent_d2 == '' then
            return upper_p1, string.format('%s / %s', upper_p2, parent_d1)
        else
            return upper_p1, string.format('%s / %s', parent_d2, parent_d1)
        end
    end
end

function M.title_from_path(path)
    if type(path) ~= 'string' then return '' end
    if M.is_url(path) then
        return path:match('^%a+://([^/]+)') or path
    end
    local name = path:match('([^/\\]+)$') or path
    name = name:gsub('%.[^%.\\/]+$', '')
    if name == '' then name = path end
    return name
end

return M
