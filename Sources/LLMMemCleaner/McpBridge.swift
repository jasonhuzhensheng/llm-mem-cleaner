import AppKit
import Darwin
import Foundation

/// `LLMMemCleaner --mcp`: the app as its own MCP server over stdin/stdout (spec: ~/.claude/snippets/MCP-SPEC.md).
/// Everything is measured inside this process, so it needs neither the menu bar app nor a local port.
/// The JSON-RPC loop runs on a background thread; the main thread keeps a run loop going so
/// @MainActor scans and NSWorkspace's running-app list keep working.
enum McpBridge {
    static let name = "memclean"

    /// Kept for the life of the MCP process so idle detection gets a longer baseline on later calls.
    nonisolated(unsafe) private static let tracker = IdleTracker()

    static func runIfRequested() {
        let modes = ["--mcp", "--tool", "--tools"]   // --tool / --tools：同一套工具的命令行用法
        guard CommandLine.arguments.contains(where: modes.contains) else { return }
        L10n.current = .zh
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        let t = Thread {
            McpKit.handleCommandLine(name: name, title: "AI内存", version: version, instructions: """
                本机清理工具「AI内存」（原 LLMMemCleaner，已并入 AI磁盘清理 和 FreezeGuard 的窗口），管三件事：\
                ① 内存：查看内存占用（总量、压力、按应用/进程排行、本地大模型占用），\
                找出可以释放的内存并执行。先调 memory_overview 看整体；想腾内存时调 list_reclaimable 拿到可释放项的 id，\
                再用 free_memory 先预览、带 confirm: true 才执行。单个进程用 terminate_process（同样先预览）。\
                ② 磁盘：先用 disk_overview 看空间，scan_usage 查哪里占得多，list_cleanable 列出可清理的缓存、构建产物和大文件；\
                用 trash_items 移到废纸篓（先预览，confirm: true 才执行，执行前先让用户确认），undo_action 可撤销。\
                ③ 防卡死：freeze_guard_status 看守护状态，freeze_guard_events 看它结束过哪些软件、上次死机前谁在吃内存。
                """, tools: tools)
        }
        t.stackSize = 8 << 20
        t.start()
        while true { RunLoop.main.run(mode: .default, before: .distantFuture) }
    }

    // MARK: - Tools

    static var tools: [McpTool] {
        [
            McpTool(name: "memory_overview",
                    description: "整机内存概况：总量、已用、可用、wired、压缩、交换、内存压力，外加占用最多的软件（所有进程都算，按软件归类，detail 写明是哪个进程和脚本）、最近内存快满时是谁占的（recent_peaks）和本地大模型。约 1 秒。",
                    properties: ["top": .integer("列出前几个应用，默认 8")],
                    meta: ["capability": "内存概况"]) { args in
                .json(overview(top: args.int("top") ?? 8))
            },
            McpTool(name: "list_processes",
                    description: "按内存占用排行。应用会把它的所有辅助进程（浏览器渲染进程等）合并计算；后台进程按可执行文件名合并。返回 pid、内存（GB）、是否可由本工具结束。约 1 秒。",
                    properties: ["limit": .integer("返回条数，默认 20"),
                                 "kind": .enumeration(["all", "apps", "background"], "只看应用、只看后台进程，或全部（默认）")],
                    meta: ["capability": "内存排行"]) { args in
                .json(processes(limit: args.int("limit") ?? 20, kind: args.string("kind") ?? "all"))
            },
            McpTool(name: "list_llm",
                    description: "本地大模型：已加载的模型（Ollama、LM Studio、MLX-Serve、llama.cpp、mlx-lm、Python 引擎等）及其内存、上下文长度、进程，和正在运行的模型服务。还给出按当前可用内存能放下多大的模型。",
                    properties: [:],
                    meta: ["capability": "看本地大模型"]) { _ in
                .json(llm())
            },
            McpTool(name: "list_reclaimable",
                    description: "列出可以释放内存的项（空闲的模型可卸载、没加载模型的模型服务、Colima 虚拟机、大的后台进程、不在前台的大应用），每项带 id、预计能省的内存、是否空闲、是否推荐，以及推荐项合计。首次调用要采样 CPU 约 3 秒判断是否空闲。只查看不执行。",
                    properties: [:],
                    meta: ["capability": "找可释放"]) { _ in
                .json(reclaimable())
            },
            McpTool(name: "free_memory",
                    description: "释放 list_reclaimable 给出的项：卸载模型、停止模型服务/虚拟机、结束后台进程、退出应用（只礼貌退出，没退掉的不强制，结果里 ok 为 false）。不带 confirm 只预览将要做什么；带 confirm: true 才执行，并返回释放前后的可用内存。退出应用可能丢未保存的内容；推荐项里有应用或大的后台进程时，先跟用户确认再执行。",
                    properties: ["ids": .stringArray("要释放的项，list_reclaimable 返回的 id（必填）"),
                                 "confirm": .boolean("true 才真正执行，默认 false（只预览）")],
                    required: ["ids"], readOnly: false,
                    meta: ["capability": "释放内存"]) { args in
                freeMemory(ids: args.strings("ids"), confirm: args.bool("confirm") ?? false)
            },
            McpTool(name: "terminate_process",
                    description: "结束当前用户的单个进程（按 pid）。应用先礼貌退出，其他进程发 SIGTERM；force: true 则强制（应用 forceTerminate / SIGKILL）。系统进程、桌面组件（Finder、Dock 等）和本工具自己不允许。不带 confirm 只预览。",
                    properties: ["pid": .integer("进程号，来自 list_processes"),
                                 "force": .boolean("强制结束，默认 false"),
                                 "confirm": .boolean("true 才真正执行，默认 false（只预览）")],
                    required: ["pid"], readOnly: false,
                    meta: ["capability": "结束进程"]) { args in
                guard let n = args.int("pid") else { return .fail("缺少 pid，或数值超出范围") }
                guard let pid = pid_t(exactly: n) else { return .fail("pid 超出范围") }
                return terminate(pid: pid, force: args.bool("force") ?? false, confirm: args.bool("confirm") ?? false)
            },
        ] + DiskClean.tools + FreezeGuard.tools
    }

    // MARK: - Implementations

    /// Two decimals without binary float noise in the JSON (1.31, not 1.3100000000000001).
    private static func gb(_ b: UInt64) -> NSDecimalNumber { NSDecimalNumber(string: String(format: "%.2f", Double(b) / Double(GB))) }

    /// This process's ancestors (the Claude app / CLI that launched us): never offered for freeing.
    private static let ancestors: Set<pid_t> = {
        var out: Set<pid_t> = []
        var pid = getppid()
        while pid > 1, out.insert(pid).inserted {
            var info = proc_bsdinfo()
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) > 0 else { break }
            pid = pid_t(info.pbi_ppid)
        }
        return out
    }()

    private static func isClient(_ app: NSRunningApplication) -> Bool {
        ancestors.contains(app.processIdentifier) || (app.bundleIdentifier ?? "").hasPrefix("com.anthropic.")
    }

    /// Runs main-actor async work from the (background) JSON-RPC thread.
    private static func onMain<T>(_ work: @escaping @MainActor () async -> T) -> T {
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var out: T?
        Task { @MainActor in out = await work(); sem.signal() }
        sem.wait()
        return out!
    }

    private static func apps() -> [AppUsage] {
        onMain { AppSampler().sample() }.sorted { $0.footprint > $1.footprint }
    }

    private static func memoryDict() -> [String: Any] {
        let s = MemoryStats.current()
        let pressure: String
        switch s.pressure {
        case .normal: pressure = "正常"
        case .warning: pressure = "偏高"
        case .critical: pressure = "紧张"
        }
        return ["total_gb": gb(s.total), "used_gb": gb(s.used), "available_gb": gb(s.available),
                "reclaimable_by_os_gb": gb(s.reclaimable), "wired_gb": gb(s.wired),
                "compressed_gb": gb(s.compressed), "swap_used_gb": gb(s.swapUsed),
                "used_percent": Int(Double(s.used) / Double(max(s.total, 1)) * 100),
                "pressure": pressure, "pressure_free_percent": s.pressureFreePercent]
    }

    private static func modelDicts(_ models: [RunningModel]) -> [[String: Any]] {
        models.map { m in
            var d: [String: Any] = ["name": m.name, "runtime": m.engine ?? m.runtime.rawValue, "pids": m.pids]
            if let v = m.memory { d["memory_gb"] = gb(v) }
            if let v = m.fileSize, v > 0 { d["file_gb"] = gb(v) }
            if let v = m.contextLength { d["context_length"] = v }
            if let v = m.port { d["port"] = v }
            return d
        }
    }

    static func overview(top: Int) -> [String: Any] {
        let models = onMain { await RunningModels.scan() }
        let services = LLMServices.scan()
        let llmBytes = models.reduce(UInt64(0)) { $0 + ($1.memory ?? 0) }
        return ["memory": memoryDict(),
                "top_apps": onMain { await MemoryHogs.sample() }.prefix(max(top, 0)).map {
                    ["name": $0.name, "pid": Int($0.biggest), "memory_gb": gb($0.bytes), "processes": $0.pids.count, "detail": $0.detail]
                },
                "recent_peaks": MemoryPeak.load().map {
                    ["time": $0.at.formatted(.iso8601), "name": $0.name, "memory_gb": gb($0.bytes), "detail": $0.detail]
                },
                "llm": ["loaded_models": modelDicts(models), "models_memory_gb": gb(llmBytes),
                        "services": services.map { ["name": $0.name, "memory_gb": gb($0.memory)] }]]
    }

    private static let protectedNames: Set<String> = [
        "Finder", "Dock", "SystemUIServer", "ControlCenter", "NotificationCenter", "WindowManager",
        "loginwindow", "WallpaperAgent", "Spotlight", "launchd", "kernel_task", "WindowServer",
    ]

    /// Whether terminate_process may touch this pid, and why not.
    private static func refusal(_ pid: pid_t) -> String? {
        if pid <= 1 { return "系统进程，不允许" }
        if pid == getpid() { return "这是 MCP 自己" }
        if ancestors.contains(pid) { return "这是正在调用本工具的 Claude，不允许" }
        guard let path = executablePath(Int(pid)) else { return "找不到该进程，或无权访问" }
        let name = (path as NSString).lastPathComponent
        var info = proc_bsdinfo()
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) > 0 else { return "无法读取进程信息" }
        if info.pbi_uid != getuid() { return "不是当前用户的进程（\(name)），不允许" }
        if protectedNames.contains(name) { return "\(name) 是桌面组件，结束会让界面出问题" }
        if Protected.isProtected(pid: pid) { return "\(name) 提供网络访问或属于 Claude，结束会让 Claude 连不上 API，不允许" }
        if Protected.isOwnBackend(pid: pid) { return "\(name) 是 AI作图 的后台，结束会丢正在出的图和视频，不允许" }
        if ProcessOrigin.of(path: path, pid: Int(pid)) == .system { return "\(name) 是 macOS 系统进程，不允许" }
        if let app = NSRunningApplication(processIdentifier: pid),
           AppSampler.protectedBundleIDs.contains(app.bundleIdentifier ?? "") { return "\(name) 受保护" }
        return nil
    }

    static func processes(limit: Int, kind: String) -> [String: Any] {
        var rows: [[String: Any]] = []
        let appList = apps()
        if kind != "background" {
            for a in appList {
                rows.append(["type": "app", "name": a.name, "pid": Int(a.id), "memory_gb": gb(a.footprint),
                             "processes": a.processCount,
                             "can_terminate": refusal(a.id) == nil && !isClient(a.app), "bytes": a.footprint])
            }
        }
        if kind != "apps" {
            let bg = onMain { await BackgroundProcesses.sample(excluding: Set(appList.map(\.id))) }
            for g in bg {
                let ok = g.kind == .own && g.origin == .user && g.pids.allSatisfy { refusal($0) == nil }
                var d: [String: Any] = ["type": "background", "name": g.name, "pids": g.pids.map(Int.init),
                                        "memory_gb": gb(g.bytes), "can_terminate": ok, "bytes": g.bytes]
                if g.approximate { d["approximate"] = true }
                if g.kind == .respawns { d["note"] = "系统会自动重启它" }
                rows.append(d)
            }
        }
        rows.sort { ($0["bytes"] as? UInt64 ?? 0) > ($1["bytes"] as? UInt64 ?? 0) }
        let out = rows.prefix(max(limit, 1)).map { r -> [String: Any] in var r = r; r["bytes"] = nil; return r }
        return ["memory": memoryDict(), "processes": Array(out)]
    }

    static func llm() -> [String: Any] {
        let models = onMain { await RunningModels.scan() }
        let services = LLMServices.scan()
        let s = MemoryStats.current()
        let free = s.available > systemReserve ? s.available - systemReserve : 0
        return ["loaded_models": modelDicts(models),
                "services": services.map { sv -> [String: Any] in
                    ["name": sv.name, "memory_gb": gb(sv.memory), "pids": sv.pids, "daemons": sv.daemons, "has_app": sv.hasApp]
                },
                "available_gb": gb(s.available),
                "fits_now_q4": ModelTier.all.filter { $0.requiredBytes <= free }.map(\.name),
                "note": "fits_now_q4 按 Q4_K_M 估算，并给系统留 4 GB"]
    }

    private static func scanCandidates() -> [OptimizeCandidate] {
        onMain {
            let models = await RunningModels.scan()
            let services = LLMServices.scan()
            let apps = AppSampler().sample()
            return await MemoryOptimizer.candidates(models: models, services: services, apps: apps, tracker: tracker)
        }.filter { c in
            switch c.action {
            case .quitApp(let app): return !isClient(app)
            case .stopProcesses(let pids): return !pids.contains(where: ancestors.contains)
            default: return true
            }
        }.map { c in
            // Workers launched by an app (python running a script inside some .app) belong to that app:
            // stopping them breaks it, so never pre-recommend them.
            guard case .stopProcesses(let pids) = c.action,
                  let owner = pids.lazy.compactMap({ appOwner(Int($0)) }).first else { return c }
            return OptimizeCandidate(id: c.id, title: c.title, detail: c.detail + " · 属于 \(owner) 的工作进程，结束会影响该应用",
                                     memory: c.memory, action: c.action, recommended: false, automatic: false)
        }
    }

    /// Name of the .app a process's command line points into, e.g. "AI作图" for `python …/AI作图.app/…/worker.py`.
    private static func appOwner(_ pid: Int) -> String? {
        guard let args = RunningModels.processArguments(pid) else { return nil }
        for arg in args {
            guard let r = arg.range(of: ".app/") ?? (arg.hasSuffix(".app") ? arg.range(of: ".app") : nil) else { continue }
            return ((String(arg[..<r.lowerBound]) as NSString).lastPathComponent)
        }
        return nil
    }

    private static func actionLabel(_ a: OptimizeCandidate.Action) -> String {
        switch a {
        case .unloadModel: "卸载模型"
        case .stopService: "停止模型服务"
        case .stopColima: "停止 Colima 虚拟机"
        case .stopProcesses: "结束后台进程（SIGTERM）"
        case .quitApp: "退出应用（未保存的内容可能丢失）"
        }
    }

    private static func kind(_ a: OptimizeCandidate.Action) -> String {
        switch a {
        case .unloadModel: "model"
        case .stopService: "service"
        case .stopColima: "vm"
        case .stopProcesses: "process"
        case .quitApp: "app"
        }
    }

    private static func candidateDict(_ c: OptimizeCandidate) -> [String: Any] {
        ["id": c.id, "title": c.title, "detail": c.detail, "action": actionLabel(c.action),
         "memory_gb": gb(c.memory), "recommended": c.recommended, "kind": kind(c.action)]
    }

    static func reclaimable() -> [String: Any] {
        let cs = scanCandidates()
        let rec = cs.filter(\.recommended)
        return ["memory": memoryDict(),
                "items": cs.map(candidateDict),
                "recommended_total_gb": gb(rec.reduce(0) { $0 + $1.memory }),
                "all_total_gb": gb(cs.reduce(0) { $0 + $1.memory }),
                "next": "用 free_memory 传入 ids 预览，带 confirm: true 执行"]
    }

    static func freeMemory(ids: [String], confirm: Bool) -> McpResult {
        let cs = scanCandidates()
        guard !ids.isEmpty else { return .fail("请传入 ids（来自 list_reclaimable）。不会默认释放全部推荐项。") }
        let chosen = cs.filter { ids.contains($0.id) }
        let missing = ids.filter { id in !cs.contains { $0.id == id } }
        if chosen.isEmpty {
            return .json(["done": false, "message": "这些 id 已不在可释放列表里（可能已退出），请重新 list_reclaimable",
                          "missing": missing])
        }
        let total = chosen.reduce(UInt64(0)) { $0 + $1.memory }
        guard confirm else {
            return .json(["preview": true, "will_do": chosen.map(candidateDict), "estimated_free_gb": gb(total),
                          "missing": missing, "next": "确认后带 confirm: true 再调用一次"])
        }
        let before = MemoryStats.current().available
        var results: [[String: Any]] = []
        for c in chosen {
            let ok = onMain { await MemoryOptimizer.run(c) }
            results.append(["id": c.id, "title": c.title, "ok": ok])
        }
        Thread.sleep(forTimeInterval: 1.5)
        let after = MemoryStats.current().available
        return .json(["done": true, "results": results, "missing": missing,
                      "available_before_gb": gb(before), "available_after_gb": gb(after),
                      "freed_gb": gb(after > before ? after - before : 0)])
    }

    static func terminate(pid: pid_t, force: Bool, confirm: Bool) -> McpResult {
        if let why = refusal(pid) { return .fail(why) }
        let path = executablePath(Int(pid)) ?? ""
        let app = NSRunningApplication(processIdentifier: pid)
        let name = app?.localizedName ?? (path as NSString).lastPathComponent
        let bytes = AppSampler.rusage(pid)?.ri_phys_footprint ?? 0
        let how = app != nil ? (force ? "强制退出应用" : "礼貌退出应用（未保存的内容可能会弹窗询问）") : (force ? "SIGKILL" : "SIGTERM")
        guard confirm else {
            return .json(["preview": true, "pid": Int(pid), "name": name, "path": path, "memory_gb": gb(bytes),
                          "action": how, "next": "确认后带 confirm: true 再调用一次"])
        }
        if let app {
            _ = onMain { force ? app.forceTerminate() : app.terminate() }
        } else {
            kill(pid, force ? SIGKILL : SIGTERM)
        }
        var gone = false
        for _ in 0..<10 {
            Thread.sleep(forTimeInterval: 0.5)
            if kill(pid, 0) != 0 { gone = true; break }
        }
        return .json(["done": true, "pid": Int(pid), "name": name, "exited": gone,
                      "message": gone ? "已结束，约释放 \(formatBytes(bytes))" : "已发送退出请求，进程仍在运行（可能在等待保存，或可用 force: true）"])
    }
}
