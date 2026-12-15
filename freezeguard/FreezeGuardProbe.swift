// FreezeGuardProbe：在用户桌面会话里运行的心跳探针。
// 每秒向 WindowServer 发一次请求（取窗口列表），记录有没有按时返回。
// root 守护进程读心跳文件，判断屏幕是否卡死。
import Foundation
import CoreGraphics

let path = "/private/var/tmp/freezeguard/heartbeat.json"
let lock = NSLock()
var probeStarted: Double = 0
var inFlight = false
var lastOK: Double = Date().timeIntervalSince1970
var latency: Double = 0

// 防止 App Nap 把探针睡掉
let activity = ProcessInfo.processInfo.beginActivity(
    options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
    reason: "FreezeGuard heartbeat")

Thread {
    while true {
        let t0 = Date().timeIntervalSince1970
        lock.lock(); probeStarted = t0; inFlight = true; lock.unlock()
        _ = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        let t1 = Date().timeIntervalSince1970
        lock.lock(); inFlight = false; lastOK = t1; latency = t1 - t0; lock.unlock()
        Thread.sleep(forTimeInterval: 1.0)
    }
}.start()

Thread {
    try? FileManager.default.createDirectory(atPath: "/private/var/tmp/freezeguard",
                                             withIntermediateDirectories: true)
    while true {
        lock.lock()
        let obj: [String: Any] = [
            "written_at": Date().timeIntervalSince1970,
            "probe_started": probeStarted,
            "in_flight": inFlight,
            "last_ok": lastOK,
            "latency": latency,
            "pid": ProcessInfo.processInfo.processIdentifier,
        ]
        lock.unlock()
        if let data = try? JSONSerialization.data(withJSONObject: obj) {
            let tmp = path + ".\(getpid()).tmp"
            if FileManager.default.createFile(atPath: tmp, contents: data) {
                rename(tmp, path)
            }
        }
        Thread.sleep(forTimeInterval: 1.0)
    }
}.start()

_ = activity
dispatchMain()
