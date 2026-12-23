-- 纯文本工具：时间格式、进度阈值、关键词匹配、自然排序、媒体扩展名判断。
-- 不依赖 mp/io/uosc。

local M = {}

local function floor_num(v)
    v = tonumber(v) or 0
    return math.floor(v)
end

function M.format_time(s)
    if s == nil then return 'Unknown' end
    s = floor_num(s)
    local minutes = math.floor((s % 3600) / 60)
    local seconds = s % 60
    if s < 3600 then
        return string.format('%02d:%02d', minutes, seconds)
    end
    return string.format('%d:%02d:%02d', math.floor(s / 3600), minutes, seconds)
end

function M.apply_restart_threshold(pos, duration, threshold)
    pos = pos or 0
    if threshold and threshold >= 0 and duration and duration > 0 then
        if pos / duration * 100 > threshold then
            return 0
        end
    end
    return pos
end

function M.progress_percent(pos, duration)
    if not duration or duration <= 0 then return 0 end
    return (pos or 0) / duration * 100
end

--- 所有关键词都匹配才返回 true；特殊字符按字面处理，* 是任意长度通配符。
function M.keywords_match(query, str)
    if not query or query == '' then return true end
    str = tostring(str or ''):lower()
    for word in string.gmatch(string.lower(query), '[^%s]+') do
        if word ~= '' then
            local escaped = word:gsub('[%^%$%(%)%%%.%[%]%*%+%-%?]', '%%%0')
            local pattern = escaped:gsub('%%%*', '.*')
            if not string.match(str, pattern) then
                return false
            end
        end
    end
    return true
end

local function split_tokens(s)
    local tokens = {}
    local i = 1
    local n = #s
    while i <= n do
        local a, b = s:find('%d+', i)
        if not a then
            tokens[#tokens + 1] = { num = false, raw = s:sub(i) }
            break
        end
        if a > i then tokens[#tokens + 1] = { num = false, raw = s:sub(i, a - 1) } end
        tokens[#tokens + 1] = { num = true, raw = s:sub(a, b) }
        i = b + 1
    end
    return tokens
end

local function compare_num_tokens(a, b)
    local az = a:gsub('^0+', '')
    local bz = b:gsub('^0+', '')
    if az == '' then az = '0' end
    if bz == '' then bz = '0' end
    if #az ~= #bz then return #az < #bz end
    if az ~= bz then return az < bz end
    -- 数值相等时按原字符串细分，保证 "01" 与 "1" 也有确定顺序
    if #a ~= #b then return #a < #b end
    return a < b
end

--- 自然排序：数字段按数值比较（不依赖 %09d 截断），相同数字段按原串细分，保证严格弱序。
function M.natural_less(a, b)
    if a == b then return false end
    local ta, tb = split_tokens(a), split_tokens(b)
    for i = 1, math.max(#ta, #tb) do
        local x, y = ta[i], tb[i]
        if x == nil then return true end
        if y == nil then return false end
        if x.num and y.num then
            if x.raw ~= y.raw then
                local az, bz = x.raw:gsub('^0+', ''), y.raw:gsub('^0+', '')
                if az == '' then az = '0' end
                if bz == '' then bz = '0' end
                if az ~= bz then
                    if #az ~= #bz then return #az < #bz end
                    return az < bz
                end
                -- 数值相等（前导零不同）：用原 token 决定
                if #x.raw ~= #y.raw then return #x.raw < #y.raw end
                return x.raw < y.raw
            end
        elseif x.raw ~= y.raw then
            return x.raw < y.raw
        end
    end
    return a < b
end

M.MEDIA_EXTS = {}
for _, ext in ipairs({
    '3g2', '3gp', 'avi', 'flv', 'm2ts', 'm4v', 'mj2', 'mkv', 'mov',
    'mp4', 'mpeg', 'mpg', 'ogv', 'rmvb', 'webm', 'wmv', 'y4m',
    'aiff', 'ape', 'au', 'flac', 'm4a', 'mka', 'mp3', 'oga', 'ogg',
    'ogm', 'opus', 'wav', 'wma',
}) do
    M.MEDIA_EXTS[ext] = true
end

function M.is_media_file(name)
    local ext = name:match('%.([^%.\\/]+)$')
    return ext ~= nil and M.MEDIA_EXTS[ext:lower()] == true
end

--- 解析 mpv 的逗号分隔 HTTP 请求头，返回 { referer = "...", headers = { {name,value}, ... } }。
--- 纯函数：不在内部修改 path；Referer 与播放地址由调用方分开保存。
function M.parse_http_headers(headers)
    local out = { headers = {} }
    if type(headers) ~= 'string' or headers == '' then return out end
    for part in headers:gmatch('[^,]+') do
        local key, value = part:match('^%s*(.-)%s*:%s*(.-)%s*$')
        if key and value then
            out.headers[#out.headers + 1] = { name = key, value = value }
            if key:lower() == 'referer' and value:match('^https?://') and not out.referer then
                out.referer = value
            end
        end
    end
    return out
end

return M
