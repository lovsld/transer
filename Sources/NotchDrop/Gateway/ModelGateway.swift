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
    /// Embeddings for a batch of texts.
    func embed(texts: [String], completion: @escaping (Result<[[Float]], Error>) -> Void)
    /// Cheap liveness check for the settings "测试连接" button.
    func testConnection(completion: @escaping (Result<String, Error>) -> Void)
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
                         completion: @escaping (Result<Data, Error>) -> Void) {
        guard let url = URL(string: baseURL + path) else {
            completion(.failure(GatewayError.badJSON(baseURL))); return
        }
        var req = URLRequest(url: url, timeoutInterval: 120)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !key.isEmpty { req.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        URLSession.shared.dataTask(with: req) { data, resp, err in
            if let err { completion(.failure(GatewayError.http(-1, err.localizedDescription))); return }
            let http = resp as? HTTPURLResponse
            let code = http?.statusCode ?? -1
            guard (200...299).contains(code), let data else {
                // 429: honor Retry-After (capped) and retry (fix 4).
                if code == 429, retriesLeft > 0 {
                    let wait = min(5, Double(http?.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 1)
                    Thread.sleep(forTimeInterval: max(0.1, wait))
                    self.request(path, body: body, retriesLeft: retriesLeft - 1, completion: completion)
                    return
                }
                completion(.failure(GatewayError.http(
                    code, String(data: data ?? Data(), encoding: .utf8) ?? "")))
                return
            }
            completion(.success(data))
        }.resume()
    }

    func chat(messages: [[String: Any]], maxTokens: Int,
              completion: @escaping (Result<ChatReply, Error>) -> Void) {
        request("/chat/completions",
                body: ["model": model, "messages": messages, "max_tokens": maxTokens]) { r in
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
    private var providers: [String: ModelProvider] = [:]
    private let settings: AppSettings
    private weak var usageStore: IndexStore?

    init(settings: AppSettings = SettingsStore.load(), usageStore: IndexStore? = nil) {
        self.settings = settings
        self.usageStore = usageStore
    }

    func provider(_ capability: String) -> ModelProvider {
        if let p = providers[capability] { return p }
        let p = OpenAICompatibleProvider(capability: capability,
                                         settings: Self.settings(for: capability, in: settings))
        providers[capability] = p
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
    func setProvider(_ p: ModelProvider) { providers[p.capability] = p }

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
        for cap in ["chat", "embedding", "vision", "summary", "search"] {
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