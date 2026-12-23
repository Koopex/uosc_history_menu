[![Static Badge](https://img.shields.io/badge/README-English-blue)](./README.md)

# uosc_history_menu

为 mpv 提供与 [uosc](https://github.com/tomasklaen/uosc) 深度集成的播放历史与收藏管理菜单，版本 **3.0.0-pre.1**（预发布）。兼容 mpv 0.42+ 的 Lua 5.1/5.2 脚本环境与 uosc 菜单协议。

## 主要变化

- **重构**：重构代码结构与数据存储，提升稳定性和兼容性；旧数据会自动迁移并保留备份。
- **多实例支持和实时记录**：多个 mpv 实例可共用同一份历史/收藏数据并自动合并，已打开的菜单会实时同步；播放开始时即记录为「播放中」，结束后自动补全进度。

## 用户可见行为

- 历史菜单（脚本绑定 `history`）：全部记录、按 path 去重、按来源/文件夹分组、搜索。
  - 正在播放的记录（`status=playing`）在全部、去重、分组和搜索结果中都会显示，并带有“播放中”标记（全部记录视图中显示为“播放中 · 播放时间”）；`end-file` 后用同一个条目 id 原地更新为最终进度，不新增重复记录。
  - 条目点击恢复进度（超过 `restart_threshold` 百分比时从头播放）；按钮/快捷键可收藏、删除、复制、加入播放列表。
- 收藏菜单（脚本绑定 `bookmarks`）：嵌套分组与叶子，支持新建分组、重命名、移动、复制/剪切/粘贴、删除、加入播放列表、按分组连播、快速收藏。
- 收藏当前媒体（`add_bookmarks`）、收藏当前播放列表（`add_playlist`）、启用/禁用记录（`enable_history`）、清空（`clear_history` / `clear_bookmarks`）、切换快速收藏（`toggle_quick_mark`）。
- 同文件夹续播提示（`resume_in_folder`）；自动下一集、历史恢复、收藏分组连播都通过同一播放会话入口。
- 多实例：同一台机器上多个 mpv 实例可同时使用同一数据文件，历史/收藏/偏好自动合并；打开中的菜单在外部变更合入后刷新。
- 剪贴板：收藏 copy/cut 写入带版本的 JSON 信封；同一实例的 cut + 匹配 `op_id` 粘贴为移动，其他（含另一实例的 cut、旧版文本、复制模式）为副本导入。

## 安装 / 部署

1. 安装 [uosc](https://github.com/tomasklaen/uosc)。
2. 把本仓库的 `uosc_history` 文件夹放入 mpv 的 `scripts` 目录，例如：

   ```
   portable_config/scripts/uosc_history/
   ```

3. 将 `script-opts-Chinese/uosc_history.conf` 或 `script-opts-English/uosc_history.conf` 复制到 `portable_config/script-opts/uosc_history.conf`，按需要修改。
4. 在 `input.conf` 中按需绑定脚本，例如：

   ```
   r               script-binding uosc_history/history             #! 播放记录
   d               script-binding uosc_history/bookmarks           #! 收藏夹
   Ctrl+d          script-binding uosc_history/add_bookmarks        #! 添加收藏
   Ctrl+D          script-binding uosc_history/add_playlist         #! 收藏播放列表
   Alt+d           script-binding uosc_history/toggle_quick_mark    #! 切换快速收藏模式
   Ctrl+r          script-binding uosc_history/enable_history       #! 开关播放记录
   Ctrl+Alt+r      script-binding uosc_history/clear_history        #! 清空播放记录
   Ctrl+Alt+d      script-binding uosc_history/clear_bookmarks      #! 清空收藏夹
   ```

可用 uosc 按钮名：`history`、`bookmarks`、`add_bookmarks`、`add_playlist`。

## 配置

使用 mpv 的 `script-opts`，脚本名前缀为 `uosc_history-`，例如 `script-opts=uosc_history-data_path=~~/uosc_history.json`。

主要键（默认值）：

| 键 | 默认 | 说明 |
|---|---|---|
| `language` | `zh` | `zh` / `en` |
| `startup_action` | `none` | `resume` / `menu` / `none` |
| `resume_in_folder` | `false` | 同文件夹续播提示 |
| `restart_threshold` | `90` | 超过该已播百分比则从头播放 |
| `use_filename` | `false` | 用文件名作标题 |
| `source_view_flat` | `false` | 按来源分组扁平模式 |
| `search_sorting` | `false` | 搜索结果按播放时间排序 |
| `history_actions` / `bookmark_actions` | `mark,delete,[]` / `rename,delete,[]` | 菜单按钮与 `[...]` 更多分组语法 |
| `bookmark_play_group` | `no` | `no` / `siblings` / `subtree` |
| `bookmark_new_group_button` | `false` | 每层顶部显示新建分组 |
| `max_entries` | `0` | 历史最大条数（0 不限）；裁剪也写墓碑 |
| `data_path` | `~~/uosc_history.json` | 主数据文件 |
| `bookmark_path` | `''` | 独立收藏文件；空 = 与主文件同文件 |

运行时切换的 `log` / `filter` / `quick_mark` 保存在数据文件的 `preferences`（每字段独立 LWW），不再写回静态 config 表。

## 数据与回滚

数据文件为 schema v5；旧 v1–v4 可读，首次写入 v5 前自动保存 `<data_path>.v4.bak`（独立收藏文件为 `<bookmark_path>.v4.bak`）。运行中保留 `.bak`。损坏文件会被隔离为 `.corrupt-<时间戳>` 并优先尝试 `.bak` 回退；`version` 高于当前版本时文件保持只读、不覆盖。`<data_path>.rev` 是用于多实例变更检测的极小辅助文件，不是数据备份，丢失后会自动重新生成。

回滚到旧版插件：关闭所有 mpv → 把 `.v4.bak` 复制回原数据路径（独立收藏同理）→ 换回旧插件目录 → 启动。不要删除 `.v4.bak`。

已知限制：多实例同一节点并发编辑按 LWW 只保留一边；同层并发重复 path 不自动合并；0.5 秒防抖窗口内强杀可能丢最后修改；仅支持同机同数据文件；长期残留的 `playing` 不会自动完成。
