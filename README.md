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
| **Disk 磁盘** | Free space, read/write throughput, per-app disk I/O; scan Ollama / Hugging Face / LM Studio models and caches; one-click cache cleaning |
| **Network 网络** | Speed test (`networkQuality`), Wi-Fi signal, DNS flush + DHCP renew with before/after test, per-process traffic with stop button |
| **Startup 启动项** | Login items, LaunchAgents, LaunchDaemons and Homebrew services with on/off toggles; crazy cleanup turns off updaters, leftovers and other non-essential items in one click, with undo; launch-at-login for this app |
| **Menu 菜单栏** | Third-party menu bar apps; crazy clear quits them (and optionally stops them opening at login) in one click |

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

- Quitting apps tries a normal quit first and force-quits after 5 seconds; unsaved work may be lost.
- One-click cache cleaning permanently deletes the contents of `~/Library/Caches/*` (except `com.apple.*`) plus Xcode DerivedData, npm, pip, uv and Gradle caches. Models are never touched by it.
- Changing system daemons, the GPU limit or network settings prompts for an administrator password.

## MCP (for Claude)

`LLMMemCleaner --mcp` runs the app as an MCP server over stdio (name `memclean`), without opening the menu bar UI.
Tools: `memory_overview`, `list_processes`, `list_llm`, `list_reclaimable` (read-only), and `free_memory` / `terminate_process`
(preview by default; pass `confirm: true` to act). Connect it with:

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
