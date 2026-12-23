-- 同文件夹续播策略的纯函数：候选选择 + 目录下一集选择（目录列表由调用方注入）。

local text = require('domain.text')
local paths = require('domain.paths')

local M = {}

--- 从目录文件列表里找 current 的下一个媒体文件。
--- 返回 (下一个文件名或 nil, 是否找到当前文件)。调用方负责路径拼接与同当前文件比较。
function M.find_next_file(files, current_name)
    local compact = {}
    for _, name in ipairs(files or {}) do
        if text.is_media_file(name) then compact[#compact + 1] = name end
    end
    if #compact == 0 then return nil, false end
    table.sort(compact, text.natural_less)
    for i = 1, #compact do
        if compact[i]:lower() == current_name:lower() then
            return compact[i + 1], true
        end
    end
    return nil, false
end

--- 选出同文件夹续播候选。
--- folder_info(path) -> upper_path（归一化文件夹键）；返回：
---   { kind = 'next', entry = e }     已看过阈值：优先提示同目录下一集
---   { kind = 'restore', entry = e }  未看过阈值且当前文件不是该记录：提示恢复
---   nil                              无候选 / 当前就是该记录且未超过阈值
function M.choose_candidate(entries, current_path, current_folder_upper, folder_info, threshold)
    threshold = threshold or 90
    for _, entry in ipairs(entries or {}) do
        if entry.path and entry.path ~= '' then
            local entry_upper = folder_info and folder_info(entry.path) or nil
            if paths.same_path(current_folder_upper, entry_upper) then
                local percent = text.progress_percent(entry.pos, entry.duration)
                if percent > threshold then
                    return { kind = 'next', entry = entry }
                elseif current_path ~= entry.path then
                    return { kind = 'restore', entry = entry }
                end
                return nil
            end
        end
    end
    return nil
end

return M
