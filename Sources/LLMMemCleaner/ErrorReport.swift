import Foundation

/// 后台自己出的错（没人在等结果）报给网关的统一错误队列（MCP-SPEC 11），反复出现的网关会交给 Claude 修。
/// 经 MCP 调用直接返回给调用方的错网关自己记，这里不报；手动点按钮出的错用户在界面上看得到，也不报。
/// 取消、没权限、进程已经没了这类不是代码问题的错不报。
enum ErrorReport {
    static let app = "memclean"

    /// 网络错误里哪些算临时的（超时、连不上、断网）
    static func isTransient(_ error: Error) -> Bool {
        if let e = error as? URLError {
            return [.timedOut, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
                    .networkConnectionLost, .notConnectedToInternet, .resourceUnavailable,
                    .secureConnectionFailed, .badServerResponse, .internationalRoamingOff,
                    .dataNotAllowed, .callIsActive].contains(e.code)
        }
        if let e = error as? Updater.CheckError, case .http(let c) = e { return c == 429 || c == 403 || c >= 500 }
        return false
    }

    static func isCancel(_ error: Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    /// 自动检查更新失败（每 6 小时一次，后台定时）
    static func updateCheck(_ error: Error) {
        if isCancel(error) { return }
        McpKit.reportError(app: app, kind: "自动检查更新", error: error.localizedDescription,
                           transient: isTransient(error), context: """
        AI内存（菜单栏 App）后台定时检查 GitHub 最新版本失败（App.tick → checkForUpdate(installIfFound: true)）。
        请求：\(Updater.latestURL.absoluteString)（不带 token），当前版本 \(Updater.currentVersion)
        错误类型：\(String(reflecting: type(of: error)))，代码 \((error as NSError).code)
        代码：Sources/LLMMemCleaner/Updater.swift check()，调用处 App.swift checkForUpdate。
        """)
    }

    /// 自动安装更新失败（Updater.install 返回的错误说明）
    static func updateInstall(_ message: String, version: String) {
        McpKit.reportError(app: app, kind: "自动安装更新", error: message, transient: nil, context: """
        AI内存 后台发现新版本 \(version) 后自动下载安装失败（当前 \(Updater.currentVersion)），界面上只显示一行失败说明。
        安装位置：\(Bundle.main.bundleURL.path)
        代码：Sources/LLMMemCleaner/Updater.swift install(_:)（下载 zip → ditto 解压 → replaceItemAt → 重开）。
        """)
    }

    /// 内存紧张时自动释放内存，某一项没做成。只报卸载模型 / 停模型服务 / 停 Colima，
    /// 直接 kill 进程失败多半是没权限或进程已经退出，不是代码问题。
    static func autoOptimize(_ failed: [OptimizeCandidate]) {
        for c in failed {
            let what: String
            switch c.action {
            case .unloadModel(let m):
                if m.runtime != .ollama && m.runtime != .lmStudio { continue }   // 其他运行时是 kill
                what = "卸载模型没成功（\(m.runtime.rawValue)）"
            case .stopService(let s): what = "停止模型服务后进程还在（\(s.runtime.rawValue)）"
            case .stopColima: what = "colima stop 没成功"
            case .stopProcesses, .quitApp: continue
            }
            McpKit.reportError(app: app, kind: "自动释放内存", error: what, transient: nil, context: """
            AI内存 内存紧张时自动释放内存（App.autoOptimizeIfNeeded → optimize → MemoryOptimizer.run），这一项没做成。
            项目：\(c.title)；说明：\(c.detail)
            代码：Sources/LLMMemCleaner/MemoryOptimizer.swift run(_:)，卸载模型 RunningModels.swift unload(_:)，
            停服务 LLMServices.swift stop(_:)，Ollama 接口 Ollama.swift（127.0.0.1:11434）。
            """)
        }
    }

    /// 「磁盘清理」窗口的 Python 后台起不来或中途退出（界面上只有一页提示）。output：它最后打印的内容
    static func diskCleanHelper(_ what: String, output: String = "") {
        // 只留最后一行（多半是 Python 的异常那一行），家目录换成 ~，免得带上文件路径
        let last = output.split(separator: "\n").last.map(String.init)?
            .replacingOccurrences(of: NSHomeDirectory(), with: "~") ?? ""
        let text = last.isEmpty ? what : what + "：" + String(last.prefix(300))
        NSLog("AI内存 磁盘清理后台：%@", text)
        McpKit.reportError(app: app, kind: "磁盘清理后台", error: text, transient: nil, context: """
        AI内存 的「磁盘清理」窗口用 python3 跑 App 包里的 Resources/diskclean/diskclean.py 当后台（--no-browser --exit-with-parent，端口从它打印的 PORT= 读），
        网页界面是同目录的 ui.html。代码：Sources/LLMMemCleaner/DiskClean.swift（DiskCleanWindow.startServer / ended）。
        单独运行看报错：python3 Resources/diskclean/diskclean.py
        """)
    }

    // MARK: 防卡死守护（root 身份的独立后台，自己报不了：它出的错只写在 events.log 里，由这里代报）

    private static let freezeSeenKey = "errorReport.freezeGuardErrorSeen"
    nonisolated(unsafe) private static var freezeDownChecks = 0

    /// 每 30 秒跟着菜单栏角标检查一次：守护连续两次都不在；events.log 里有新的 kind=error（守护主循环里的异常）
    static func freezeGuardCheck(down: Bool) {
        if down {
            freezeDownChecks += 1
            if freezeDownChecks == 2 {
                NSLog("AI内存 防卡死守护不在运行")
                McpKit.reportError(app: app, kind: "防卡死守护", error: "守护进程不在运行（装了却连续两次检查都没活着）", transient: nil, context: """
                FreezeGuard 守护是 root 身份的 LaunchDaemon（com.jason.freezeguard，KeepAlive），源码 freezeguard/freezeguardd.py，装到 /Library/Application Support/FreezeGuard/。
                判断依据：\(FreezeGuard.blackboxPath) 40 秒没更新，且 pgrep -f FreezeGuard/freezeguardd.py 找不到进程（Sources/LLMMemCleaner/FreezeGuard.swift daemonAlive）。
                看原因：/Library/Logs/FreezeGuard/daemon.err、\(FreezeGuard.eventsPath)；launchctl print system/com.jason.freezeguard。
                """)
            }
        } else {
            freezeDownChecks = 0
        }
        // 只看最近一天的，报过的不重报（按时间记）
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let dayAgo = f.string(from: Date().addingTimeInterval(-24 * 3600))
        let seen = max(UserDefaults.standard.string(forKey: freezeSeenKey) ?? "", dayAgo)
        var fresh: [(time: String, trace: String)] = []
        for line in FreezeGuard.tail(FreezeGuard.eventsPath, maxBytes: 128 * 1024) {
            guard line.contains("\"error\""),
                  let o = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  o["kind"] as? String == "error", let t = o["time"] as? String, t > seen else { continue }
            fresh.append((t, o["trace"] as? String ?? ""))
        }
        guard let newest = fresh.last else { return }
        UserDefaults.standard.set(newest.time, forKey: freezeSeenKey)
        let lastLine = newest.trace.split(separator: "\n").last.map(String.init) ?? "（没有 traceback）"
        NSLog("AI内存 防卡死守护出错 %d 次，最近一次：%@", fresh.count, lastLine)
        McpKit.reportError(app: app, kind: "防卡死守护", error: "守护主循环出错：" + String(lastLine.prefix(300)), transient: nil, context: """
        FreezeGuard 守护（freezeguard/freezeguardd.py，root 身份的 LaunchDaemon）主循环 / 开机检查里抛了异常，它只在 \(FreezeGuard.eventsPath) 里记了一条 kind=error，然后继续跑。
        最近一次的 traceback：
        \(String(newest.trace.suffix(2500)))
        """, sample: "\(newest.time)，这段时间共 \(fresh.count) 次")
    }
}
