import Darwin
import Foundation

/// A model currently loaded in memory by some local LLM runtime.
struct RunningModel: Identifiable {
    enum Runtime: String {
        case ollama = "Ollama"
        case lmStudio = "LM Studio"
        case mlxServe = "MLX-Serve"
        case llamaCpp = "llama.cpp"
        case mlxLM = "mlx-lm"
        case kapitsa = "Kapitsa"
        case other = "Other"

        /// Runtimes that can drop a model without stopping their server.
        var unloadsInPlace: Bool { self == .ollama || self == .lmStudio }
    }

    let runtime: Runtime
    /// Shown instead of the runtime name for engines found by the generic rule.
    var engine: String?
    let name: String
    /// Ollama model name or LM Studio identifier; empty for server processes.
    let unloadKey: String
    var contextLength: Int?
    var fileSize: UInt64?
    /// Summed phys_footprint of the serving processes (weights mapped from disk aren't included).
    var memory: UInt64?
    var pids: [Int] = []
    var port: Int?
    /// The app whose backend this is (本地搜索, AI作图). Stopping it breaks that app, so never automatic.
    var ownerApp: String?

    var id: String { "\(runtime.rawValue)|\(unloadKey.isEmpty ? pids.map(String.init).joined(separator: ",") : unloadKey)" }

    /// e.g. "qwen3.8|27b", used to spot the same model loaded by two runtimes.
    var familyKey: String? { RunningModels.familyKey(name) }
}

enum RunningModels {
    static let lms = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".lmstudio/bin/lms").path

    static func scan() async -> [RunningModel] {
        let servers = serverProcesses()
        async let ollamaModels = Ollama.loadedModels()
        async let lmStudioModels = lmStudioLoaded()
        var result: [RunningModel] = []

        // Ollama: names and context from the API, memory from its runner processes.
        let ollamaProcs = servers.filter { $0.runtime == .ollama }
        if let models = await ollamaModels {
            for m in models {
                let procs = ollamaProcs.filter { $0.ollamaName == m.name }
                result.append(RunningModel(runtime: .ollama, name: m.name, unloadKey: m.name,
                                           contextLength: m.contextLength, fileSize: m.size,
                                           memory: sumMemory(procs), pids: procs.map(\.pid)))
            }
        }

        // LM Studio: what `lms ps` reports, with memory from the llama-server serving that file.
        let lmProcs = servers.filter { $0.runtime == .lmStudio }
        for m in await lmStudioModels {
            let procs = lmProcs.filter { p in p.modelPath.map { $0.hasSuffix(m.path) } ?? false }
            result.append(RunningModel(runtime: .lmStudio, name: m.displayName, unloadKey: m.identifier,
                                       contextLength: m.contextLength, fileSize: m.sizeBytes,
                                       memory: sumMemory(procs), pids: procs.map(\.pid)))
        }

        // Standalone servers (MLX-Serve, plain llama.cpp, mlx-lm): one row per process.
        let claimed = Set(result.flatMap(\.pids))
        for p in servers where !claimed.contains(p.pid) && p.runtime != .ollama && p.runtime != .lmStudio {
            let name = p.modelPath.map { prettyModelName($0) } ?? p.ownerName ?? p.executable
            result.append(RunningModel(runtime: p.runtime, engine: p.runtime == .other ? p.executable : nil,
                                       name: name, unloadKey: "",
                                       contextLength: p.contextLength,
                                       fileSize: p.modelPath.flatMap(fileSize),
                                       memory: p.memory, pids: [p.pid], port: p.port, ownerApp: p.ownerName))
        }
        return result.sorted { ($0.memory ?? $0.fileSize ?? 0) > ($1.memory ?? $1.fileSize ?? 0) }
    }

    /// Ollama and LM Studio unload the model and keep serving; standalone servers are stopped.
    static func unload(_ m: RunningModel) async -> Bool {
        switch m.runtime {
        case .ollama:
            await Ollama.unload(m.unloadKey)
            return await !(Ollama.loadedModels()?.contains { $0.name == m.unloadKey } ?? false)
        case .lmStudio:
            return await Shell.run(lms, ["unload", m.unloadKey])?.status == 0
        default:
            return m.pids.allSatisfy { Protected.mayStop(pid_t($0)) && kill(pid_t($0), SIGTERM) == 0 }
        }
    }

    // MARK: - Server processes

    struct ServerProcess {
        let pid: Int
        let executable: String
        let runtime: RunningModel.Runtime
        let modelPath: String?
        let contextLength: Int?
        let port: Int?
        let memory: UInt64?
        /// For Ollama runners: the model name resolved from the blob digest.
        var ollamaName: String?
        /// For a model with no weights path: the app that started the process ("本地搜索").
        var ownerName: String?
    }

    private static let serverExecutables: Set<String> = ["llama-server", "mlx-serve", "llama-box", "koboldcpp", "kapitsa"]
    /// Unknown engines count when they use this much memory and look like a model server.
    private static let genericMinFootprint: UInt64 = 1 << 30

    static func serverProcesses() -> [ServerProcess] {
        var out: [ServerProcess] = []
        for pid in AppSampler.allPIDs() where pid > 0 {
            guard let path = executablePath(Int(pid)) else { continue }
            let exe = (path as NSString).lastPathComponent
            let isPython = exe.hasPrefix("python")
            let known = serverExecutables.contains(exe) || isPython
            let footprint = AppSampler.rusage(pid)?.ri_phys_footprint
            guard known || (footprint ?? 0) >= genericMinFootprint else { continue }
            guard let args = processArguments(Int(pid)) else { continue }
            var model = modelArgument(args)
            let isLLMPython = args.contains(where: { $0.contains("mlx_lm") || $0.contains("vllm") })
            // Custom Python engines: big and either pointing at weights (`server.py --model …`) or with an
            // ML framework loaded (a backend that loads its model in code, e.g. SentenceTransformer).
            var ml: (framework: String?, weights: String?) = (nil, nil)
            if isPython && !isLLMPython {
                guard (footprint ?? 0) >= genericMinFootprint else { continue }
                if model == nil { ml = mappedML(pid) }
                guard model != nil || ml.framework != nil else { continue }
                model = model ?? ml.weights
            }
            if !known && !(model != nil && (args.contains("serve") || flag(args, ["--port"]) != nil)) { continue }

            let runtime: RunningModel.Runtime =
                path.contains("Ollama.app") || path.contains("/ollama") ? .ollama
                : path.contains("/.lmstudio/") ? .lmStudio
                : path.contains("MLX-Serve") || exe == "mlx-serve" ? .mlxServe
                : isPython && args.contains(where: { $0.contains("mlx_lm") }) ? .mlxLM
                : exe == "llama-server" ? .llamaCpp
                : exe == "kapitsa" ? .kapitsa : .other
            var proc = ServerProcess(
                pid: Int(pid), executable: isPython ? pythonEngineName(Int(pid), args, framework: ml.framework) : exe,
                runtime: runtime, modelPath: model,
                contextLength: flag(args, ["--ctx-size", "-c", "--context", "--max-kv-size", "--max-model-len"]).flatMap(tokenCount),
                port: flag(args, ["--port"]).flatMap { Int($0) },
                memory: footprint)
            if isPython && model == nil { proc.ownerName = ownerAppName(Int(pid)) }
            if runtime == .ollama, let model { proc.ollamaName = ollamaName(forBlob: model) }
            out.append(proc)
        }
        return out
    }

    /// argv of a process we own (KERN_PROCARGS2: argc, exec path, padding, then argv strings).
    static func processArguments(_ pid: Int) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, Int32(pid)]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0 else { return nil }
        let argc = Int(buf.withUnsafeBytes { $0.load(as: Int32.self) })
        var i = MemoryLayout<Int32>.size
        while i < size && buf[i] != 0 { i += 1 }   // exec path
        while i < size && buf[i] == 0 { i += 1 }   // padding
        var args: [String] = []
        while args.count < argc && i < size {
            let start = i
            while i < size && buf[i] != 0 { i += 1 }
            args.append(String(decoding: buf[start..<i], as: UTF8.self))
            i += 1
        }
        return args
    }

    /// "32768", "32k" or "1m" → tokens.
    static func tokenCount(_ s: String) -> Int? {
        let l = s.lowercased()
        if let n = Int(l) { return n }
        guard let unit = l.last, let n = Double(l.dropLast()) else { return nil }
        switch unit {
        case "k": return Int(n * 1024)
        case "m": return Int(n * 1024 * 1024)
        default: return nil
        }
    }

    /// Value of `--name value` or `--name=value`.
    /// Engines recognised by a module next to their entry script.
    private static let pythonEngines = [("flash_next.py", "Flash-Next")]

    /// A Python engine's name: a known engine found beside its script, else the script's file name
    /// ("server.py") rather than "python3.12".
    static func pythonEngineName(_ pid: Int, _ args: [String], framework: String? = nil) -> String {
        let script = args.dropFirst().first { $0.hasSuffix(".py") }
        let cwd = workingDirectory(pid)
        var dirs: [String] = []
        if let script {
            let dir = (script as NSString).deletingLastPathComponent
            dirs.append(script.hasPrefix("/") ? dir : ((cwd ?? "") as NSString).appendingPathComponent(dir))
        }
        if let cwd { dirs += [cwd, (cwd as NSString).appendingPathComponent("engine")] }
        for (file, name) in pythonEngines
        where dirs.contains(where: { FileManager.default.fileExists(atPath: ($0 as NSString).appendingPathComponent(file)) }) {
            return name
        }
        return framework ?? script.map { ($0 as NSString).lastPathComponent } ?? "Python"
    }

    private static let mlLibraries = [("libtorch_cpu", "PyTorch"), ("libmlx", "MLX"), ("libllama", "llama.cpp"),
                                      ("libonnxruntime", "ONNX Runtime"), ("libggml", "llama.cpp")]

    /// The ML framework a process has loaded and any weights file it maps, from its memory regions.
    static func mappedML(_ pid: Int32) -> (framework: String?, weights: String?) {
        var framework: String?, weights: String?
        var address: UInt64 = 0
        let size = Int32(MemoryLayout<proc_regionwithpathinfo>.size)
        for _ in 0..<50_000 {
            var info = proc_regionwithpathinfo()
            guard proc_pidinfo(pid, PROC_PIDREGIONPATHINFO, address, &info, size) == size else { break }
            let path = withUnsafePointer(to: info.prp_vip.vip_path) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            if !path.isEmpty {
                let file = (path as NSString).lastPathComponent
                if framework == nil, let hit = mlLibraries.first(where: { file.hasPrefix($0.0) }) { framework = hit.1 }
                if weights == nil, file.hasSuffix(".safetensors") || file.hasSuffix(".gguf") { weights = path }
                if framework != nil && weights != nil { break }
            }
            let next = info.prp_prinfo.pri_address + info.prp_prinfo.pri_size
            guard next > address else { break }
            address = next
        }
        return (framework, weights)
    }

    /// Terminals and editors start Python too; naming the model after them would mislead.
    private static let launcherApps: Set<String> = ["Terminal", "iTerm2", "iTerm", "Claude", "Code", "Cursor",
                                                    "Ghostty", "Warp", "Xcode", "PyCharm", "Zed"]

    /// The app that launched a process, following parents up to the first .app bundle.
    static func ownerAppName(_ pid: Int) -> String? {
        var current = pid
        for _ in 0..<8 {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(Int32(current), PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
            let parent = Int(info.pbi_ppid)
            guard parent > 1, let path = executablePath(parent) else { return nil }
            if let r = path.range(of: ".app/Contents/MacOS/") {
                let bundle = Bundle(path: String(path[..<r.lowerBound]) + ".app")
                let name = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                    ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
                    ?? ((String(path[..<r.lowerBound]) as NSString).lastPathComponent)
                return launcherApps.contains(name) ? nil : name
            }
            current = parent
        }
        return nil
    }

    static func workingDirectory(_ pid: Int) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(Int32(pid), PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        return withUnsafePointer(to: info.pvi_cdir.vip_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
    }

    /// The model a server was started with: `--model`/`-m`, else the first argument that is a
    /// weights file (.gguf/.safetensors) or a folder holding one.
    static func modelArgument(_ args: [String]) -> String? {
        if let m = flag(args, ["--model", "-m"]) { return m }
        let fm = FileManager.default
        let weights = [".gguf", ".safetensors"]
        return args.dropFirst().first { a in
            guard a.hasPrefix("/") || a.hasPrefix("~") else { return false }
            let path = (a as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir) else { return false }
            if !isDir.boolValue { return weights.contains { path.hasSuffix($0) } }
            let files = (try? fm.contentsOfDirectory(atPath: path)) ?? []
            return files.contains { f in weights.contains { f.hasSuffix($0) } }
        }
    }

    static func flag(_ args: [String], _ names: [String]) -> String? {
        for (i, a) in args.enumerated() {
            for n in names {
                if a == n, i + 1 < args.count { return args[i + 1] }
                if a.hasPrefix(n + "=") { return String(a.dropFirst(n.count + 1)) }
            }
        }
        return nil
    }

    // MARK: - Ollama blob → name

    /// Ollama runners get a blob path ("…/blobs/sha256-<hex>"); the sibling manifests
    /// directory maps that digest back to "family:tag".
    static func ollamaName(forBlob blob: String) -> String? {
        let file = (blob as NSString).lastPathComponent
        guard file.hasPrefix("sha256-") else { return nil }
        let digest = "sha256:" + file.dropFirst("sha256-".count)
        let root = ((blob as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
        let manifests = URL(fileURLWithPath: root).appending(path: "manifests")
        guard let e = FileManager.default.enumerator(at: manifests, includingPropertiesForKeys: nil) else { return nil }
        for case let url as URL in e {
            guard let data = try? Data(contentsOf: url),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let layers = json["layers"] as? [[String: Any]],
                  layers.contains(where: { $0["digest"] as? String == digest }) else { continue }
            // manifests/<registry>/<namespace>/<model>/<tag>
            let parts = url.path.dropFirst(manifests.path.count + 1).split(separator: "/").map(String.init)
            guard parts.count >= 4 else { continue }
            let namespace = parts[1], model = parts[2], tag = parts[3]
            return (namespace == "library" ? "" : namespace + "/") + model + ":" + tag
        }
        return nil
    }

    // MARK: - LM Studio

    struct LMStudioModel: Decodable {
        let identifier: String
        let displayName: String
        let path: String
        let sizeBytes: UInt64?
        let contextLength: Int?
    }

    static func lmStudioLoaded() async -> [LMStudioModel] {
        // LM Studio 没开时 `lms ps` 会卡 60 秒再报错，拖慢内存概况（菜单管家等 25 秒就显示「网关超时」）。
        guard FileManager.default.isExecutableFile(atPath: lms), lmStudioRunning(),
              let out = await Shell.run(lms, ["ps", "--json"], timeout: 5)?.output,
              let start = out.firstIndex(of: "["),
              let data = out[start...].data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([LMStudioModel].self, from: data)) ?? []
    }

    /// LM Studio 的 App 或它的后台服务在跑。
    static func lmStudioRunning() -> Bool {
        AppSampler.allPIDs().contains { pid in
            guard pid > 0, let path = executablePath(Int(pid)) else { return false }
            return path.contains("/LM Studio.app/") || path.contains("/.lmstudio/") || path.contains("/.cache/lm-studio/")
        }
    }

    // MARK: - Helpers

    private static func sumMemory(_ procs: [ServerProcess]) -> UInt64? {
        let values = procs.compactMap(\.memory)
        return values.isEmpty ? nil : values.reduce(0, +)
    }

    static func fileSize(_ path: String) -> UInt64? {
        // MLX models are directories of shards; GGUF is a single file.
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else { return nil }
        if !isDir.boolValue {
            return size(path)
        }
        let files = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
        return files.reduce(0) { $0 + (size(path + "/" + $1) ?? 0) }
    }

    /// Follows symlinks: Hugging Face snapshots are links into the cache's blobs folder.
    private static func size(_ path: String) -> UInt64? {
        let real = (path as NSString).resolvingSymlinksInPath
        return (try? FileManager.default.attributesOfItem(atPath: real)[.size] as? UInt64) ?? nil
    }

    /// "…/Qwen3.8-Flash-Next-MLX-4.7bpw" or "…/model-Q4_K_M.gguf" → readable name.
    static func prettyModelName(_ path: String) -> String {
        // Hugging Face cache: …/models--org--name/snapshots/<commit> → "name".
        let parts = path.split(separator: "/")
        if let i = parts.lastIndex(of: "snapshots"), i > 0, parts[i - 1].hasPrefix("models--") {
            return parts[i - 1].components(separatedBy: "--").last ?? String(parts[i - 1])
        }
        let last = (path as NSString).lastPathComponent
        return last.hasSuffix(".gguf") ? String(last.dropLast(5)) : last
    }

    static func familyKey(_ name: String) -> String? {
        let s = name.lowercased()
        let family = s.range(of: #"(qwen|llama|gemma|mistral|mixtral|phi|deepseek|glm|gpt-oss|yi|command-r|granite|olmo)[\d.]*"#,
                             options: .regularExpression).map { String(s[$0]) }
        let size = s.range(of: #"\d+(\.\d+)?b(?![a-z])"#, options: .regularExpression).map { String(s[$0]) }
        guard let family, let size else { return nil }
        return "\(family)|\(size)"
    }
}
