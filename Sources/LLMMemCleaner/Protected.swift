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
