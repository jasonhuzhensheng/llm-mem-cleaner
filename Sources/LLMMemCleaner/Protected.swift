import AppKit

/// Things no cleanup may stop: network access (VPN, proxy, tunnels) and Claude itself.
/// Killing either cuts Claude off from its API.
enum Protected {
    /// Matched against bundle id, app path or executable path, lowercased.
    private static let networkMarkers = [
        "vpn", "proxy", "tailscale", "wireguard", "zerotier", "clash", "mihomo", "surge", "stash", "v2ray", "xray",
        "sing-box", "singbox", "shadowsocks", "shadowrocket", "quantumult", "loon", "nekoray", "hysteria", "trojan",
        "tunnelblick", "viscosity", "anyconnect", "globalprotect", "forticlient", "cloudflare", "warp", "cloudflared",
        "ngrok", "frpc", "gost", "privoxy", "/tor", "littlesnitch", "lulu", "astrill", "mullvad", "openvpn",
        "mcpgateway", "mcp网关",
    ]
    private static let claudeMarkers = ["com.anthropic.", "/claude.app/", "/claude 2.app/", "/.claude/", "/claude-code"]

    static func isProtected(bundleID: String?, path: String?) -> Bool {
        let key = ((bundleID ?? "") + " " + (path ?? "")).lowercased()
        if networkMarkers.contains(where: key.contains) || claudeMarkers.contains(where: key.contains) { return true }
        if let path, (path as NSString).lastPathComponent == "claude" { return true }  // Claude Code CLI
        if let path, let bundle = bundlePath(path), hasNetworkExtension(bundle) { return true }
        return false
    }

    static func isProtected(_ app: NSRunningApplication) -> Bool {
        isProtected(bundleID: app.bundleIdentifier, path: app.bundleURL?.path)
    }

    static func isProtected(pid: pid_t) -> Bool {
        if let app = NSRunningApplication(processIdentifier: pid), isProtected(app) { return true }
        return isProtected(bundleID: nil, path: executablePath(Int(pid)))
    }

    // MARK: Jason 自己 App 的后台

    /// 正在出图、出视频的后台：结束会丢任务，任何清理都不碰。小写后在「程序路径 + 参数 + 上级 App 名」里找。
    static let ownBackendMarkers = ["aizuotu", "ai作图", "comfyui"]

    static func isOwnBackend(path: String?, args: [String], owner: String?) -> Bool {
        let key = ([path ?? "", owner ?? ""] + args).joined(separator: " ").lowercased()
        return ownBackendMarkers.contains(where: key.contains)
    }

    /// 只管后台进程；AI作图 的窗口本身照旧在应用列表里退出。
    static func isOwnBackend(pid: pid_t) -> Bool {
        if NSRunningApplication(processIdentifier: pid)?.activationPolicy == .regular { return false }
        return isOwnBackend(path: executablePath(Int(pid)), args: MemoryHogs.arguments(pid),
                            owner: RunningModels.ownerAppName(Int(pid)))
    }

    /// `--protected-selftest`：核对保护名单，不动任何进程
    static func runSelfTestIfRequested() {
        guard CommandLine.arguments.contains("--protected-selftest") else { return }
        let home = NSHomeDirectory()
        let cases: [(String, Bool, Bool)] = [
            ("AI作图 起的 python", isOwnBackend(path: "/usr/bin/python3", args: ["python3", "worker.py"], owner: "AI作图"), true),
            ("数据目录里的脚本", isOwnBackend(path: "/usr/bin/python3", args: ["python3", home + "/Library/Application Support/AIZuotu/worker.py"], owner: nil), true),
            ("ComfyUI", isOwnBackend(path: "/opt/python3", args: ["python3", home + "/ComfyUI/main.py"], owner: nil), true),
            ("别的 python 模型", isOwnBackend(path: "/usr/bin/python3", args: ["python3", "-m", "mlx_lm.server"], owner: nil), false),
            ("Ollama", isOwnBackend(path: "/Applications/Ollama.app/Contents/Resources/ollama", args: ["ollama", "serve"], owner: "Ollama"), false),
            ("读得到自己的参数", MemoryHogs.arguments(getpid()).contains("--protected-selftest"), true),
        ]
        for c in cases { print((c.1 == c.2 ? "通过 " : "失败 ") + c.0) }
        exit(cases.allSatisfy { $0.1 == $0.2 } ? 0 : 1)
    }

    /// 结束任何进程前都过这一关。
    static func mayStop(_ pid: pid_t) -> Bool {
        pid > 1 && pid != getpid() && !isProtected(pid: pid) && !isOwnBackend(pid: pid)
    }

    // MARK: Network extensions

    private static var extensionCache: [String: Bool] = [:]

    /// The outermost .app containing this path.
    private static func bundlePath(_ path: String) -> String? {
        guard let r = path.range(of: ".app/") ?? (path.hasSuffix(".app") ? path.range(of: ".app", options: .backwards) : nil)
        else { return nil }
        return String(path[..<r.upperBound]).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .withLeadingSlash
    }

    /// Apps that ship a packet tunnel / proxy / content filter extension provide network access.
    private static func hasNetworkExtension(_ bundle: String) -> Bool {
        if let cached = extensionCache[bundle] { return cached }
        let fm = FileManager.default
        var found = false
        let sysExt = bundle + "/Contents/Library/SystemExtensions"
        if let items = try? fm.contentsOfDirectory(atPath: sysExt), !items.isEmpty { found = true }
        let plugins = bundle + "/Contents/PlugIns"
        for appex in (try? fm.contentsOfDirectory(atPath: plugins)) ?? [] where !found {
            let plist = NSDictionary(contentsOfFile: "\(plugins)/\(appex)/Contents/Info.plist")
            let point = (plist?["NSExtension"] as? [String: Any])?["NSExtensionPointIdentifier"] as? String ?? ""
            found = point.contains("networkextension")
        }
        extensionCache[bundle] = found
        return found
    }
}

private extension String {
    var withLeadingSlash: String { hasPrefix("/") ? self : "/" + self }
}
