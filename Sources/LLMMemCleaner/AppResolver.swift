// 把进程 PID 解析成人能看懂的软件名：先找「负责这个进程的 App」（活动监视器同款接口），
// 找不到再用父进程链和内置的系统进程说明表。
import AppKit

enum AppResolver {
    private typealias RespFn = @convention(c) (pid_t) -> pid_t
    private static let respFn: RespFn? = {
        guard let sym = dlsym(dlopen(nil, RTLD_NOW), "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(sym, to: RespFn.self)
    }()
    private static var cache: [pid_t: (path: String, name: String)] = [:]
    private static let lock = NSLock()

    /// 已知进程 → 中文说明
    static let known: [(match: String, name: String)] = [
        ("WindowServer", "系统 · 屏幕显示"),
        ("kernel_task", "系统内核"),
        ("mds_stores", "系统 · 聚焦搜索索引"), ("mds", "系统 · 聚焦搜索索引"),
        ("mdworker", "系统 · 聚焦搜索索引"), ("corespotlightd", "系统 · 聚焦搜索索引"),
        ("managedcorespotlightd", "系统 · 聚焦搜索索引"),
        ("duetexpertd", "系统 · Siri 智能建议"),
        ("mediaanalysisd", "系统 · 照片/视频分析"), ("photoanalysisd", "系统 · 照片分析"),
        ("TGOnDeviceInferenceProviderService", "系统 · Apple 智能（本地模型）"),
        ("aned", "系统 · 神经网络引擎"),
        ("fileproviderd", "系统 · iCloud 云盘同步"), ("cloudd", "系统 · iCloud 同步"), ("bird", "系统 · iCloud 云盘"),
        ("backupd", "系统 · 时间机器备份"),
        ("softwareupdated", "系统 · 软件更新"),
        ("kavd", "卡巴斯基杀毒"), ("com.kaspersky", "卡巴斯基杀毒"), ("kav", "卡巴斯基杀毒"),
        ("llama-server", "llama.cpp 本地大模型"),
        ("ollama", "Ollama 本地大模型"),
        ("com.docker", "Docker"), ("qemu", "Docker / 虚拟机"),
        ("prl_", "Parallels 虚拟机"),
        ("expressvpn", "ExpressVPN"),
        ("istat", "iStat Menus"),
    ]

    static func responsiblePid(_ pid: pid_t) -> pid_t {
        guard let f = respFn else { return pid }
        let r = f(pid)
        return r > 0 ? r : pid
    }

    static func path(_ pid: pid_t) -> String {
        var buf = [CChar](repeating: 0, count: 4096)
        return proc_pidpath(pid, &buf, 4096) > 0 ? String(cString: buf) : ""
    }

    static func parent(_ pid: pid_t) -> pid_t {
        var info = proc_bsdinfo()
        let n = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size))
        return n > 0 ? pid_t(info.pbi_ppid) : 0
    }

    /// 路径里最外层的 .app 显示名
    static func appName(fromPath p: String) -> String? {
        guard let r = p.range(of: ".app/") ?? (p.hasSuffix(".app") ? p.range(of: ".app") : nil) else { return nil }
        let bundlePath = String(p[..<r.upperBound]).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let full = "/" + bundlePath
        if let b = Bundle(path: full) {
            if let n = b.localizedInfoDictionary?["CFBundleDisplayName"] as? String ?? b.infoDictionary?["CFBundleDisplayName"] as? String, !n.isEmpty { return n }
        }
        var name = FileManager.default.displayName(atPath: full)
        if name.hasSuffix(".app") { name = String(name.dropLast(4)) }
        return name
    }

    static func knownName(_ procName: String, path p: String) -> String? {
        for k in known where procName == k.match || procName.hasPrefix(k.match) || p.contains("/" + k.match) {
            return k.name
        }
        if p.contains("kaspersky") { return "卡巴斯基杀毒" }
        return nil
    }

    /// 返回所属软件名；和进程名一样时返回 nil
    static func softwareName(pid: pid_t, procName: String) -> String {
        lock.lock(); defer { lock.unlock() }
        let p = path(pid)
        if let c = cache[pid], c.path == p { return c.name }
        var result: String? = nil
        if p.lowercased().contains("kaspersky") || path(responsiblePid(pid)).lowercased().contains("kaspersky") {
            cache[pid] = (p, "卡巴斯基杀毒"); return "卡巴斯基杀毒"
        }
        // 1. 负责它的 App
        let r = responsiblePid(pid)
        result = appName(fromPath: path(r))
        // 2. 父进程链
        if result == nil {
            var cur = pid, hops = 0
            while cur > 1 && hops < 12 {
                if let n = appName(fromPath: path(cur)) { result = n; break }
                cur = parent(cur); hops += 1
            }
        }
        // 3. 已知进程表 / 系统路径
        if result == nil { result = knownName(procName, path: p) }
        if result == nil {
            if p.hasPrefix("/System/") || p.hasPrefix("/usr/libexec/") || p.hasPrefix("/usr/sbin/") || p.hasPrefix("/sbin/") {
                result = "系统 · \(procName)"
            } else if p.contains("/homebrew/") || p.hasPrefix("/usr/local/") {
                result = "命令行程序（Homebrew）"
            } else if p.contains("/.local/") || p.contains("/miniforge") || p.contains("/conda") || p.contains("/.venv") {
                result = "命令行 Python 程序"
            }
        }
        // 已知表优先于“系统 · xxx”这种泛称（比如 WindowServer 的说明更清楚）
        if let k = knownName(procName, path: p), result == nil || result!.hasPrefix("系统 · ") { result = k }
        let name = result ?? procName
        cache[pid] = (p, name)
        if cache.count > 4000 { cache.removeAll() }
        return name
    }
}
