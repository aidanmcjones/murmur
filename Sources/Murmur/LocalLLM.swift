import Foundation

/// Murmur-owned llama.cpp server for cleanup. Weights are no longer mlock'ed: wired memory hit macOS's
/// global wire limit (with an 11 GB Ollama model loaded), and coreaudiod then could not wire the microphone
/// buffer, so recording failed. Cleanup has a 0.9 s fallback, so a page-in is cheap.
/// Model: S1-mini (default, ~0.5 GB) or Qwen3-4B, per the `cleanupModel` setting; the server restarts when it changes.
final class LocalLLM {
    static let shared = LocalLLM()
    /// MURMUR_LLM_PORT overrides the port (tests next to a running app).
    static let port = ProcessInfo.processInfo.environment["MURMUR_LLM_PORT"].flatMap { Int($0) } ?? 8179
    let base = URL(string: "http://127.0.0.1:\(LocalLLM.port)")!
    private let lock = NSLock()
    private var _process: Process?
    private var _processModel: String?
    /// Model file the server on `port` is known to serve (ours, or read once from /props).
    private var _served: String?
    private var _inflight: Task<Bool, Never>?

    static let files: [CleanupModel: String] = [.s1Mini: "s1-mini-q4_k_m.gguf", .qwen3: "qwen3-4b-instruct-2507-q4_K_M.gguf"]
    private static func path(_ kind: CleanupModel) -> String? {
        let fm = FileManager.default
        let name = files[kind]!
        return [Paths.support.appendingPathComponent("models/\(name)").path,
                NSString(string: "~/Tools/murmur/models/\(name)").expandingTildeInPath].first { fm.fileExists(atPath: $0) }
    }

    /// The model to serve: the `cleanupModel` setting if its file exists, else the other one. MURMUR_LLM forces a file
    /// (S1-mini if its name says so).
    static func model() -> (kind: CleanupModel, path: String)? {
        if let e = ProcessInfo.processInfo.environment["MURMUR_LLM"], FileManager.default.fileExists(atPath: e) {
            return (e.lowercased().contains("s1-mini") ? .s1Mini : .qwen3, e)
        }
        let want = Settings.cleanupModel
        if let p = path(want) { return (want, p) }
        let other: CleanupModel = want == .s1Mini ? .qwen3 : .s1Mini
        return path(other).map { (other, $0) }
    }

    static func modelPath() -> String? { model()?.path }

    /// Up and serving the selected model.
    func isReady() async -> Bool {
        guard await isUp(), let want = Self.modelPath() else { return false }
        return await served() == want
    }

    private func served() async -> String? {
        if let s = cachedServed() { return s }
        var req = URLRequest(url: base.appendingPathComponent("props"))
        req.timeoutInterval = 1
        guard let (d, _) = try? await URLSession.shared.data(for: req),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let p = o["model_path"] as? String else { return nil }
        setServed(p)
        return p
    }
    private func cachedServed() -> String? { lock.lock(); defer { lock.unlock() }; return _served }
    private func setServed(_ p: String) { lock.lock(); _served = p; lock.unlock() }

    private func isUp() async -> Bool {
        var req = URLRequest(url: base.appendingPathComponent("health"))
        req.timeoutInterval = 1
        guard let (_, r) = try? await URLSession.shared.data(for: req) else { return false }
        return (r as? HTTPURLResponse)?.statusCode == 200
    }

    @discardableResult
    func ensureRunning() async -> Bool {
        let (t, owner) = claim()
        let ok = await t.value
        if owner { clearInflight() }
        return ok
    }

    private func claim() -> (Task<Bool, Never>, Bool) {
        lock.lock(); defer { lock.unlock() }
        if let t = _inflight { return (t, false) }
        let t = Task { await self.startIfNeeded() }
        _inflight = t
        return (t, true)
    }
    private func clearInflight() { lock.lock(); _inflight = nil; lock.unlock() }
    private func current() -> Process? { lock.lock(); defer { lock.unlock() }; return _process }
    private func currentModel() -> String? { lock.lock(); defer { lock.unlock() }; return _processModel }
    private func setProcess(_ p: Process, model: String) {
        lock.lock(); _process = p; _processModel = model; _served = model; lock.unlock()
    }

    private func startIfNeeded() async -> Bool {
        guard let model = Self.modelPath(),
              let exe = Paths.binary("llama-server")
        else { FileHandle.standardError.write(Data("murmur: llama-server or cleanup model not found\n".utf8)); return false }
        if let cur = current(), cur.isRunning {
            if currentModel() == model { return await waitUp(cur) }
            // The cleanup model setting changed: restart our own server on the new model.
            DebugLog.log("llm: model changed -> restarting llama-server with \(model)")
            shutdown()
            for _ in 0..<40 {
                if !cur.isRunning, !(await isUp()) { break }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        } else if await isUp() {
            // Not ours (e.g. a leftover server): use it only if it serves the selected model; never kill it.
            if await served() == model { return true }
            DebugLog.log("llm: port \(Self.port) serves another model and is not ours -> no LLM cleanup")
            return false
        }
        let p = Process()
        // Same parent-death wrapper as whisper-server: the server exits when Murmur does.
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", #"P=$PPID; "$0" "$@" & W=$!; trap 'kill $W 2>/dev/null; exit' TERM INT; while kill -0 $P 2>/dev/null && kill -0 $W 2>/dev/null; do sleep 1; done; kill $W 2>/dev/null"#,
                       exe, "-m", model, "--host", "127.0.0.1", "--port", "\(Self.port)", "-c", "4096",
                       "-ngl", "99", "--jinja", "-np", "1",
                       // Prompt-lookup speculative decoding: cleanup output mostly copies the input,
                       // so n-gram drafts from the prompt are accepted often. Lossless at temp 0; ~35% faster.
                       "--spec-type", "ngram-simple", "--spec-ngram-simple-size-n", "2", "--spec-ngram-simple-size-m", "24"]
        let log = Paths.support.appendingPathComponent("llama-server.log")
        if !FileManager.default.fileExists(atPath: log.path) { FileManager.default.createFile(atPath: log.path, contents: nil) }
        if let h = try? FileHandle(forWritingTo: log) { p.standardOutput = h; p.standardError = h }
        do { try p.run() } catch { return false }
        setProcess(p, model: model)
        return await waitUp(p)
    }

    private func waitUp(_ p: Process) async -> Bool {
        for _ in 0..<120 {
            if await isUp() { return true }
            if !p.isRunning { return false }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        return false
    }

    private static let streamSession: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 10
        c.timeoutIntervalForResource = 30
        return URLSession(configuration: c)
    }()

    /// Streamed chat completion with a hard deadline. Streaming matters for latency: when the calling Task is
    /// cancelled (a speculative job went stale) or the deadline passes, the connection closes and llama-server
    /// stops generating at the next token. A non-streamed request kept the single slot busy until it finished,
    /// so stale speculative requests queued in front of the final one and pushed it past the timeout.
    /// `extra`: model-specific request fields (S1-mini: chat_template_kwargs).
    func complete(messages: [[String: Any]], maxTokens: Int, timeout: TimeInterval,
                  extra: [String: Any] = [:]) async -> String? {
        var req = URLRequest(url: base.appendingPathComponent("v1/chat/completions"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = ["messages": messages, "temperature": 0, "max_tokens": maxTokens,
                                   "cache_prompt": true, "stream": true].merging(extra) { _, new in new }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        return await withTaskGroup(of: String?.self) { g in
            g.addTask {
                guard let (bytes, resp) = try? await Self.streamSession.bytes(for: req),
                      (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
                var out = ""
                do {
                    for try await line in bytes.lines {
                        guard line.hasPrefix("data: ") else { continue }
                        let payload = line.dropFirst(6)
                        if payload == "[DONE]" { break }
                        guard let o = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any],
                              let ch = (o["choices"] as? [[String: Any]])?.first else { continue }
                        if let d = ch["delta"] as? [String: Any], let c = d["content"] as? String { out += c }
                        if let fr = ch["finish_reason"] as? String, !fr.isEmpty { break }
                    }
                } catch { return nil }
                return Task.isCancelled ? nil : out
            }
            g.addTask {
                try? await Task.sleep(nanoseconds: UInt64(max(0.05, timeout) * 1_000_000_000))
                return nil
            }
            let first = await g.next() ?? nil
            g.cancelAll()
            return first
        }
    }

    func shutdown() {
        lock.lock(); defer { lock.unlock() }
        if let p = _process, p.isRunning { p.terminate() }
        _process = nil; _processModel = nil; _served = nil
    }
}
