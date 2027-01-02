import Foundation

/// One model capability (chat / embedding / vision / transcribe / search):
/// OpenAI-compatible endpoint + key in Keychain. The protocol is the
/// extension point for non-OpenAI providers and a future hosted service
/// (DESIGN_RAG.md §6/§12.2).
protocol ModelProvider: AnyObject {
    var capability: String { get }
    var baseURL: String { get }
    var model: String { get }
    var isConfigured: Bool { get }
    /// Chat completion; `messages` are [role: String, content: Any] dicts.
    func chat(messages: [[String: Any]], maxTokens: Int,
              completion: @escaping (Result<ChatReply, Error>) -> Void)
    /// Step 2f fix §1: chat that hands back a cancellation token for the
    /// in-flight request — AskService uses this so a new question CANCELS
    /// the previous network request (stop the spend) instead of merely
    /// dropping its callback. This must be a PROTOCOL REQUIREMENT (not just
    /// an extension method): calls through the `ModelProvider` existential
    /// dispatch statically to extension defaults, which would silently
    /// discard every provider's override. The extension below keeps the
    /// fire-and-forget default for providers that don't override it.
    func chatCancellable(messages: [[String: Any]], maxTokens: Int,
                         completion: @escaping (Result<ChatReply, Error>) -> Void) -> CancelToken?
    /// Embeddings for a batch of texts.
    func embed(texts: [String], completion: @escaping (Result<[[Float]], Error>) -> Void)
    /// Cheap liveness check for the settings "测试连接" button.
    func testConnection(completion: @escaping (Result<String, Error>) -> Void)
}

/// Minimal cancellation token for in-flight provider requests. Foundation
/// on this deployment target (macOS 14) does not expose `Cancellable`, so
/// the codebase owns the one-method protocol; URLSessionTask conforms
/// retroactively (it already has `cancel()`).
protocol CancelToken: AnyObject {
    func cancel()
}

extension URLSessionTask: CancelToken {}

extension ModelProvider {
    /// Default: fire-and-forget — routes through chat() and hands back no
    /// token, so existing stubs and simple providers keep their current
    /// shape. Providers that can cancel (OpenAICompatibleProvider, test
    /// stubs asserting cancellation) override the protocol requirement.
    func chatCancellable(messages: [[String: Any]], maxTokens: Int,
                         completion: @escaping (Result<ChatReply, Error>) -> Void) -> CancelToken? {
        chat(messages: messages, maxTokens: maxTokens, completion: completion)
        return nil
    }
}

/// Cancellable handle for one request chain. `update` swaps in the task a
/// 429 retry created, so cancel() always hits the LATEST network request;
/// once cancelled, later retries are cancelled on arrival instead of
/// spending again.
final class RequestHandle: CancelToken {
    private let lock = NSLock()
    private var task: URLSessionTask?
    private var cancelled = false

    init(_ task: URLSessionTask? = nil) { self.task = task }

    func update(_ new: URLSessionTask?) {
        lock.lock()
        let wasCancelled = cancelled
        if !wasCancelled { task = new }
        lock.unlock()
        if wasCancelled { new?.cancel() }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let t = task
        task = nil
        lock.unlock()
        t?.cancel()
    }
}

struct ChatReply {
    var content: String
    var calls: Int
    var tokens: Int  // estimated from usage fields when present
}

enum GatewayError: LocalizedError {
    case notConfigured(String)
    case http(Int, String)
    case badJSON(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured(let cap):
            return "\(cap) 未配置 — 在设置里填 base_url 与 model(或选一个预设)"
        case .http(let code, let body):
            let hint: String
            switch code {
            case 401, 403: hint = "key 无效或额度不足"
            case 429: hint = "限流,将退避重试"
            default: hint = ""
            }
            return "HTTP \(code)\(hint.isEmpty ? "" : " — \(hint)") \(body.prefix(120))"
        case .badJSON(let s):
            return "响应不是预期 JSON: \(s.prefix(120))"
        }
    }
}

/// OpenAI-compatible implementation over URLSession. Keys are read from the
/// Keychain per call (service io.lovsld.notchdrop, account "<cap>-key").
final class OpenAICompatibleProvider: ModelProvider {
    let capability: String
    private let settings: CapabilitySettings

    init(capability: String, settings: CapabilitySettings) {
        self.capability = capability
        self.settings = settings
    }

    var baseURL: String { settings.base_url.hasSuffix("/")
        ? String(settings.base_url.dropLast()) : settings.base_url }
    var model: String { settings.model }
    var isConfigured: Bool { !baseURL.isEmpty && !model.isEmpty }

    private var key: String { Keychain.get("\(capability)-key") ?? "" }

    private func request(_ path: String, body: [String: Any], retriesLeft: Int = 2,
                         handle: RequestHandle? = nil,
                         completion: @escaping (Result<Data, Error>) -> Void) {
        guard let url = URL(string: baseURL + path) else {
            completion(.failure(GatewayError.badJSON(baseURL))); return
        }
        var req = URLRequest(url: url, timeoutInterval: 120)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !key.isEmpty { req.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        let task = URLSession.shared.dataTask(with: req) { data, resp, err in
            if let err { completion(.failure(GatewayError.http(-1, err.localizedDescription))); return }
            let http = resp as? HTTPURLResponse
            let code = http?.statusCode ?? -1
            guard (200...299).contains(code), let data else {
                // 429: honor Retry-After (capped) and retry (fix 4).
                if code == 429, retriesLeft > 0 {
                    let wait = min(5, Double(http?.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 1)
                    Thread.sleep(forTimeInterval: max(0.1, wait))
                    self.request(path, body: body, retriesLeft: retriesLeft - 1,
                                 handle: handle, completion: completion)
                    return
                }
                completion(.failure(GatewayError.http(
                    code, String(data: data ?? Data(), encoding: .utf8) ?? "")))
                return
            }
            completion(.success(data))
        }
        handle?.update(task)
        task.resume()
    }

    func chat(messages: [[String: Any]], maxTokens: Int,
              completion: @escaping (Result<ChatReply, Error>) -> Void) {
        _ = chatCancellable(messages: messages, maxTokens: maxTokens, completion: completion)
    }

    func chatCancellable(messages: [[String: Any]], maxTokens: Int,
                         completion: @escaping (Result<ChatReply, Error>) -> Void) -> CancelToken? {
        let handle = RequestHandle()
        request("/chat/completions",
                body: ["model": model, "messages": messages, "max_tokens": maxTokens],
                handle: handle) { r in
            switch r {
            case .failure(let e): completion(.failure(e))
            case .success(let data):
                guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      let choices = obj["choices"] as? [[String: Any]],
                      let msg = choices.first?["message"] as? [String: Any],
                      let content = msg["content"] as? String else {
                    completion(.failure(GatewayError.badJSON(String(data: data, encoding: .utf8) ?? "")))
                    return
                }
                let usage = obj["usage"] as? [String: Any]
                let tokens = (usage?["total_tokens"] as? Int)
                    ?? Self.estimateTokens(content)
                completion(.success(ChatReply(content: content, calls: 1, tokens: tokens)))
            }
        }
        return handle
    }

    func embed(texts: [String], completion: @escaping (Result<[[Float]], Error>) -> Void) {
        request("/embeddings", body: ["model": model, "input": texts]) { r in
            switch r {
            case .failure(let e): completion(.failure(e))
            case .success(let data):
                guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      let list = obj["data"] as? [[String: Any]] else {
                    completion(.failure(GatewayError.badJSON(String(data: data, encoding: .utf8) ?? "")))
                    return
                }
                let vecs: [[Float]] = list.sorted {
                    ($0["index"] as? Int ?? 0) < ($1["index"] as? Int ?? 0)
                }.compactMap { item in
                    (item["embedding"] as? [Double])?.map { Float($0) }
                }
                completion(.success(vecs))
            }
        }
    }

    func testConnection(completion: @escaping (Result<String, Error>) -> Void) {
        // /models is the cheapest probe most compatible servers answer.
        guard let url = URL(string: baseURL + "/models") else {
            completion(.failure(GatewayError.badJSON(baseURL))); return
        }
        var req = URLRequest(url: url, timeoutInterval: 10)
        if !key.isEmpty { req.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
        URLSession.shared.dataTask(with: req) { data, resp, err in
            if let err { completion(.failure(GatewayError.http(-1, err.localizedDescription))); return }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            if (200...299).contains(code) {
                let n = ((try? JSONSerialization.jsonObject(with: data ?? Data())) as? [String: Any])?["data"] as? [Any]
                completion(.success("OK(\(n?.count ?? 0) models)"))
            } else {
                completion(.failure(GatewayError.http(code, "")))
            }
        }.resume()
    }

    /// Token estimate when the server omits usage: CJK ≈ 1 token/char,
    /// Latin ≈ 1 token/4 chars — good enough for budget accounting.
    static func estimateTokens(_ s: String) -> Int {
        var cjk = 0, other = 0
        for scal in s.unicodeScalars {
            if (0x3000...0x9FFF).contains(scal.value) || (0xF300...0xF9FF).contains(scal.value)
                || (0xAC00...0xD7AF).contains(scal.value) { cjk += 1 }
            else { other += 1 }
        }
        return cjk + max(1, other / 4)
    }
}

/// The single ledger for model usage and budgets (DESIGN_RAG.md §6):
/// every Swift-side call goes through here; Python converter usage is
/// reported over the engine's `usage` event and lands in the same table.
final class ModelGateway {
    /// S1 review#4: the gateway is shared by the indexer, search, ask and
    /// the main thread — provider()/setProvider()/updateSettings() all
    /// touch `providers`/`settings`, and a Swift dictionary is not safe
    /// for concurrent read+write. One lock guards both.
    private let lock = NSLock()
    private var providers: [String: ModelProvider] = [:]
    private var _settings: AppSettings
    private weak var usageStore: IndexStore?

    /// S1 review#3-3e: injectable provider construction (tests). When set,
    /// provider() builds through this factory instead of
    /// OpenAICompatibleProvider — the concurrency test returns a same-dim
    /// fake per model name so embeddings stay configured across every
    /// applySettings switch (the old StubEmbed was cleared on the first
    /// switch, leaving the matrix writes / topK unexercised).
    var providerFactory: ((String, CapabilitySettings) -> ModelProvider)?

    var settings: AppSettings { lock.lock(); defer { lock.unlock() }; return _settings }

    init(settings: AppSettings = SettingsStore.load(), usageStore: IndexStore? = nil) {
        self._settings = settings
        self.usageStore = usageStore
    }

    /// S1: live settings update (the settings page's save) — budgets and
    /// capability endpoints take effect without a restart. Existing
    /// providers are dropped so the next provider() call rebuilds from the
    /// new settings; an embedding MODEL change also switches the resident
    /// matrix (AppServices.applySettings) — the rebuild prompt stays S4.
    func updateSettings(_ s: AppSettings) {
        lock.lock(); _settings = s; providers = [:]; lock.unlock()
    }

    func provider(_ capability: String) -> ModelProvider {
        lock.lock()
        // S1 review#3-3c: construct INSIDE the lock. The old code read the
        // settings, unlocked, built, then relocked to install — a concurrent
        // updateSettings in that window left `providers` empty, so the
        // STALE-config provider got installed and stayed until the next save.
        // OpenAICompatibleProvider's init is plain assignment (no I/O), so
        // holding the lock across it is safe.
        if let p = providers[capability] { lock.unlock(); return p }
        let capSettings = Self.settings(for: capability, in: _settings)
        let p: ModelProvider
        if let factory = providerFactory {
            p = factory(capability, capSettings)
        } else {
            p = OpenAICompatibleProvider(capability: capability, settings: capSettings)
        }
        providers[capability] = p
        lock.unlock()
        return p
    }

    static func settings(for cap: String, in s: AppSettings) -> CapabilitySettings {
        switch cap {
        case "vision": return s.vision
        case "transcribe": return s.transcribe
        case "summary": return s.summary
        case "chat": return s.chat
        case "embedding": return s.embedding
        case "search": return s.search
        default: return CapabilitySettings()
        }
    }

    func isConfigured(_ capability: String) -> Bool { provider(capability).isConfigured }

    /// Override a capability's provider (tests, and the extension point for
    /// a future hosted service).
    func setProvider(_ p: ModelProvider) {
        lock.lock(); providers[p.capability] = p; lock.unlock()
    }

    /// Record usage (Swift calls call this directly; engine calls arrive via
    /// the protocol's `usage` event). Budget = daily limits from settings.
    func recordUsage(capability: String, calls: Int, tokens: Int) {
        usageStore?.addUsage(capability: capability, calls: calls, tokens: tokens)
    }

    /// True when background tasks should pause (daily limit reached).
    func budgetExceeded() -> Bool {
        guard settings.dailyCallLimit > 0 || settings.dailyTokenLimit > 0 else { return false }
        var calls = 0, tokens = 0
        // sum across capabilities via a tiny query
        // S5 review 第 1 轮 应改 3：云端转写记在 "transcribe" 名下——
        // 每日上限必须计它，否则转写可以无限跑。
        for cap in ["chat", "embedding", "vision", "summary", "search", "transcribe"] {
            let u = usageStore?.usageToday(capability: cap) ?? (calls: 0, tokens: 0)
            calls += u.calls; tokens += u.tokens
        }
        if settings.dailyCallLimit > 0, calls >= settings.dailyCallLimit { return true }
        if settings.dailyTokenLimit > 0, tokens >= settings.dailyTokenLimit { return true }
        return false
    }
}

extension AppSettings {
    var dailyCallLimit: Int { daily_call_limit }
    var dailyTokenLimit: Int { daily_token_limit }
}

// MARK: structured output with prompt-injection defense (DESIGN_RAG.md §5.4)

/// The ONE structured-output entry point for Indexer and (phase 6) Agent:
/// system prompt declares "data, not instructions", the untrusted document
/// is wrapped in delimiter markers, and the reply is schema-validated.
enum StructuredOutput {
    struct SchemaError: Error {}

    /// Extract the first balanced JSON object from a model reply (tolerates
    /// code fences and prose around it).
    static func extractJSON(_ text: String) -> [String: Any]? {
        let stripped = text.replacingOccurrences(of: "```", with: "")
        guard let start = stripped.firstIndex(of: "{") else { return nil }
        var depth = 0
        var inString = false, escaped = false
        var idx = start
        while idx < stripped.endIndex {
            let ch = stripped[idx]
            let next = stripped.index(after: idx)
            if escaped { escaped = false; idx = next; continue }
            if ch == "\\" { escaped = true; idx = next; continue }
            if ch == "\"" { inString.toggle(); idx = next; continue }
            if inString { idx = next; continue }
            if ch == "{" { depth += 1 }
            if ch == "}" {
                depth -= 1
                if depth == 0 {
                    let slice = String(stripped[start...idx])
                    return (try? JSONSerialization.jsonObject(with: Data(slice.utf8))) as? [String: Any]
                }
            }
            idx = next
        }
        return nil
    }

    /// Validate required keys (presence + scalar/list types); returns the
    /// FULL object — optional keys survive for the caller to read.
    static func validate(_ obj: [String: Any], required: [String]) throws -> [String: Any] {
        for k in required {
            guard let v = obj[k] else { throw SchemaError() }
            switch v {
            case is String, is [String], is Int, is Double, is Bool, is [Any]:
                break
            default:
                throw SchemaError()
            }
        }
        return obj
    }
}