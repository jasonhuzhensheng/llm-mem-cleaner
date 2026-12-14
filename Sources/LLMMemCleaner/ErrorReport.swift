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
}
