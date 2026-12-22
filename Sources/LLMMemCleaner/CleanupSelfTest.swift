import AppKit
import Darwin

/// `--cleanup-selftest`：核对「会不会误杀、会不会错删」。
/// 只结束自己起的假进程、只动自己造的假文件，launchctl 用假的。
enum CleanupSelfTest {
    private final class StubbornApp: Quittable {
        var forced = false
        var isTerminated: Bool { forced }
        func terminate() -> Bool { true }  // 像弹了「要保存吗」一样，不退
        func forceTerminate() -> Bool { forced = true; return true }
    }

    static func runIfRequested() {
        guard CommandLine.arguments.contains("--cleanup-selftest") else { return }
        Task { @MainActor in
            let ok = await run()
            exit(ok ? 0 : 1)
        }
        dispatchMain()
    }

    @MainActor
    private static func run() async -> Bool {
        var failed = 0
        func check(_ name: String, _ ok: Bool) {
            print((ok ? "通过 " : "失败 ") + name)
            if !ok { failed += 1 }
        }
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appending(path: "memclean-selftest-\(getpid())")
        try? fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }  // 只是上面自己造的假文件

        // 退应用：没让强制就不强制
        let stubborn = StubbornApp()
        await AppSampler.quit([stubborn], grace: 0.1)
        check("应用不肯退时不强制结束", !stubborn.forced)

        // 默认勾选
        for (id, name) in [("local.aizuotu", "AI作图"), ("com.openai.chat", "ChatGPT"), ("com.openai.codex", "Codex"),
                           ("com.google.GeminiMacOS", "Gemini"), ("ai.elementlabs.lmstudio", "LM Studio"),
                           ("local.aivideo", "AI视频"), ("com.apple.Terminal", "终端")] {
            check("默认不勾 \(name)", MemoryOptimizer.keepByDefault(bundleID: id, name: name))
        }
        check("普通应用照常勾", !MemoryOptimizer.keepByDefault(bundleID: "com.apple.iMovieApp", name: "iMovie"))

        // 缓存名单
        for name in ["com.apple.Safari", "huggingface", "llama.cpp", "lm-studio", "ollama", "whisper", "torch",
                     "CloudKit", "FamilyCircle", "claude-cli-nodejs", "com.anthropic.claudefordesktop", "AIZuotu",
                     "io.tailscale.ipn.macos"] {
            check("缓存不清 \(name)", !StorageCleanup.cacheMayBeCleaned(name))
        }
        check("普通缓存可清", StorageCleanup.cacheMayBeCleaned("com.spotify.client"))

        // 清缓存：走废纸篓而不是直接删；里面有模型文件的不动
        let cache = tmp.appending(path: "SomeCache")
        try? fm.createDirectory(at: cache.appending(path: "plain"), withIntermediateDirectories: true)
        try? fm.createDirectory(at: cache.appending(path: "weights"), withIntermediateDirectories: true)
        try? Data(count: 4096).write(to: cache.appending(path: "plain/a.bin.tmp"))
        fm.createFile(atPath: cache.appending(path: "weights/m.gguf").path, contents: nil)
        try? FileHandle(forWritingTo: cache.appending(path: "weights/m.gguf")).truncate(atOffset: 200 << 20)
        let bin = tmp.appending(path: "bin")
        try? fm.createDirectory(at: bin, withIntermediateDirectories: true)
        let item = CleanupItem(group: "应用缓存", name: "SomeCache", url: cache, size: 4096, isCache: true)
        _ = await StorageCleanup.purgeCaches([item]) { try FileManager.default.moveItem(at: $0, to: bin.appending(path: $0.lastPathComponent)) }
        check("普通缓存内容被移走", !fm.fileExists(atPath: cache.appending(path: "plain").path))
        check("带模型文件的缓存不动", fm.fileExists(atPath: cache.appending(path: "weights/m.gguf").path))

        // 结束进程：受保护的一律不动
        func spawn(_ exe: String, _ args: [String]) -> Process {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: exe)
            p.arguments = args
            try? p.run()
            return p
        }
        let fakeClaude = tmp.appending(path: "claude").path  // 改名并重新签名的 sleep
        try? fm.copyItem(atPath: "/bin/sleep", toPath: fakeClaude)
        _ = await Shell.run("/usr/bin/codesign", ["--force", "--sign", "-", fakeClaude])
        let claude = { spawn(fakeClaude, ["60"]) }
        let comfy = { spawn("/bin/bash", ["-c", "exec -a comfyui /bin/sleep 60"]) }
        var spawned: [Process] = []
        defer { for p in spawned where p.isRunning { p.terminate() } }  // 只结束自己起的

        func survives(_ name: String, _ stop: (pid_t) async -> Void) async {
            for (who, make) in [("Claude", claude), ("ComfyUI", comfy)] {
                let p = make()
                spawned.append(p)
                try? await Task.sleep(for: .seconds(0.5))
                guard p.isRunning else { check("\(name)：假的 \(who) 进程没起来", false); continue }
                await stop(p.processIdentifier)
                try? await Task.sleep(for: .seconds(0.5))
                check("\(name)不结束 \(who)", p.isRunning)
            }
        }
        await survives("后台进程列表") { pid in
            _ = BackgroundProcesses.stop(BackgroundProcess(name: "x", pids: [pid], bytes: 0, approximate: false, kind: .own, origin: .user))
        }
        await survives("网络页") { _ = NetworkTools.terminate(pid: Int($0)) }
        await survives("停模型服务") { _ = await LLMServices.stop(LLMService(name: "x", runtime: .ollama, pids: [Int($0)])) }
        await survives("卸载模型") {
            _ = await RunningModels.unload(RunningModel(runtime: .other, name: "x", unloadKey: "", pids: [Int($0)]))
        }
        await survives("智能优化") {
            _ = await MemoryOptimizer.run(OptimizeCandidate(id: "p", title: "x", detail: "", memory: 0,
                                                             action: .stopProcesses([$0]), recommended: true, automatic: true))
        }
        let plain = spawn("/bin/sleep", ["60"])
        spawned.append(plain)
        try? await Task.sleep(for: .seconds(0.3))
        _ = NetworkTools.terminate(pid: Int(plain.processIdentifier))
        try? await Task.sleep(for: .seconds(0.5))
        check("普通进程照常结束", !plain.isRunning)

        // 启动项：launchctl 失败不能报成功
        let agent = StartupItem(kind: .userAgent, label: "test.memclean.fake", path: "/nonexistent/fake.plist",
                                program: nil, enabled: true, running: false)
        func fake(disableWorks: Bool) -> (String, [String]) async -> Shell.Result? {
            { _, args in
                switch args.first {
                case "print-disabled":
                    return .init(status: 0, output: disableWorks ? "\t\"test.memclean.fake\" => disabled\n" : "")
                case "print": return .init(status: disableWorks ? 113 : 0, output: "")
                default: return .init(status: disableWorks ? 0 : 1, output: "Operation not permitted")
                }
            }
        }
        check("关启动项失败时报错", await StartupItems.setEnabled(agent, false, run: fake(disableWorks: false)) != nil)
        check("关启动项成功时不报错", await StartupItems.setEnabled(agent, false, run: fake(disableWorks: true)) == nil)

        print(failed == 0 ? "全部通过" : "\(failed) 项失败")
        return failed == 0
    }
}
