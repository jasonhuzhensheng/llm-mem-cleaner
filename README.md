# AI内存（LLM Mem Cleaner）

A macOS menu bar app for freeing up memory, GPU memory, disk and network before running local LLMs (Ollama, MLX, LM Studio).

macOS 菜单栏工具：在本地运行大模型前，查看并一键释放内存、GPU 显存、磁盘和网络资源。

The menu bar shows a memory-chip icon with available GB; the number turns red above 95% usage.

## Screenshots / 截图

<table>
  <tr>
    <th>Memory 内存</th>
    <th>GPU · Neural Engine</th>
  </tr>
  <tr>
    <td><img src="docs/screenshots/memory.png" width="400" alt="Memory tab"></td>
    <td><img src="docs/screenshots/gpu.png" width="400" alt="GPU tab"></td>
  </tr>
  <tr>
    <th>CPU</th>
    <th>Disk 磁盘</th>
  </tr>
  <tr>
    <td><img src="docs/screenshots/cpu.png" width="400" alt="CPU tab"></td>
    <td><img src="docs/screenshots/disk.png" width="400" alt="Disk tab"></td>
  </tr>
  <tr>
    <th>Network 网络</th>
    <th>About 关于</th>
  </tr>
  <tr>
    <td><img src="docs/screenshots/network.png" width="400" alt="Network tab"></td>
    <td><img src="docs/screenshots/about.png" width="400" alt="About page"></td>
  </tr>
</table>

Regenerate with `"build/AI内存.app/Contents/MacOS/LLMMemCleaner" --screenshots <dir> [light|dark] [zh|en]`.

## Features / 功能

| Tab | What it does |
|---|---|
| **Memory 内存** | Crazy optimize: one click unloads idle models, stops idle model services, VMs and background processes and quits idle apps (auto mode optional); system optimization (Spotlight on the model disk, Photos analysis, Apple Intelligence, transparency, antivirus); available memory, pressure, swap; which model sizes fit (Q4 estimate, GPU limit aware); per-app memory (helpers grouped) with one-click quit; unload Ollama models |
| **Models 模型** | LLMs currently loaded by Ollama, LM Studio, MLX-Serve, llama.cpp or mlx-lm with memory, file size and context length; warns when the same model is loaded twice or the context is huge; one-click unload (or unload all) |
| **CPU** | Total and per-core usage, load average; per-app CPU with one-click quit |
| **GPU** | Utilization, GPU memory in use, unified-memory wired limit with 85% / 87.5% / 90% / custom presets (`iogpu.wired_limit_mb`, admin, resets on reboot) |
| **Disk 磁盘** | Free space, read/write throughput, per-app disk I/O; scan Ollama / Hugging Face / LM Studio models and caches; one-click cache cleaning. **Open…** shows the disk cleanup window (formerly the separate app AI磁盘清理): large files, duplicates and caches, suggestions from a local Ollama model, move to Trash or an external disk, with undo (Chinese UI, needs `python3`) |
| **Network 网络** | Speed test (`networkQuality`), Wi-Fi signal, DNS flush + DHCP renew with before/after test, per-process traffic with stop button |
| **Startup 启动项** | Login items, LaunchAgents, LaunchDaemons and Homebrew services with on/off toggles; crazy cleanup turns off updaters, leftovers and other non-essential items in one click, with undo; launch-at-login for this app |
| **Menu 菜单栏** | Third-party menu bar apps; crazy clear quits them (and optionally stops them opening at login) in one click |
| **Guard 防卡死** | Window for the FreezeGuard daemon (only shown when it is installed): status, heaviest processes from the black box log, what it stopped and why, dry-run switch. The menu bar icon gets a red dot for 24 h after it stops something, orange when it isn't running |

UI in Chinese and English (picker at the bottom of the panel).

## Build / 构建

Requires macOS 14+ and Xcode command line tools.

```bash
./build-app.sh            # builds build/AI内存.app
./build-app.sh --install  # also installs to ~/Applications and launches it
./release.sh "notes"      # bump VERSION first; publishes a GitHub release the app auto-updates from
```

The app checks the latest GitHub release every 6 hours (About → Updates) and, when auto-update is on, installs it and relaunches while the panel is closed.

## Author / 作者

**大老二 胡震生 · 0xBig2** — builder of AI & crypto tools, ex-founder of Weipai (微拍). / 做 AI 和加密货币工具的开发者，微拍前创始人。

X: [@HUZHENSHENG](https://x.com/HUZHENSHENG) — follow for updates and feedback. / 关注获取更新、反馈问题。

## Notes / 说明

- Quitting apps sends a normal quit only; an app that stays open (for example asking you to save) is left running. AI apps are never pre-selected.
- One-click cache cleaning moves the contents of `~/Library/Caches/*` plus Xcode DerivedData, npm, pip, uv and Gradle caches to the Trash (space is freed when you empty it). System and iCloud caches, model caches, Claude's caches and folders holding model files are left alone.
- Changing system daemons, the GPU limit or network settings prompts for an administrator password.

## 合并进来的两个软件 / Merged apps

- **谁在占内存**（0.4.0 起，`MemoryHogs.swift`）：所有进程都算，按软件归类，写明是哪个进程、哪个脚本（AI作图 用外面的 Python 跑模型，以前会漏）。内存快满时（已用超过 80% 或系统报压力）自动记下占得最多的软件，程序退出后还能查；测试时可用 `defaults write local.llm-mem-cleaner memoryPeakThreshold -float 0.05` 调低门槛。
- **AI磁盘清理**（0.3.0 起）：代码在 `Resources/diskclean/`（Python 后台 + 网页界面），外壳是 `DiskClean.swift`。清理记录仍在 `~/.diskclean/`，旧记录可以继续撤销。后台在关窗 10 分钟后、没有任务时停掉，App 退出时也跟着停。
- **FreezeGuard**（0.3.0 起）：只并了窗口（`FreezeGuard.swift`）。守护仍是独立的系统服务 `com.jason.freezeguard`，AI内存 退出或更新都不影响它。守护源码备份在 `freezeguard/`；本机已经装好，平时不要重跑 `install.sh`（会把「登录项」里显示的名字改回 python3）。
- 开发测试：`--open <栏目>` 直接打开窗口（`memory`、`disk`、`freezeGuard`……，`diskclean` 是磁盘清理窗口），这样启动的不碰登录项、不自动更新、不自动清内存。

## MCP (for Claude)

`LLMMemCleaner --mcp` runs the app as an MCP server over stdio (name `memclean`), without opening the menu bar UI.
Tools: `memory_overview`, `list_processes`, `list_llm`, `list_reclaimable` (read-only), and `free_memory` / `terminate_process`
(preview by default; pass `confirm: true` to act); disk: `disk_overview`, `scan_usage`, `list_cleanable`, `recent_actions`
(read-only), `trash_items`, `undo_action` (preview first); guard: `freeze_guard_status`, `freeze_guard_events` (read-only).
The same tools work from the shell: `LLMMemCleaner --tools`, `LLMMemCleaner --tool disk_overview`. Connect it with:

```bash
claude mcp add -s user memclean -- "$HOME/Applications/AI内存.app/Contents/MacOS/LLMMemCleaner" --mcp
```

## 后台出错上报 / Background error reporting

后台自己出的错（没人在等结果）报给 MCP 网关的统一错误队列（`~/.claude/snippets/MCP-SPEC.md` 第 11 节），反复出现的由网关交给 Claude 在 `autofix/` 分支修。代码在 `Sources/LLMMemCleaner/ErrorReport.swift`，经 `McpKit.reportError(app: "memclean", …)` 发出（10 秒内同一条只报一次，网关没开就算了）：

| kind | 什么时候报 |
|---|---|
| 自动检查更新 | 每 6 小时的自动检查 GitHub 版本失败（超时、连不上、GitHub 403/429/5xx 标为临时错误） |
| 自动安装更新 | 自动下载安装新版失败 |
| 自动释放内存 | 内存紧张时自动卸载模型（Ollama / LM Studio）、停模型服务、停 Colima 没做成 |

不报：经 MCP 调用直接返回给调用方的错（网关自己记）、手动点按钮出的错（界面上看得到）、取消、直接结束进程失败（多半是没权限或进程已退出）。
