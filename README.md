[![Static Badge](https://img.shields.io/badge/README-简体中文-red)](./README-zh.md)

# uosc_history_menu

A playback history and bookmark manager for mpv, deeply integrated with [uosc](https://github.com/tomasklaen/uosc). Version **3.0.0-pre.1** (pre-release). Requires mpv 0.42+ and the uosc menu protocol.

## Highlights

- **Refactor**: reworked the code structure and data storage for better stability and compatibility; existing data is migrated automatically with a backup.
- **Multi-instance support and real-time tracking**: multiple mpv instances can share and automatically merge the same history/bookmarks, with open menus refreshed in real time. Playback is recorded as “Playing” when it starts and its progress is completed automatically when it ends.

## User-visible behavior

- History menu (script binding `history`): all records, deduplicated by path, grouped by source/folder, and searchable.
  - Playing records (`status=playing`) remain visible in all, deduplicated, grouped and search results, with a “Playing” marker (all view shows “Playing · playback time”). `end-file` finalizes the same record id in place, so no duplicate entry is created.
  - Clicking an entry resumes its position (or restarts when progress exceeds `restart_threshold`%); entries can be bookmarked, deleted, copied or added to the playlist via buttons/shortcuts.
- Bookmarks menu (script binding `bookmarks`): nested groups and leaves with create group, rename, move, copy/cut/paste, delete, add to playlist, play-group and quick bookmark support.
- Bookmark the current media (`add_bookmarks`), bookmark the current playlist (`add_playlist`), toggle recording (`enable_history`), clear data (`clear_history` / `clear_bookmarks`), and toggle quick bookmark mode (`toggle_quick_mark`).
- Same-folder resume prompt (`resume_in_folder`); auto-next, history resume and bookmark-group playback all go through the same playback session entry point.
- Multi-instance: several mpv instances on the same machine can share one data file. History, bookmarks and preferences merge automatically; open menus refresh after external changes are merged.
- Clipboard: bookmark copy/cut writes a versioned JSON envelope. A cut from the same instance with a matching `op_id` pastes as a move; everything else (cut from another instance, legacy text, copy mode) is imported as a copy.

## Installation

1. Install [uosc](https://github.com/tomasklaen/uosc).
2. Copy the `uosc_history` folder from this repository into mpv's `scripts` directory, for example:

   ```
   portable_config/scripts/uosc_history/
   ```

3. Copy `script-opts-Chinese/uosc_history.conf` or `script-opts-English/uosc_history.conf` to `portable_config/script-opts/uosc_history.conf` and adjust as needed.
4. Add bindings to `input.conf` as needed, for example:

   ```
   r               script-binding uosc_history/history             #! Playback history
   d               script-binding uosc_history/bookmarks           #! Bookmarks
   Ctrl+d          script-binding uosc_history/add_bookmarks        #! Bookmark current media
   Ctrl+D          script-binding uosc_history/add_playlist         #! Bookmark current playlist
   Alt+d           script-binding uosc_history/toggle_quick_mark    #! Toggle quick bookmark mode
   Ctrl+r          script-binding uosc_history/enable_history       #! Toggle history recording
   Ctrl+Alt+r      script-binding uosc_history/clear_history        #! Clear history
   Ctrl+Alt+d      script-binding uosc_history/clear_bookmarks      #! Clear bookmarks
   ```

Available uosc buttons: `history`, `bookmarks`, `add_bookmarks`, `add_playlist`.

## Configuration

Use mpv's `script-opts` with the `uosc_history-` prefix, for example `script-opts=uosc_history-data_path=~~/uosc_history.json`.

Main keys (defaults):

| Key | Default | Description |
|---|---|---|
| `language` | `zh` | `zh` / `en` |
| `startup_action` | `none` | `resume` / `menu` / `none` |
| `resume_in_folder` | `false` | Same-folder resume prompt |
| `restart_threshold` | `90` | Restart from the beginning once watched progress exceeds this percentage |
| `use_filename` | `false` | Use filename as the title |
| `source_view_flat` | `false` | Flat grouping in the by-source view |
| `search_sorting` | `false` | Sort search results by playback time |
| `history_actions` / `bookmark_actions` | `mark,delete,[]` / `rename,delete,[]` | Menu buttons and `[...]` more-group syntax |
| `bookmark_play_group` | `no` | `no` / `siblings` / `subtree` |
| `bookmark_new_group_button` | `false` | Show a new-group button at the top of each level |
| `max_entries` | `0` | Maximum history entries (0 = unlimited); trimming also writes tombstones |
| `data_path` | `~~/uosc_history.json` | Main data file |
| `bookmark_path` | `''` | Separate bookmarks file; empty = same file as history |

Runtime `log` / `filter` / `quick_mark` preferences live in the data file's `preferences` section (per-field LWW), not in the static config table.

## Data and rollback

The data file uses schema v5. Legacy v1–v4 files are readable; before the first v5 write, `<data_path>.v4.bak` is saved automatically (and `<bookmark_path>.v4.bak` for a separate bookmarks file). `.bak` is kept at runtime. Corrupt files are quarantined as `.corrupt-<timestamp>` and a `.bak` fallback is attempted; files with a newer `version` stay read-only and are never overwritten. `<data_path>.rev` is a tiny auxiliary file for multi-instance change detection, not a backup; it is regenerated automatically if missing.

To roll back to an older plugin: close every mpv instance, copy `.v4.bak` back to the original data path (and the same for a separate bookmarks file), restore the old plugin directory, then start mpv. Do not delete `.v4.bak`.

Known limits: concurrent edits to the same node from multiple instances are last-writer-wins; concurrent duplicate paths in the same level are not merged; a hard kill inside the 0.5 s debounce window can lose the last change; only instances on the same machine sharing one data file are supported; stale `playing` records are never completed automatically.
