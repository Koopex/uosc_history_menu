-- 兼容层：纯函数实现已迁到 domain/；这里保留旧的 require 入口与 lib 专属的 UI 小工具。

local text = require('domain.text')
local paths = require('domain.paths')

local M = {}

M.format_time = text.format_time
M.apply_restart_threshold = text.apply_restart_threshold
M.keywords_match = text.keywords_match
M.natural_less = text.natural_less
M.is_media_file = text.is_media_file
M.MEDIA_EXTS = text.MEDIA_EXTS
M.is_url = paths.is_url
M.url_host = paths.url_host
M.title_from_path = paths.title_from_path
M.norm_key = paths.norm_key
M.same_path = paths.same_path
M.is_season_name = paths.is_season_name
M.dir_name = paths.dir_name

function M.get_folder_info(path, utils)
    return paths.get_folder_info(path, utils.split_path)
end

--- 把字符串编码为 loadfile 每文件选项的值：%N% 定长格式，值里的逗号/引号/空格都不会破坏选项解析
function M.loadfile_value_option(value)
    if not value or value == '' then return nil end
    return '%' .. #value .. '%' .. value
end

--- 构造 force-media-title 选项（标题为空时返回 nil）
function M.loadfile_title_option(title)
    local v = M.loadfile_value_option(title)
    if not v then return nil end
    return 'force-media-title=' .. v
end

--- 构造按钮悬停说明：第一行按钮说明，第二行直接显示完整路径（不折行、不截断）
function M.footnote_label(label, path)
    if not path or path == '' then return label end
    return label .. '\n' .. path
end

--- 菜单操作快捷键表：以 app.actions.KEYS 为单一来源，这里保留旧引用兼容。
M.KEYS = require('app.actions').KEYS

--- 生成"操作 (快捷键)"格式的按键提示；无快捷键的操作只显示名称
function M.key_footnote(list)
    local parts = {}
    for _, item in ipairs(list or {}) do
        if item.key then
            parts[#parts + 1] = item.label .. ' (' .. item.key .. ')'
        else
            parts[#parts + 1] = item.label
        end
    end
    return table.concat(parts, '   ')
end

return M
