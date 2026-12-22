import AppKit
import WebKit

/// 磁盘清理（原「AI磁盘清理」）：Python 后台 + 网页界面，都在 App 包的 Resources/diskclean 里。
/// 记录存在 ~/.diskclean，和原来的 App 是同一份，所以以前的清理记录照样能看、能撤销。
enum DiskClean {
    static var script: String? {
        Bundle.main.url(forResource: "diskclean", withExtension: "py", subdirectory: "diskclean")?.path
    }

    /// GUI App 拿不到终端的 PATH，按常见位置找 python3
    static var python: String? {
        ["/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// -B：不在 App 包里写 __pycache__，否则签名会失效
    static func process(script: String, python: String, _ args: [String], env extra: [String: String] = [:]) -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: python)
        p.arguments = ["-B", "-u", script] + args
        p.currentDirectoryURL = URL(fileURLWithPath: script).deletingLastPathComponent()
        var env = ProcessInfo.processInfo.environment
        env["DISKCLEAN_EXE"] = McpKit.executable   // 移到废纸篓时回头调 `--trash`
        env.merge(extra) { $1 }
        p.environment = env
        return p
    }

    /// `LLMMemCleaner --trash <路径>`：用系统接口移到废纸篓（可「放回原处」），打印废纸篓里的新路径
    static func runTrashIfRequested() {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--trash"), i + 1 < args.count else { return }
        do {
            var result: NSURL?
            try FileManager.default.trashItem(at: URL(fileURLWithPath: args[i + 1]), resultingItemURL: &result)
            print(result?.path ?? "")
            exit(0)
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    // MARK: MCP

    /// 运行 diskclean.py --tool <name>：参数走 stdin，结果 JSON 从 stdout 读
    private static func runTool(_ name: String, _ args: McpArgs) -> McpResult {
        guard let script else { return .fail("App 包里缺少 diskclean.py") }
        guard let python else { return .fail("没找到 python3") }
        let p = process(script: script, python: python, ["--tool", name])
        let inPipe = Pipe(), outPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = FileHandle.standardError
        do { try p.run() } catch { return .fail("启动 python 失败：\(error.localizedDescription)") }
        inPipe.fileHandleForWriting.write((try? JSONSerialization.data(withJSONObject: args.raw)) ?? Data("{}".utf8))
        try? inPipe.fileHandleForWriting.close()
        let out = outPipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard let line = String(decoding: out, as: UTF8.self).split(separator: "\n").last,
              let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              let text = o["text"] as? String else {
            return .fail("python 没有返回结果（退出码 \(p.terminationStatus)）")
        }
        return (o["error"] as? Bool) == true ? .fail(text) : .text(text)
    }

    /// 工具名、参数、能力名都和原来的「AI磁盘清理」一样，别的 App 按能力调用不用改
    static var tools: [McpTool] {
        [
            McpTool(name: "disk_overview",
                    description: "查看内置盘总容量/已用/剩余、插着的外置盘，以及上次 list_cleanable 的结果概要。1 秒内返回。",
                    meta: ["capability": "磁盘概况"]) { runTool("disk_overview", $0) },
            McpTool(name: "scan_usage",
                    description: "统计某个目录的磁盘占用：按子目录（从大到小）、按文件类型（视频/图片/安装包/AI 模型等）汇总，并列出最大的文件。不跨到别的磁盘。家目录通常要 30 秒到几分钟，超过 max_seconds 会停下并标明结果不完整。",
                    properties: ["path": .string("要统计的目录，默认家目录 ~。可以逐层往下钻，如 ~/Library"),
                                 "top": .integer("按目录列出前几项，默认 20，最多 100"),
                                 "max_seconds": .integer("最长统计秒数，默认 90，最多 600")],
                    meta: ["capability": "统计占用"]) { runTool("scan_usage", $0) },
            McpTool(name: "list_cleanable",
                    description: "扫描磁盘上可清理的项：应用缓存、日志、依赖缓存（node_modules、pip、npm）、Xcode 构建产物、旧设备备份、大文件（安装包、视频、虚拟机镜像、重复文件等），每项给出 id、大小、类别和建议（建议删/建议归档/建议保留）；默认按规则，带 ai: true 时由 AI 逐项判断（只用自己机器上的模型，路径不出云端，每 15 项多花几十秒）。结果会存下来，trash_items 可以直接用 id。家目录通常要 1–3 分钟。只读，不改任何文件。（要腾内存用 list_reclaimable。）",
                    properties: ["roots": .stringArray("要找大文件的目录，默认 [\"~\"]（~/Library 里的缓存另外按固定位置统计）"),
                                 "min_mb": .integer("大文件门槛，单位 MB，默认 200"),
                                 "include_junk": .boolean("是否包括缓存/构建产物/日志/模型目录，默认 true"),
                                 "ai": .boolean("true 时让 AI 给列出的项逐项判断，默认 false 只按规则"),
                                 "limit": .integer("最多列出几项（按大小排），默认 40，最多 300"),
                                 "max_seconds": .integer("找大文件的时间上限（秒），默认 180，最多 900")],
                    meta: ["capability": "找可清理项"]) { runTool("list_cleanable", $0) },
            McpTool(name: "trash_items",
                    description: "把文件或目录移到废纸篓（不会永久删除，可在 Finder「放回原处」或用 undo_action 撤销）。默认只预览要移走什么、共多大；带 confirm: true 才真正执行。只处理家目录里第二层及更深的路径，拒绝 ~/Downloads 这类整个第一层目录、~/Library 下的整个分类目录，钥匙串、邮件、iCloud 云盘、照片图库、App 数据和沙盒目录，以及模型权重（请用模型库迁移）。执行后会记进操作记录。",
                    properties: ["targets": .stringArray("list_cleanable 给出的 id，或绝对路径（可以用 ~ 开头）"),
                                 "confirm": .boolean("true 才真正移到废纸篓；不传或 false 只预览")],
                    required: ["targets"], readOnly: false,
                    meta: ["capability": "移到废纸篓"]) { runTool("trash_items", $0) },
            McpTool(name: "recent_actions",
                    description: "列出最近的磁盘清理记录（App 界面和 MCP 做的都在里面）：记录 id、时间、操作、大小、原路径、是否已撤销。",
                    properties: ["limit": .integer("列几条，默认 20")],
                    meta: ["capability": "清理记录"]) { runTool("recent_actions", $0) },
            McpTool(name: "undo_action",
                    description: "撤销一条磁盘清理记录：把移到废纸篓（或外置盘）的东西放回原处。默认只预览，带 confirm: true 才执行。",
                    properties: ["id": .string("recent_actions 或 trash_items 给出的记录 id"),
                                 "confirm": .boolean("true 才执行；不传或 false 只预览")],
                    required: ["id"], readOnly: false,
                    meta: ["capability": "撤销清理"]) { runTool("undo_action", $0) },
        ]
    }
}

/// 磁盘清理窗口。后台只在窗口开着时需要：关窗 10 分钟后、没有在扫描或移文件时停掉（期间再打开，扫描结果还在）。
@MainActor
final class DiskCleanWindow: NSObject, NSWindowDelegate, WKUIDelegate {
    static let shared = DiskCleanWindow()

    private var window: NSWindow?
    private var webView: WKWebView!
    private var server: Process?
    private var serverURL: URL?
    private var output = ""
    private var idleTimer: Timer?
    private var closedAt: Date?

    func show() {
        idleTimer?.invalidate()
        if window == nil { build() }
        if server == nil { startServer() }
        window?.makeKeyAndOrderFront(nil)
        ReopenHere.bring(userAsked: true)
        window?.makeKeyAndOrderFront(nil)
    }

    private func build() {
        webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        webView.uiDelegate = self
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 820),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        w.title = tr("AI内存 · 磁盘清理", "AI Memory · Disk cleanup")
        w.identifier = NSUserInterfaceItemIdentifier("diskclean")
        w.minSize = NSSize(width: 720, height: 500)
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.contentView = webView
        w.center()
        w.setFrameAutosaveName("DiskCleanWindow")
        window = w
    }

    private func page(_ text: String) {
        let safe = text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
        webView.loadHTMLString("""
            <meta name="color-scheme" content="light dark">
            <body style="font:15px -apple-system;display:flex;align-items:center;justify-content:center;height:90vh;color:#888;white-space:pre-wrap">\(safe)</body>
            """, baseURL: nil)
    }

    private func startServer() {
        guard let script = DiskClean.script else {
            ErrorReport.diskCleanHelper("App 包里缺少 diskclean.py")
            return page(tr("App 包里缺少 diskclean.py", "diskclean.py is missing from the app"))
        }
        guard let python = DiskClean.python else {
            return page(tr("没找到 python3。请先在终端运行 xcode-select --install 安装命令行工具。",
                           "python3 not found. Run xcode-select --install in Terminal first."))
        }
        page(tr("正在启动…", "Starting…"))
        output = ""
        serverURL = nil
        let p = DiskClean.process(script: script, python: python, ["--no-browser", "--exit-with-parent"],
                                  env: ["DISKCLEAN_PORT": "0"])
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        out.fileHandleForReading.readabilityHandler = { h in
            let data = h.availableData
            if data.isEmpty { h.readabilityHandler = nil; return }
            let text = String(decoding: data, as: UTF8.self)
            Task { @MainActor in DiskCleanWindow.shared.received(text, from: p) }
        }
        p.terminationHandler = { p in
            Task { @MainActor in DiskCleanWindow.shared.ended(p) }
        }
        do {
            try p.run()
            server = p
        } catch {
            page(tr("启动后台失败：", "Couldn't start: ") + error.localizedDescription)
            ErrorReport.diskCleanHelper("启动 python 后台失败：\(error.localizedDescription)")
        }
    }

    private func received(_ text: String, from p: Process) {
        guard p === server else { return }
        output = String((output + text).suffix(8000))
        if serverURL == nil, let line = output.split(separator: "\n").first(where: { $0.hasPrefix("PORT=") }),
           let url = URL(string: "http://127.0.0.1:\(line.dropFirst(5))/") {
            serverURL = url
            webView.load(URLRequest(url: url))
        }
    }

    /// server 已经不是它了，说明是自己主动停的
    private func ended(_ p: Process) {
        guard p === server else { return }
        server = nil
        ErrorReport.diskCleanHelper("后台意外退出（代码 \(p.terminationStatus)，\(serverURL == nil ? "还没启动好" : "已经在用的时候")）", output: output)
        page(tr("后台意外退出，关掉窗口再打开可重试。\n\n", "The helper quit unexpectedly. Close and reopen this window to retry.\n\n") + output.suffix(800))
    }

    func windowWillClose(_ notification: Notification) {
        closedAt = Date()
        idleTimer?.invalidate()
        idleTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in
            Task { @MainActor in await DiskCleanWindow.shared.stopIfIdle() }
        }
    }

    private func stopIfIdle() async {
        guard window?.isVisible != true, window?.isMiniaturized != true,
              let closedAt, Date().timeIntervalSince(closedAt) >= 600 else { return }
        if let url = serverURL?.appending(path: "api/status"),
           let (data, _) = try? await URLSession.shared.data(from: url),
           let s = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           ["scanning", "analyzing", "busy"].contains(where: { s[$0] as? Bool == true }) { return }
        guard window?.isVisible != true, window?.isMiniaturized != true else { return }   // 等待期间又打开了
        idleTimer?.invalidate()
        let p = server
        server = nil
        p?.terminate()
    }

    // 网页里的 alert / confirm 要由 App 弹原生对话框
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        guard let window else { return completionHandler() }
        let a = NSAlert()
        a.messageText = message
        a.beginSheetModal(for: window) { _ in completionHandler() }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        guard let window else { return completionHandler(false) }
        let a = NSAlert()
        a.messageText = tr("请确认", "Please confirm")
        a.informativeText = message
        a.addButton(withTitle: tr("确定", "OK"))
        a.addButton(withTitle: tr("取消", "Cancel"))
        a.beginSheetModal(for: window) { completionHandler($0 == .alertFirstButtonReturn) }
    }
}
