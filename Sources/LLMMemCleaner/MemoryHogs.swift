import AppKit
import Darwin
import SwiftUI

/// 「谁在占内存」：把所有进程都算进去，按软件归类。
/// 应用列表只认装在 Dock 应用包里的进程；AI作图 这类 App 用外面的 Python 跑模型，几十 GB 会漏掉。
struct MemoryHog: Identifiable {
    let name: String                 // 软件名
    var bytes: UInt64 = 0
    var pids: [pid_t] = []
    var biggest: pid_t = 0           // 这个软件里占得最多的进程
    var biggestBytes: UInt64 = 0
    var biggestName = ""             // 进程名，是脚本就带上脚本名

    var id: String { name }

    /// 一句话说清是哪个进程；只有一个同名进程时不啰嗦
    var detail: String {
        if pids.count == 1 { return biggestName == name ? "PID \(biggest)" : "\(biggestName)（PID \(biggest)）" }
        return tr("\(pids.count) 个进程，最大的是 \(biggestName)（PID \(biggest)）\(formatBytes(biggestBytes))",
                  "\(pids.count) processes; largest is \(biggestName) (PID \(biggest)) \(formatBytes(biggestBytes))")
    }
}

enum MemoryHogs {
    /// 别的用户（root 等）的进程读不到准确占用，用 top 的 MEM 列（含压缩和换出的部分）；top 较慢，缓存一会儿。
    private static let lock = NSLock()
    private static var others: [pid_t: UInt64] = [:]
    private static var othersAt = Date.distantPast

    static func sample() async -> [MemoryHog] {
        let stale = lock.withLock { Date().timeIntervalSince(othersAt) > 15 }
        if stale, let out = await Shell.run("/usr/bin/top", ["-l", "1", "-o", "mem", "-n", "60", "-stats", "pid,mem"])?.output {
            let rows = parseTop(out)
            lock.withLock { others = rows; othersAt = Date() }
        }
        return await Task.detached(priority: .utility) { group() }.value
    }

    private static func group() -> [MemoryHog] {
        let system = lock.withLock { others }
        var groups: [String: MemoryHog] = [:]
        for pid in AppSampler.allPIDs() where pid > 0 {
            guard let bytes = AppSampler.rusage(pid)?.ri_phys_footprint ?? system[pid], bytes > 0 else { continue }
            let proc = processName(pid)
            var name = AppResolver.softwareName(pid: pid, procName: proc)
            if name == "claude" { name = "Claude Code" }  // 命令行那份，和桌面版 Claude 分开
            var g = groups[name] ?? MemoryHog(name: name)
            g.bytes += bytes
            g.pids.append(pid)
            if bytes > g.biggestBytes { g.biggest = pid; g.biggestBytes = bytes; g.biggestName = proc }
            groups[name] = g
        }
        return groups.values.map { g in
            var g = g
            if let s = script(g.biggest) { g.biggestName += " " + s }
            return g
        }.sorted { $0.bytes > $1.bytes }
    }

    private static func processName(_ pid: pid_t) -> String {
        if let n = executableName(Int(pid)) { return n }
        var buf = [CChar](repeating: 0, count: 256)
        return proc_name(pid, &buf, 256) > 0 ? String(cString: buf) : "PID \(pid)"
    }

    /// 「1234  88G+」→ 字节数
    static func parseTop(_ out: String) -> [pid_t: UInt64] {
        var rows: [pid_t: UInt64] = [:]
        for line in out.split(separator: "\n") {
            let f = line.split(separator: " ", omittingEmptySubsequences: true)
            guard f.count == 2, let pid = pid_t(f[0]), let b = bytes(String(f[1])) else { continue }
            rows[pid] = b
        }
        return rows
    }

    static func bytes(_ s: String) -> UInt64? {
        let t = s.trimmingCharacters(in: CharacterSet(charactersIn: "+-"))
        guard let unit = t.last, let shift = ["B": 0, "K": 10, "M": 20, "G": 30, "T": 40][String(unit)],
              let n = Double(t.dropLast()) else { return nil }
        return UInt64(n * Double(UInt64(1) << UInt64(shift)))
    }

    /// Python、node 这类解释器在跑哪个脚本。只取脚本文件名，不取参数（参数里可能有口令）。
    static func script(_ pid: pid_t) -> String? {
        for a in arguments(pid) {
            let file = (a as NSString).lastPathComponent
            if !file.hasPrefix("-"), ["py", "js", "mjs", "sh", "rb"].contains((file as NSString).pathExtension) { return file }
        }
        return nil
    }

    /// 程序的启动参数。只在内存里比对，不显示、不记录（里面可能有口令）。
    static func arguments(_ pid: pid_t) -> [String] {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return [] }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return [] }
        let argc = Int(buf.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        // 开头是参数个数，接着是程序路径和补零，再往后才是各个参数（环境变量排在参数后面，不看）
        return buf[4..<size].split(separator: 0, omittingEmptySubsequences: true).dropFirst().prefix(argc)
            .map { String(decoding: $0, as: UTF8.self) }
    }

    /// 能不能在这里结束：自己的、不是系统的、不提供网络也不属于 Claude，而且不是 Dock 应用（那些在应用列表里退出）
    static func canStop(_ h: MemoryHog) -> Bool {
        let pid = h.biggest
        guard pid > 1, pid != getpid(), kill(pid, 0) == 0, ProcessOrigin.of(pid: Int(pid)) == .user else { return false }
        return NSRunningApplication(processIdentifier: pid)?.activationPolicy != .regular
            && !Protected.isOwnBackend(pid: pid) && !Protected.isProtected(pid: pid) && !Protected.isProtected(pid: AppResolver.responsiblePid(pid))
    }
}

/// 内存快满时记一笔是谁占的：等人来看时，程序往往已经退出或被守护结束了。
struct MemoryPeak: Codable, Identifiable {
    var at: Date
    var name: String
    var detail: String
    var bytes: UInt64
    var id: Date { at }

    static let key = "memoryPeaks"
    /// 已用超过 80%，或系统自己报了压力，就算快满了。大量内存被压缩、换到硬盘时「已用」不一定高，所以两个都看。
    static func isHigh(_ s: MemoryStats) -> Bool {
        let set = UserDefaults.standard.double(forKey: "memoryPeakThreshold")
        var level: Int32 = 1
        var size = MemoryLayout<Int32>.size
        sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0)  // 1 正常 2 警告 4 危急
        return s.total > 0 && (Double(s.used) / Double(s.total) > (set > 0 ? set : 0.8) || level > 1)
    }

    static func load() -> [MemoryPeak] {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode([MemoryPeak].self, from: $0) } ?? []
    }

    /// 同一个软件 10 分钟内只留占得最多的那一笔，总共留 10 笔
    static func add(_ h: MemoryHog, to list: [MemoryPeak], now: Date = Date()) -> [MemoryPeak] {
        var list = list
        if let i = list.firstIndex(where: { $0.name == h.name && now.timeIntervalSince($0.at) < 600 }) {
            guard h.bytes > list[i].bytes else { return list }
            list.remove(at: i)
        }
        list.insert(MemoryPeak(at: now, name: h.name, detail: h.detail, bytes: h.bytes), at: 0)
        return Array(list.prefix(10))
    }

    static func save(_ list: [MemoryPeak]) {
        UserDefaults.standard.set(try? JSONEncoder().encode(list), forKey: key)
    }
}

struct MemoryHogsSection: View {
    @Bindable var model: MonitorModel
    @State private var pending: pid_t?

    private static let time: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "M-d HH:mm"; return f
    }()

    var body: some View {
        let total = max(model.stats.total, 1)
        VStack(alignment: .leading, spacing: 6) {
            SectionTitle(text: tr("谁在占内存", "What's using memory"))
            if model.hogs.isEmpty { ProgressView().controlSize(.small) }
            ForEach(model.hogs.prefix(8)) { h in row(h, share: Double(h.bytes) / Double(total)) }
            Text(tr("所有进程都算在内，按软件归类，包括显卡占用、被压缩和换到硬盘的部分，所以加起来可能超过「已用」。",
                    "Every process, grouped by app, including GPU, compressed and swapped memory, so the sum can exceed “used”."))
                .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !model.peaks.isEmpty {
                SectionTitle(text: tr("最近内存快满时，占得最多的", "Biggest user when memory last ran high")).padding(.top, 4)
                ForEach(model.peaks.prefix(3)) { p in
                    HStack(alignment: .firstTextBaseline) {
                        Text(Self.time.string(from: p.at)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 0) {
                            Text(p.name)
                            Text(p.detail).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }
                        Spacer()
                        Text(formatBytes(p.bytes)).font(.callout.monospacedDigit())
                    }
                }
            }
        }
    }

    private func row(_ h: MemoryHog, share: Double) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(h.name).fontWeight(share > 0.25 ? .semibold : .regular).lineLimit(1)
                Spacer()
                Text("\(formatBytes(h.bytes)) · \(Int((share * 100).rounded()))%").font(.callout.monospacedDigit())
                    .foregroundStyle(share > 0.5 ? .red : share > 0.25 ? .orange : .primary)
                if share > 0.1, MemoryHogs.canStop(h) { stop(h) }
            }
            ProgressView(value: min(share, 1)).tint(share > 0.5 ? .red : share > 0.25 ? .orange : .accentColor)
            Text(h.detail).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
        }
        .controlSize(.small)
    }

    /// 只结束占得最多的那个进程，先确认
    @ViewBuilder private func stop(_ h: MemoryHog) -> some View {
        if pending == h.biggest {
            Button(tr("确认结束 \(h.biggestName)", "Confirm: stop \(h.biggestName)")) {
                pending = nil
                kill(h.biggest, SIGTERM)
                Task { try? await Task.sleep(for: .seconds(1)); await model.refreshPanel() }
            }
            .tint(.red)
            Button(tr("取消", "Cancel")) { pending = nil }
        } else {
            Button(tr("结束", "Stop")) { pending = h.biggest }.disabled(model.busy)
        }
    }
}
