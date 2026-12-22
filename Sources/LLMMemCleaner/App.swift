import AppKit
import ServiceManagement
import SwiftUI

@main
enum Entry {
    static func main() {
        // Before SwiftUI builds anything (MonitorModel, menu bar item): `--mcp` never returns.
        DiskClean.runTrashIfRequested()
        Protected.runSelfTestIfRequested()
        CleanupSelfTest.runIfRequested()
        McpBridge.runIfRequested()
        LLMMemCleanerApp.main()
    }
}

struct LLMMemCleanerApp: App {
    @State private var model = MonitorModel()
    @NSApplicationDelegateAdaptor(HubDelegate.self) private var delegate
    /// 「菜单栏管家」把图标收进管家时写这个键（见 ~/code/menuhub）。收起后点 App 图标或从管家「打开窗口」，用普通窗口显示同一个界面。
    @AppStorage("MenuHubHidden") private var hubHidden = false

    init() {
        Screenshots.runIfRequested()
    }

    var body: some Scene {
        MenuBarExtra(isInserted: Binding(get: { !hubHidden }, set: { hubHidden = !$0 })) {
            ContentView(model: model)
        } label: {
            Image(nsImage: model.menuImage)
        }
        .menuBarExtraStyle(.window)
    }
}

/// 再次打开 App（点图标、从管家「打开窗口」）时显示一个普通窗口（在鼠标所在的屏幕和当前桌面）
final class HubDelegate: NSObject, NSApplicationDelegate {
    static weak var model: MonitorModel?
    private var window: NSWindow?

    func applicationDidFinishLaunching(_ n: Notification) {
        ReopenHere.install()
        // `--open <栏目>` 启动后直接打开窗口，`--open diskclean` 打开磁盘清理窗口
        if let target = LaunchOptions.open {
            DispatchQueue.main.async {
                if target == "diskclean" { DiskCleanWindow.shared.show(); return }
                if let tab = Tab(rawValue: target) { Self.model?.tab = tab }
                self.showMain()
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // 后台 open -g 不弹窗口
        guard ReopenHere.userAskedReopen() else {
            // 点图标时激活有时晚一步到：稍后再看一次，真被激活了才显示
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { if NSApp.isActive { self.showMain() } }
            return false
        }
        showMain()
        return false
    }

    /// 主窗口只有一个：没有就建，关掉了就重新显示，都放到当前屏幕
    private func showMain() {
        if let window {
            if window.isMiniaturized { window.deminiaturize(nil) } else { window.makeKeyAndOrderFront(nil) }
            ReopenHere.bring(userAsked: true)
            return
        }
        guard let model = Self.model else { return }
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: panelWidth, height: 640),
                         styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        w.title = "AI内存"
        w.identifier = NSUserInterfaceItemIdentifier("main")
        w.isReleasedWhenClosed = false
        w.contentView = NSHostingView(rootView: ContentView(model: model).padding(12))
        w.center()
        window = w
        w.makeKeyAndOrderFront(nil)
        ReopenHere.bring(userAsked: true)
    }
}

enum LaunchOptions {
    /// `--open <栏目>`：开发测试时用（配合 ugreen run）。这样启动的不碰登录项、不自动更新、不自动清内存，
    /// 免得测试版和正式安装的那份抢着做。
    static let open: String? = {
        let a = CommandLine.arguments
        guard let i = a.firstIndex(of: "--open"), i + 1 < a.count else { return nil }
        return a[i + 1]
    }()
}

/// 面板宽度：放得下 9 个栏目
let panelWidth: CGFloat = 500

enum Tab: String, CaseIterable, Identifiable {
    case memory, models, cpu, gpu, disk, network, startup, menuBar, freezeGuard
    var id: String { rawValue }

    /// 没装防卡死守护的 Mac 不显示那一栏
    static let shown = allCases.filter { $0 != .freezeGuard || FreezeGuard.installed }

    var title: String {
        switch self {
        case .memory: tr("内存", "Memory")
        case .models: tr("模型", "Models")
        case .cpu: "CPU"
        case .gpu: "GPU"
        case .disk: tr("磁盘", "Disk")
        case .network: tr("网络", "Network")
        case .startup: tr("启动项", "Startup")
        case .menuBar: tr("菜单栏", "Menu")
        case .freezeGuard: tr("防卡死", "Guard")
        }
    }
}

@MainActor @Observable
final class MonitorModel {
    var tab: Tab = .memory
    var showAbout = false
    var language = L10n.current {
        didSet {
            L10n.current = language
            UserDefaults.standard.set(language.rawValue, forKey: L10n.defaultsKey)
            // Scan results bake in group names, so drop them to rescan in the new language.
            cleanupItems = nil
        }
    }

    // Memory is sampled continuously for the menu bar icon; the rest only while the panel is open.
    var stats = MemoryStats.current()
    var cpu = CPUSampler.Snapshot()
    var gpu = GPUStats()
    var neuralEngine = NeuralEngineStatus()
    var gpuClients: [GPUClient] = []
    var runningModels: [RunningModel]?
    var llmServices: [LLMService] = []

    // Updates
    var updateAvailable: Updater.Release?
    var updateStatus: String?
    var checkingUpdate = false
    var installingUpdate = false
    var autoUpdate = UserDefaults.standard.object(forKey: "autoUpdate") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoUpdate, forKey: "autoUpdate") }
    }
    private var lastUpdateCheck = Date.distantPast
    private static let updateInterval: TimeInterval = 6 * 3600

    // System-level tweaks; loaded when the section is expanded.
    var systemTweaks: SystemTweaks?
    var systemExpanded = false {
        didSet { if systemExpanded && !oldValue { Task { await reloadSystemTweaks() } } }
    }

    // Crazy optimize
    var optimizeCandidates: [OptimizeCandidate]?
    var optimizeSelection: Set<String> = []
    var optimizeScanning = false
    var optimizing = false
    var autoOptimize = UserDefaults.standard.bool(forKey: "autoOptimize") {
        didSet { UserDefaults.standard.set(autoOptimize, forKey: "autoOptimize") }
    }
    /// Auto mode kicks in at this fraction of memory used.
    static let autoOptimizeThreshold = 0.85
    private let idleTracker = IdleTracker()
    private var lastAutoCheck = Date.distantPast
    private var lastAutoRun = Date.distantPast
    var unloading: Set<String> = []
    var volume = VolumeInfo()
    var diskIO: (readPerSec: Double, writePerSec: Double) = (0, 0)
    var interfaces: [InterfaceRate] = []

    // Sampled only while the panel is open.
    var apps: [AppUsage] = []
    var background: [BackgroundProcess] = []
    /// Collapsed by default; the list is only sampled while expanded.
    var backgroundExpanded = false {
        didSet { if backgroundExpanded && !oldValue { Task { await refreshBackground() } } }
    }
    var processNetwork: [ProcessNetworkSampler.Row] = []
    var ollamaModels: [Ollama.LoadedModel]?
    var ollamaInstalled: [Ollama.LoadedModel]?
    var startupItems: [StartupItem]?
    var cleanupItems: [CleanupItem]?
    var scanning = false
    var wifi: WiFiInfo?
    var speedTesting = false
    var speedResult: SpeedTestResult?
    /// Result from before the last "optimize", for a before/after comparison.
    var speedBefore: SpeedTestResult?

    var selected: Set<pid_t> = []
    var busy = false
    var message: String?
    var launchAtLogin = SMAppService.mainApp.status == .enabled
    var loginItemError: String?

    private let cpuSampler = CPUSampler()
    private let diskSampler = DiskIOSampler()
    private let netSampler = NetworkSampler()
    private let appSampler = AppSampler()
    private let procNetSampler = ProcessNetworkSampler()
    private let gpuClientSampler = GPUClientSampler()
    private var timer: Timer?

    /// 谁在占内存（面板打开时刷新），和最近内存快满时记下的占用大户
    var hogs: [MemoryHog] = []
    var peaks = MemoryPeak.load()
    private var lastPeakCheck = Date.distantPast

    private func recordPeak() async {
        guard let top = await MemoryHogs.sample().first else { return }
        let list = MemoryPeak.add(top, to: peaks)
        guard list.first?.at != peaks.first?.at else { return }
        peaks = list
        MemoryPeak.save(list)
    }

    /// Menu bar icon: a memory chip with available GB printed on it. Stored (not computed) and
    /// only replaced when the visible number or color changes, so the menu bar doesn't redraw every tick.
    private(set) var menuImage = NSImage()
    private var menuImageKey = ""

    // 防卡死守护：面板上的状态只在打开那一栏时读；图标角标每 30 秒看一次
    var freeze: FreezeGuard.Snapshot?
    private var freezeBadge = FreezeGuard.Badge.none
    private var lastFreezeCheck = Date.distantPast

    /// Set by the panel; while false only memory is sampled.
    var panelOpen = false {
        didSet { if panelOpen && !oldValue { sampleDetails() } }
    }

    init() {
        HubDelegate.model = self
        updateMenuImage()
        // The login item belongs to the bundle's path; after a rename or move, register the new one.
        if UserDefaults.standard.bool(forKey: Self.launchAtLoginKey), !launchAtLogin,
           !CommandLine.arguments.contains("--screenshots"), !CommandLine.arguments.contains("--mcp"),
           LaunchOptions.open == nil {
            setLaunchAtLogin(true)
        }
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        t.tolerance = 0.5  // lets macOS coalesce wake-ups
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    var selectedBytes: UInt64 {
        apps.filter { selected.contains($0.id) }.reduce(0) { $0 + $1.footprint }
    }

    private func tick() {
        let s = MemoryStats.current()
        // Skip the assignment when nothing moved, so observers aren't notified.
        if s.used != stats.used || s.swapUsed != stats.swapUsed || s.pressureFreePercent != stats.pressureFreePercent {
            stats = s
            updateMenuImage()
        }
        if panelOpen { sampleDetails() }
        if FreezeGuard.installed, Date().timeIntervalSince(lastFreezeCheck) >= 30 {
            lastFreezeCheck = Date()
            Task {
                freezeBadge = await FreezeGuard.badge(); updateMenuImage()
                let down = freezeBadge == .down
                Task.detached(priority: .utility) { ErrorReport.freezeGuardCheck(down: down) }   // 守护自己报不了错，这里代报
            }
        }
        guard LaunchOptions.open == nil else { return }
        if MemoryPeak.isHigh(s), Date().timeIntervalSince(lastPeakCheck) >= 10 {
            lastPeakCheck = Date()
            Task { await recordPeak() }
        }
        if autoOptimize { Task { await autoOptimizeIfNeeded() } }
        if autoUpdate, Date().timeIntervalSince(lastUpdateCheck) >= Self.updateInterval,
           !CommandLine.arguments.contains("--screenshots") {
            lastUpdateCheck = Date()
            Task { await checkForUpdate(installIfFound: true) }
        }
    }

    /// Manual checks only report; the automatic one installs, but never while the panel is open.
    func checkForUpdate(installIfFound: Bool = false) async {
        checkingUpdate = true
        defer { checkingUpdate = false }
        do {
            updateAvailable = try await Updater.check()
            updateStatus = updateAvailable == nil ? tr("已是最新版本", "You're up to date") : nil
            if installIfFound, updateAvailable != nil, !panelOpen { await installUpdate(auto: true) }
        } catch {
            updateStatus = tr("检查失败：", "Check failed: ") + error.localizedDescription
            if installIfFound { ErrorReport.updateCheck(error) }  // 只报后台自动检查的
        }
    }

    func installUpdate(auto: Bool = false) async {
        guard let r = updateAvailable else { return }
        installingUpdate = true
        updateStatus = await Updater.install(r)  // only returns on failure
        if auto, let msg = updateStatus { ErrorReport.updateInstall(msg, version: r.version) }
        installingUpdate = false
    }

    private func updateMenuImage() {
        let usedFrac = stats.total > 0 ? Double(stats.used) / Double(stats.total) : 0
        let text = "\(stats.available / GB)"
        let key = "\(text)|\(usedFrac > 0.95)|\(freezeBadge)"
        guard key != menuImageKey else { return }
        menuImageKey = key
        menuImage = memoryChipImage(text: text, usedFraction: usedFrac,
                                    dot: freezeBadge == .killed ? .systemRed : freezeBadge == .down ? .systemOrange : nil)
    }

    private func sampleDetails() {
        cpu = cpuSampler.sample()
        gpu = GPUStats.current()
        volume = VolumeInfo.root()
        diskIO = diskSampler.sample()
        interfaces = netSampler.sample()
    }

    /// Per-panel refresh: app list always, plus whatever the current tab needs.
    func refreshPanel() async {
        apps = appSampler.sample()
        selected = selected.filter { pid in apps.contains { $0.id == pid } }
        ollamaModels = await Ollama.loadedModels()
        switch tab {
        case .memory:
            hogs = await MemoryHogs.sample()
            if backgroundExpanded { await refreshBackground() }
        case .models:
            runningModels = await RunningModels.scan()
            llmServices = LLMServices.scan()
        case .gpu:
            gpuClients = gpuClientSampler.sample()
            neuralEngine = NeuralEngine.current()
        case .network:
            processNetwork = await procNetSampler.sample()
            wifi = NetworkTools.wifiInfo()
        case .startup where startupItems == nil: await reloadStartupItems()
        case .menuBar:
            menuBarApps = MenuBarApps.scan()
            if startupItems == nil { await reloadStartupItems() }
        case .freezeGuard: freeze = await FreezeGuard.snapshot()
        case .disk where ollamaInstalled == nil: ollamaInstalled = await Ollama.installedModels()
        default: break
        }
    }

    func quitSelected() async {
        busy = true
        let chosen = apps.filter { selected.contains($0.id) }
        await AppSampler.quit(chosen.map(\.app))
        selected.removeAll()
        try? await Task.sleep(for: .seconds(1))  // let the kernel reclaim pages
        await refreshPanel()
        message = stillRunningMessage(chosen.filter { !$0.app.isTerminated }.map(\.name))
        busy = false
    }

    /// 没退掉的应用（多半在问要不要保存）：说清楚，不强制结束。
    private func stillRunningMessage(_ names: [String]) -> String? {
        names.isEmpty ? nil : tr("\(names.joined(separator: "、")) 还没退出（可能在问要不要保存），没有强制结束",
                                 "Still open (maybe asking to save), not force-quit: \(names.joined(separator: ", "))")
    }

    func stopBackground(_ group: BackgroundProcess) async {
        busy = true
        let stopped = BackgroundProcesses.stop(group)
        if stopped < group.pids.count {
            message = tr("\(group.name)：结束了 \(stopped)/\(group.pids.count) 个进程",
                         "\(group.name): stopped \(stopped) of \(group.pids.count) processes")
        }
        try? await Task.sleep(for: .seconds(1))
        stats = MemoryStats.current()
        updateMenuImage()
        await refreshBackground()
        busy = false
    }

    func unloadModels(_ models: [RunningModel]) async {
        unloading.formUnion(models.map(\.id))
        let before = stats.available
        var failed: [String] = []
        for m in models where !(await RunningModels.unload(m)) { failed.append(m.name) }
        try? await Task.sleep(for: .seconds(1.5))  // let the runtime release its memory
        stats = MemoryStats.current()
        updateMenuImage()
        runningModels = await RunningModels.scan()
        llmServices = LLMServices.scan()
        unloading.subtract(models.map(\.id))
        let freed = stats.available > before ? stats.available - before : 0
        message = failed.isEmpty
            ? tr("已卸载，释放约 \(formatBytes(freed))", "Unloaded; freed ~\(formatBytes(freed))")
            : tr("未能卸载：\(failed.joined(separator: "、"))", "Couldn't unload: \(failed.joined(separator: ", "))")
    }

    func stopService(_ s: LLMService) async {
        unloading.insert(s.id)
        let before = stats.available
        let ok = await LLMServices.stop(s)
        stats = MemoryStats.current()
        updateMenuImage()
        runningModels = await RunningModels.scan()
        llmServices = LLMServices.scan()
        unloading.remove(s.id)
        let freed = stats.available > before ? stats.available - before : 0
        message = ok ? tr("已停止 \(s.name)，释放约 \(formatBytes(freed))", "Stopped \(s.name); freed ~\(formatBytes(freed))")
            : tr("\(s.name) 未完全停止（可能会被自动重启）", "\(s.name) didn't fully stop (it may be restarted automatically)")
    }

    // MARK: System tweaks

    func reloadSystemTweaks() async {
        systemTweaks = await SystemTweaksService.load()
    }

    /// Runs a tweak, reports failure, then re-reads the state so the switches show what really happened.
    func applyTweak(_ failure: String, _ action: () async -> Bool) async {
        busy = true
        if !(await action()) { message = failure }
        await reloadSystemTweaks()
        stats = MemoryStats.current()
        updateMenuImage()
        busy = false
    }

    // MARK: Crazy optimize

    func scanOptimize() async {
        optimizeScanning = true
        let models = await RunningModels.scan()
        runningModels = models
        llmServices = LLMServices.scan()
        apps = appSampler.sample()
        let found = await MemoryOptimizer.candidates(models: models, services: llmServices, apps: apps, tracker: idleTracker)
        optimizeCandidates = found
        optimizeSelection = Set(found.filter(\.recommended).map(\.id))
        optimizeScanning = false
    }

    var optimizeSelectedBytes: UInt64 {
        (optimizeCandidates ?? []).filter { optimizeSelection.contains($0.id) }.reduce(0) { $0 + $1.memory }
    }

    func runOptimize() async {
        let chosen = (optimizeCandidates ?? []).filter { optimizeSelection.contains($0.id) }
        message = await optimize(chosen)
        optimizeCandidates = nil
        optimizeSelection = []
    }

    /// Runs the candidates and reports what was freed.
    private func optimize(_ chosen: [OptimizeCandidate], auto: Bool = false) async -> String {
        optimizing = true
        let before = stats.available
        var failed: [String] = []
        var failedItems: [OptimizeCandidate] = []
        for c in chosen where !(await MemoryOptimizer.run(c)) { failed.append(c.title); failedItems.append(c) }
        if auto, !failedItems.isEmpty { ErrorReport.autoOptimize(failedItems) }
        try? await Task.sleep(for: .seconds(1.5))
        stats = MemoryStats.current()
        updateMenuImage()
        runningModels = await RunningModels.scan()
        llmServices = LLMServices.scan()
        optimizing = false
        let freed = stats.available > before ? stats.available - before : 0
        return tr("已优化 \(chosen.count - failed.count) 项，释放约 \(formatBytes(freed))", "Optimized \(chosen.count - failed.count) items; freed ~\(formatBytes(freed))")
            + (failed.isEmpty ? "" : tr("。未完成：\(failed.joined(separator: "、"))", ". Not done: \(failed.joined(separator: ", "))"))
    }

    /// Every 30 s while memory is tight: track idle CPU, and at most every 10 min stop what's idle
    /// and safe to stop automatically (models, model services, VMs).
    private func autoOptimizeIfNeeded() async {
        let usedFrac = stats.total > 0 ? Double(stats.used) / Double(stats.total) : 0
        guard usedFrac >= Self.autoOptimizeThreshold || stats.pressure != .normal,
              Date().timeIntervalSince(lastAutoCheck) >= 30, !optimizing else { return }
        lastAutoCheck = Date()
        let models = await RunningModels.scan()
        let services = LLMServices.scan()
        let found = await MemoryOptimizer.candidates(models: models, services: services, apps: [], tracker: idleTracker)
        // Wait for a few minutes of history before calling anything idle.
        let pids = found.flatMap { c -> [pid_t] in
            switch c.action {
            case .unloadModel(let m): m.pids.map(pid_t.init)
            case .stopService(let s): s.pids.map(pid_t.init)
            default: []
            }
        }
        guard idleTracker.cpu(pids, minSpan: 120) != nil, Date().timeIntervalSince(lastAutoRun) >= 600 else { return }
        let auto = found.filter(\.automatic)
        guard !auto.isEmpty else { return }
        lastAutoRun = Date()
        message = tr("内存紧张，已自动处理：", "Memory was tight; automatically handled: ")
            + auto.map(\.title).joined(separator: tr("、", ", ")) + "。" + (await optimize(auto, auto: true))
    }

    func stopGPUClient(_ c: GPUClient) {
        if !Protected.mayStop(pid_t(c.pid)) || kill(pid_t(c.pid), SIGTERM) != 0 {
            message = tr("无法结束 \(c.name)", "Couldn't stop \(c.name)")
        }
        gpuClients.removeAll { $0.pid == c.pid }
    }

    func refreshBackground() async {
        background = await BackgroundProcesses.sample(excluding: appSampler.appPIDs)
    }

    func unload(_ name: String) async {
        busy = true
        await Ollama.unload(name)
        await refreshPanel()
        busy = false
    }

    // MARK: GPU

    func setGPULimit(fraction: Double?) async {
        await setGPULimit(mb: fraction.map { Int(Double(stats.total >> 20) * $0) } ?? 0)
    }

    /// 0 restores the macOS default.
    func setGPULimit(mb: Int) async {
        busy = true
        let r = await Shell.runAsAdmin("sysctl iogpu.wired_limit_mb=\(mb)")
        message = r?.status == 0 ? nil : tr("未修改（已取消或无权限）", "Not changed (cancelled or not permitted)")
        gpu = GPUStats.current()
        busy = false
    }

    // MARK: Disk

    func scanStorage() async {
        scanning = true
        async let items = StorageCleanup.scan()
        async let installed = Ollama.installedModels()
        (cleanupItems, ollamaInstalled) = await (items, installed)
        scanning = false
    }

    func trash(_ item: CleanupItem) {
        if let err = StorageCleanup.moveToTrash(item) {
            message = tr("移动失败：", "Couldn't move: ") + err
        } else {
            cleanupItems?.removeAll { $0.id == item.id }
        }
        volume = VolumeInfo.root()
    }

    var cacheBytes: UInt64 {
        (cleanupItems ?? []).filter(\.isCache).reduce(0) { $0 + $1.size }
    }

    func cleanCaches() async {
        guard let items = cleanupItems else { return }
        busy = true
        let (freed, failed) = await StorageCleanup.purgeCaches(items)
        message = tr("已把 \(formatBytes(freed)) 缓存移到废纸篓，清倒废纸篓后释放空间", "Moved \(formatBytes(freed)) of caches to Trash; empty it to free the space")
            + (failed > 0 ? tr("，\(failed) 个文件正在使用或受保护已跳过", "; skipped \(failed) files in use or protected") : "")
        await scanStorage()
        busy = false
    }

    func deleteOllamaModel(_ name: String) async {
        busy = true
        await Ollama.delete(name)
        ollamaInstalled = await Ollama.installedModels()
        volume = VolumeInfo.root()
        busy = false
    }

    // MARK: 防卡死

    func setFreezeDryRun(_ on: Bool) async {
        busy = true
        if !(await FreezeGuard.setDryRun(on)) {
            message = tr("未修改（已取消或无权限）", "Not changed (cancelled or not permitted)")
        }
        freeze = await FreezeGuard.snapshot()
        busy = false
    }

    // MARK: Network

    func runSpeedTest() async {
        speedTesting = true
        speedBefore = nil
        speedResult = await NetworkTools.speedTest()
        if speedResult == nil { message = tr("测速失败，请检查网络连接", "Speed test failed; check your connection") }
        speedTesting = false
    }

    /// Flush DNS + renew DHCP, wait for the link to come back, then re-test for a before/after.
    func optimizeNetwork() async {
        guard let iface = await NetworkTools.defaultInterface() else {
            message = tr("未找到当前网络接口", "No active network interface")
            return
        }
        busy = true
        let before = speedResult
        guard await NetworkTools.optimize(interface: iface) else {
            message = tr("未执行（已取消或无权限）", "Not run (cancelled or not permitted)")
            busy = false
            return
        }
        try? await Task.sleep(for: .seconds(5))  // DHCP renew briefly drops the link
        busy = false
        await runSpeedTest()
        speedBefore = before
    }

    func terminateProcess(_ row: ProcessNetworkSampler.Row) {
        if !NetworkTools.terminate(pid: row.pid) {
            message = tr("无法结束 \(row.name)（系统进程、受保护或无权限）", "Couldn't stop \(row.name) (system, protected or no permission)")
        }
        processNetwork.removeAll { $0.pid == row.pid }
    }

    // MARK: Startup

    var menuBarApps: [MenuBarApp] = []
    var menuBarSelection: Set<pid_t>?

    /// Quits the chosen menu bar apps and, optionally, stops them from coming back at login.
    func clearMenuBar(_ apps: [MenuBarApp], alsoStartup: Bool) async {
        let apps = apps.filter { !Protected.isProtected($0.app) }
        busy = true
        var startupOff = 0
        if alsoStartup {
            if startupItems == nil { await reloadStartupItems() }
            let entries = MenuBarApps.startupEntries(for: apps, in: startupItems ?? [])
            startupOff = await StartupCleanup.disable(entries).done.count
            startupUndoAvailable = StartupCleanup.hasUndo
        }
        await AppSampler.quit(apps.map(\.app), grace: 3)
        menuBarApps = MenuBarApps.scan()
        menuBarSelection = nil
        await reloadStartupItems()
        stats = MemoryStats.current()
        updateMenuImage()
        let left = apps.filter { !$0.app.isTerminated }
        message = tr("已退出 \(apps.count - left.count) 个菜单栏应用", "Quit \(apps.count - left.count) menu bar apps")
            + (stillRunningMessage(left.map(\.name)).map { "；" + $0 } ?? "")
            + (startupOff > 0 ? tr("，关闭了 \(startupOff) 个开机启动", "; turned off \(startupOff) at login") : "")
        busy = false
    }

    /// Crazy startup cleanup: the suggestion list is shown while non-nil.
    var startupSuggestions: [StartupSuggestion]?
    var startupSelection: Set<String> = []
    var startupUndoAvailable = StartupCleanup.hasUndo

    func planStartupCleanup() async {
        if startupItems == nil { await reloadStartupItems() }
        let list = StartupCleanup.suggestions(startupItems ?? [])
        startupSuggestions = list
        startupSelection = Set(list.filter { $0.tier != .keep }.map(\.id))
    }

    func runStartupCleanup() async {
        let chosen = (startupSuggestions ?? []).filter { startupSelection.contains($0.id) }.map(\.item)
        busy = true
        let (done, failed) = await StartupCleanup.disable(chosen)
        message = tr("已关闭 \(done.count) 个启动项", "Turned off \(done.count) startup items")
            + (failed.isEmpty ? "" : tr("，未完成：\(failed.joined(separator: "、"))", "; not done: \(failed.joined(separator: ", "))"))
        startupSuggestions = nil
        startupUndoAvailable = StartupCleanup.hasUndo
        await reloadStartupItems()
        busy = false
    }

    func undoStartupCleanup() async {
        busy = true
        let failed = await StartupCleanup.undo()
        message = failed.isEmpty ? tr("已恢复上次关闭的启动项", "Restored the startup items from the last cleanup")
            : tr("部分未恢复：\(failed.joined(separator: "、"))", "Some weren't restored: \(failed.joined(separator: ", "))")
        startupUndoAvailable = StartupCleanup.hasUndo
        await reloadStartupItems()
        busy = false
    }

    func reloadStartupItems() async {
        startupItems = await StartupItems.load()
    }

    func setStartup(_ item: StartupItem, enabled: Bool) async {
        busy = true
        message = await StartupItems.setEnabled(item, enabled)
        await reloadStartupItems()
        busy = false
    }

    /// Registers the app itself as a login item (shows up under System Settings → Login Items).
    static let launchAtLoginKey = "launchAtLoginWanted"

    func setLaunchAtLogin(_ on: Bool) {
        loginItemError = nil
        UserDefaults.standard.set(on, forKey: Self.launchAtLoginKey)
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            loginItemError = error.localizedDescription
        }
        let status = SMAppService.mainApp.status
        launchAtLogin = status == .enabled
        if status == .requiresApproval {
            loginItemError = tr("需要在「系统设置 → 登录项」中允许", "Allow it in System Settings → Login Items")
            SMAppService.openSystemSettingsLoginItems()
        }
    }
}
