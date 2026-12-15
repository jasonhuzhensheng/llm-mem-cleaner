import AppKit
import SwiftUI

/// 防卡死（FreezeGuard）的窗口部分。真正干活的是独立的系统后台守护（源码在 freezeguard/，root 身份由 launchd 常驻），
/// 这里只读它写的日志，所以 AI内存 退出、更新都不影响守护。
enum FreezeGuard {
    static let blackboxPath = "/Library/Logs/FreezeGuard/blackbox.log"
    static let eventsPath = "/Library/Logs/FreezeGuard/events.log"
    static let heartbeatPath = "/private/var/tmp/freezeguard/heartbeat.json"
    static let configPath = "/Library/Application Support/FreezeGuard/config.json"

    /// 这台 Mac 没装守护就不显示「防卡死」这一栏
    static let installed = FileManager.default.fileExists(atPath: configPath)

    struct ProcRow: Identifiable {
        let proc: String, pid: Int32, software: String
        let value: String          // 原始数值（"67.0 GB" 或 "84%"）
        var memPercent: Double?
        var id: String { "\(pid)|\(proc)" }
    }

    struct Event: Identifiable {
        let id: Int                // 在日志里倒数第几条
        let time: String, kind: String, title: String, detail: String
    }

    struct Snapshot {
        var daemonAlive = false
        var probeAlive = false
        var uiLatency = 0.0
        var uiStall = 0.0
        var dryRun = false
        var topMem: [ProcRow] = []
        var topCPU: [ProcRow] = []
        var lastRecord = ""
        var events: [Event] = []

        /// 24 小时内真的结束过程序
        var recentKill: Event? {
            let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"
            let cutoff = Date().addingTimeInterval(-24 * 3600)
            return events.first { $0.kind == "kill" && (f.date(from: $0.time) ?? .distantPast) > cutoff }
        }
    }

    enum Badge: String { case none, killed, down }

    /// 菜单栏图标角标：只看守护在不在、最近有没有出手，每 30 秒一次
    static func badge() async -> Badge {
        guard installed else { return .none }
        return await Task.detached(priority: .utility) {
            if !daemonAlive() { return .down }
            return Snapshot(events: events(limit: 50)).recentKill == nil ? .none : .killed
        }.value
    }

    static func snapshot() async -> Snapshot {
        await Task.detached(priority: .utility) { snapshotNow() }.value
    }

    static func snapshotNow() -> Snapshot {
        var s = Snapshot()
        s.daemonAlive = daemonAlive()
        if let o = json(heartbeatPath) {
            let now = Date().timeIntervalSince1970
            s.probeAlive = now - (o["written_at"] as? Double ?? 0) < 15
            s.uiLatency = o["latency"] as? Double ?? 0
            if o["in_flight"] as? Bool == true, let t = o["probe_started"] as? Double { s.uiStall = now - t }
        }
        s.dryRun = json(configPath)?["dry_run"] as? Bool ?? false
        let last = tail(blackboxPath, maxBytes: 8192).last ?? ""
        s.lastRecord = String(last.prefix(19))
        s.topMem = parseList(last, section: "内存", memory: true)
        s.topCPU = parseList(last, section: "CPU", memory: false)
        s.events = events(limit: 50)
        return s
    }

    /// 守护每 10 秒写一条黑匣子：刚写过就是活着；没写（例如刚睡醒）再查进程
    static func daemonAlive() -> Bool {
        if let m = (try? FileManager.default.attributesOfItem(atPath: blackboxPath))?[.modificationDate] as? Date,
           Date().timeIntervalSince(m) < 40 { return true }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        p.arguments = ["-f", "FreezeGuard/freezeguardd.py"]
        p.standardOutput = FileHandle.nullDevice
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    static func json(_ path: String) -> [String: Any]? {
        guard let d = FileManager.default.contents(atPath: path) else { return nil }
        return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
    }

    static func tail(_ path: String, maxBytes: Int) -> [String] {
        guard let h = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? h.close() }
        let end = (try? h.seekToEnd()) ?? 0
        let cut = end > UInt64(maxBytes)
        try? h.seek(toOffset: cut ? end - UInt64(maxBytes) : 0)
        var lines = String(decoding: h.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n").map(String.init)
        if cut, !lines.isEmpty { lines.removeFirst() }
        return lines
    }

    private static func parseBytes(_ s: String) -> Double? {
        let parts = s.split(separator: " ")
        guard parts.count == 2, let v = Double(parts[0]) else { return nil }
        switch parts[1] {
        case "GB": return v * 1_073_741_824
        case "MB": return v * 1_048_576
        default: return nil
        }
    }

    /// 黑匣子一行里的「内存: 名[pid]{软件}=67.0 GB（70%）, …」
    static func parseList(_ line: String, section: String, memory: Bool) -> [ProcRow] {
        guard let r = line.range(of: "| " + section + ": ") else { return [] }
        let rest = line[r.upperBound...].split(separator: "|").first ?? ""
        let total = Double(ProcessInfo.processInfo.physicalMemory)
        return rest.components(separatedBy: ", ").compactMap { item in
            let parts = item.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { return nil }
            let key = String(parts[0])
            let value = String(parts[1].split(separator: "（").first ?? parts[1]).trimmingCharacters(in: .whitespaces)
            var proc = key, pid: Int32 = 0, logged: String?
            if let m = key.wholeMatch(of: #/(.*)\[(\d+)\](?:\{(.*)\})?/#) {
                proc = String(m.1)
                pid = Int32(m.2) ?? 0
                logged = m.3.map(String.init)
            }
            // 进程还在就实时解析；已经退出了用黑匣子里记下的软件名
            let alive = pid > 0 && (kill(pid, 0) == 0 || errno == EPERM)
            let software = alive ? AppResolver.softwareName(pid: pid, procName: proc) : (logged ?? proc)
            var row = ProcRow(proc: proc, pid: pid, software: software, value: value)
            if memory, let b = parseBytes(value), total > 0 { row.memPercent = b / total * 100 }
            return row
        }
    }

    /// 最近的处理记录，新的在前
    static func events(limit: Int) -> [Event] {
        var out: [Event] = []
        for (i, line) in tail(eventsPath, maxBytes: 128 * 1024).reversed().enumerated() {
            guard let o = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  let e = event(i, o) else { continue }
            out.append(e)
            if out.count >= limit { break }
        }
        return out
    }

    private static func event(_ id: Int, _ o: [String: Any]) -> Event? {
        let kind = o["kind"] as? String ?? ""
        func make(_ title: String, _ detail: String = "") -> Event {
            Event(id: id, time: o["time"] as? String ?? "", kind: o["result"] as? String == "dry_run" ? "dry_run" : kind,
                  title: title, detail: detail)
        }
        switch kind {
        case "kill":
            let label = o["label"] as? String ?? o["name"] as? String ?? "?"
            let verb = o["result"] as? String == "dry_run" ? tr("（演习，未结束）", "(dry run, not stopped)") : tr("已结束", "stopped")
            return make("\(label) \(verb)",
                        "\(o["reason"] as? String ?? "")　\(tr("占用", "Memory")) \(o["footprint"] as? String ?? "?")　PID \(o["pid"] ?? "?")")
        case "forced_shutdown_detected":
            return make(tr("检测到上次强制关机", "The last shutdown was forced"),
                        (o["last_blackbox"] as? String ?? "").components(separatedBy: " | ").dropFirst().joined(separator: "\n"))
        case "restart_windowserver":
            return make(tr("屏幕卡死，已重启图形界面", "Screen frozen; restarted WindowServer"),
                        tr("连续 \(o["stall_sec"] ?? "?") 秒无响应", "No response for \(o["stall_sec"] ?? "?") s"))
        case "ui_stall_no_culprit":
            return make(tr("屏幕卡顿，没找到可结束的进程", "Screen stalled; nothing to stop was found"),
                        tr("卡了 \(o["stall_sec"] ?? "?") 秒　GPU \(o["gpu"] ?? "?")%　可用内存 \(o["free_pct"] ?? "?")%",
                           "\(o["stall_sec"] ?? "?") s · GPU \(o["gpu"] ?? "?")% · \(o["free_pct"] ?? "?")% memory free"))
        case "start":
            return make(tr("守护进程启动", "Guard started"))
        case "error":
            return make(tr("守护进程出错", "Guard error"), String((o["trace"] as? String ?? "").suffix(200)))
        default:
            return nil
        }
    }

    /// 改守护的设置要管理员密码；改完重启守护让它生效
    static func dryRunCommand(_ on: Bool, config: String = configPath) -> String {
        let py = "import json;p='\(config)';c=json.load(open(p));c['dry_run']=\(on ? "True" : "False");json.dump(c,open(p,'w'),ensure_ascii=False,indent=2)"
        return "/usr/bin/python3 -c \"\(py)\""
    }

    static func setDryRun(_ on: Bool) async -> Bool {
        await Shell.runAsAdmin(dryRunCommand(on) + " && /bin/launchctl kickstart -k system/com.jason.freezeguard")?.status == 0
    }

    static func openLog(_ path: String) {
        NSWorkspace.shared.open([URL(fileURLWithPath: path)],
                                withApplicationAt: URL(fileURLWithPath: "/System/Applications/Utilities/Console.app"),
                                configuration: NSWorkspace.OpenConfiguration())
    }

    // MARK: MCP（只读）

    static var tools: [McpTool] {
        [
            McpTool(name: "freeze_guard_status",
                    description: "防卡死守护（FreezeGuard）的状态：守护和屏幕探针在不在运行、屏幕有没有卡住、是不是演习模式、最后一条黑匣子记录里占内存和 CPU 最多的软件、24 小时内有没有自动结束过程序。只读，1 秒内返回。",
                    meta: ["capability": "防卡死状态"]) { _ in
                guard installed else { return .fail("这台 Mac 没装 FreezeGuard 守护") }
                let s = snapshotNow()
                func rows(_ r: [ProcRow]) -> [[String: Any]] {
                    r.map { ["software": $0.software, "process": $0.proc, "pid": Int($0.pid), "value": $0.value] }
                }
                var d: [String: Any] = ["daemon_running": s.daemonAlive, "probe_running": s.probeAlive,
                                        "screen_stall_sec": Int(s.uiStall), "dry_run": s.dryRun,
                                        "last_record": s.lastRecord, "top_memory": rows(s.topMem), "top_cpu": rows(s.topCPU),
                                        "blackbox_log": blackboxPath]
                if let k = s.recentKill { d["killed_in_24h"] = ["time": k.time, "title": k.title, "detail": k.detail] }
                return .json(d)
            },
            McpTool(name: "freeze_guard_events",
                    description: "防卡死守护的处理记录（新的在前）：快卡死时自动结束了哪个软件、为什么、占了多少内存；检测到的强制关机和关机前谁在吃内存；屏幕卡顿。只读。查死机原因先看这个。",
                    properties: ["limit": .integer("最多几条，默认 20，最多 200"),
                                 "include_start": .boolean("是否包括守护启动记录，默认 false")],
                    meta: ["capability": "防卡死记录"]) { args in
                guard installed else { return .fail("这台 Mac 没装 FreezeGuard 守护") }
                let all = args.bool("include_start") ?? false
                let list = events(limit: 5000).filter { all || $0.kind != "start" }
                    .prefix(max(1, min(args.int("limit") ?? 20, 200)))
                return .json(["count": list.count,
                              "events": list.map { ["time": $0.time, "kind": $0.kind, "title": $0.title, "detail": $0.detail] }])
            },
        ]
    }
}

// MARK: - 界面

struct FreezeGuardTab: View {
    @Bindable var model: MonitorModel
    @State private var showStarts = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let s = model.freeze {
                header(s)
                HStack(spacing: 20) {
                    BigNumber(title: tr("系统可用内存", "Memory free"), value: "\(model.stats.pressureFreePercent)%")
                    BigNumber(title: tr("交换区", "Swap"), value: formatBytes(model.stats.swapUsed))
                    BigNumber(title: "GPU", value: "\(model.gpu.utilization)%")
                    BigNumber(title: tr("屏幕响应", "Screen latency"),
                              value: s.probeAlive ? String(format: "%.0f ms", s.uiLatency * 1000) : "—")
                }
                Divider()
                HStack(alignment: .top, spacing: 16) {
                    list(tr("占内存最多", "Top memory"), s.topMem)
                    list(tr("占 CPU 最多", "Top CPU"), s.topCPU)
                }
                Divider()
                events(s)
                Divider()
                controls(s)
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity)
            }
        }
    }

    private func header(_ s: FreezeGuard.Snapshot) -> some View {
        let free = model.stats.pressureFreePercent
        let bad = s.uiStall >= 5 || free <= 10
        let warn = model.stats.pressure != .normal || free <= 25
        let (icon, color, text): (String, Color, String) =
            !s.daemonAlive ? ("xmark.shield.fill", .red, tr("守护进程没有运行", "The guard isn't running"))
            : bad ? ("exclamationmark.shield.fill", .red, tr("接近卡死，守护随时会出手", "Close to freezing; the guard may step in"))
            : warn ? ("exclamationmark.shield.fill", .orange, tr("资源偏紧，守护正在盯着", "Resources are tight; the guard is watching"))
            : ("checkmark.shield.fill", .green, tr("防卡死守护运行正常", "Freeze guard is running"))
        return HStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 28)).foregroundStyle(color)
            VStack(alignment: .leading, spacing: 2) {
                Text(text).font(.headline)
                Text(tr("快卡死时自动结束占用最多的软件，并弹窗告诉你是谁。", "Stops the heaviest app when the Mac is about to freeze, and tells you which.")
                     + (s.probeAlive ? "" : tr(" 屏幕探针未运行。", " Screen probe not running."))
                     + (s.dryRun ? tr(" 现在是演习模式，只报警。", " Dry run: alerts only.") : ""))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func list(_ title: String, _ rows: [FreezeGuard.ProcRow]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            SectionTitle(text: title)
            if rows.isEmpty { Text(tr("暂无记录", "No record")).font(.caption).foregroundStyle(.secondary) }
            ForEach(rows.prefix(6)) { r in
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(r.software).font(.callout).lineLimit(1)
                        if r.software != r.proc {
                            Text(r.proc).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }
                    }
                    Spacer(minLength: 6)
                    Text(r.value).font(.callout.monospacedDigit())
                        .foregroundStyle((r.memPercent ?? 0) >= 50 ? Color.red : (r.memPercent ?? 0) >= 25 ? .orange : .primary)
                }
                .help("PID \(r.pid) · \(AppResolver.path(r.pid))")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func events(_ s: FreezeGuard.Snapshot) -> some View {
        let shown = showStarts ? s.events : s.events.filter { $0.kind != "start" }
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                SectionTitle(text: tr("处理记录", "History"))
                Spacer()
                Toggle(tr("显示启动记录", "Show starts"), isOn: $showStarts).toggleStyle(.checkbox).font(.caption)
            }
            if shown.isEmpty {
                Text(tr("还没有出过手。", "It hasn't had to step in yet.")).font(.caption).foregroundStyle(.secondary)
            }
            ForEach(shown) { e in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Circle().fill(e.kind == "kill" ? Color.red : e.kind == "start" ? .gray : .orange).frame(width: 7, height: 7)
                        Text(e.title).font(.callout).fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Text(e.time).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    if !e.detail.isEmpty {
                        Text(e.detail).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true).padding(.leading, 15)
                    }
                }
            }
        }
    }

    private func controls(_ s: FreezeGuard.Snapshot) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(tr("演习模式（只报警，不结束软件；修改要管理员密码）", "Dry run (alerts only; changing it needs an admin password)"),
                   isOn: Binding(get: { s.dryRun }, set: { on in Task { await model.setFreezeDryRun(on) } }))
                .toggleStyle(.checkbox).font(.callout).disabled(model.busy)
            HStack {
                Button(tr("黑匣子日志", "Black box log")) { FreezeGuard.openLog(FreezeGuard.blackboxPath) }
                Button(tr("处理记录日志", "History log")) { FreezeGuard.openLog(FreezeGuard.eventsPath) }
                Spacer()
                Text(tr("最后记录 ", "Last record ") + s.lastRecord).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            }
            .controlSize(.small)
        }
    }
}
