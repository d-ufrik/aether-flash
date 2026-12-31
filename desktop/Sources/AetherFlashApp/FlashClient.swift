import Foundation

struct HostHardware: Decodable {
    let arch: String
    let chipBrand: String
    let totalMemoryGB: Int
    let macosVersion: String
    let track: String?
    let supported: Bool
    let unsupportedReason: String?

    enum CodingKeys: String, CodingKey {
        case arch, track, supported
        case chipBrand = "chip_brand"
        case totalMemoryGB = "total_memory_gb"
        case macosVersion = "macos_version"
        case unsupportedReason = "unsupported_reason"
    }
}

struct FlashHealth: Decodable {
    let status: String
    let version: String
    let bindMode: String
    let hostSupported: Bool
    let engineTrack: String?
    let inference: String
    let auditDropped: UInt64
    let auditLost: UInt64

    enum CodingKeys: String, CodingKey {
        case status, version, inference
        case bindMode = "bind_mode"
        case hostSupported = "host_supported"
        case engineTrack = "engine_track"
        case auditDropped = "audit_dropped"
        case auditLost = "audit_lost"
    }
}

struct EngineStatus: Decodable {
    let phase: String
    let model: String?
    let track: String?
    let engineVersion: String?
    let plannedMaxContext: UInt32?
    let effectiveContextTokens: UInt64?
    let warnings: [String]
    let error: String?

    enum CodingKeys: String, CodingKey {
        case phase, model, track, warnings, error
        case engineVersion = "engine_version"
        case plannedMaxContext = "planned_max_context"
        case effectiveContextTokens = "effective_context_tokens"
    }
}

struct EnginePackageInventory: Decodable {
    let track: String?
    let activeVersion: String?
    let previousVersion: String?
    let installedVersions: [String]
    let bundledVersion: String?

    enum CodingKeys: String, CodingKey {
        case track
        case activeVersion = "active_version"
        case previousVersion = "previous_version"
        case installedVersions = "installed_versions"
        case bundledVersion = "bundled_version"
    }
}

struct CatalogResponse: Decodable {
    let models: [CatalogModel]
}

struct CatalogRecommendation: Decodable {
    let primary: CatalogModel?
    let alternatives: [CatalogModel]
    let recommendedConcurrency: Int
    let rationale: String

    enum CodingKeys: String, CodingKey {
        case primary, alternatives, rationale
        case recommendedConcurrency = "recommended_concurrency"
    }
}

struct ModelDownload: Decodable {
    let id: String
    let kind: String
    let phase: String
    let receivedBytes: UInt64
    let totalBytes: UInt64
    let error: String?

    var isCancellable: Bool { ["fetching_manifest", "downloading", "verifying"].contains(phase) }
    var isActive: Bool { isCancellable || phase == "installing" }

    enum CodingKeys: String, CodingKey {
        case id, kind, phase, error
        case receivedBytes = "received_bytes"
        case totalBytes = "total_bytes"
    }
}

struct NetworkStatus: Decodable {
    let localBind: String
    let lanEnabled: Bool
    let lanBind: String?
    let lanHost: String?
    let lanPort: UInt16?

    var lanURL: String? {
        guard lanEnabled, let host = lanHost, let port = lanPort else { return nil }
        return "http://\(host):\(port)"
    }

    enum CodingKeys: String, CodingKey {
        case localBind = "local_bind"
        case lanEnabled = "lan_enabled"
        case lanBind = "lan_bind"
        case lanHost = "lan_host"
        case lanPort = "lan_port"
    }
}

struct FlashSettings: Decodable {
    let schemaVersion: UInt32
    let modelsDir: String?
    let cdnBaseURL: String
    let retentionDays: UInt32?
    let defaultMaxContext: UInt32?
    let defaultMaxConcurrentRequests: UInt32?

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case modelsDir = "models_dir"
        case cdnBaseURL = "cdn_base_url"
        case retentionDays = "retention_days"
        case defaultMaxContext = "default_max_context"
        case defaultMaxConcurrentRequests = "default_max_concurrent_requests"
    }
}

struct FlashSettingsUpdate: Encodable {
    var schemaVersion: UInt32 = 1
    var modelsDir: String?
    var cdnBaseURL: String?
    var retentionDays: UInt32?
    var defaultMaxContext: UInt32?
    var resetDefaultMaxContext: Bool?
    var defaultMaxConcurrentRequests: UInt32?

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case modelsDir = "models_dir"
        case cdnBaseURL = "cdn_base_url"
        case retentionDays = "retention_days"
        case defaultMaxContext = "default_max_context"
        case resetDefaultMaxContext = "reset_default_max_context"
        case defaultMaxConcurrentRequests = "default_max_concurrent_requests"
    }
}

struct CatalogModel: Decodable, Identifiable {
    let alias: String
    let engineId: String
    let family: String
    let format: String
    let eligibleOnHost: Bool
    let ineligibleReason: String?
    let installed: Bool?
    let minimumMemoryForHostGB: Int?
    let recommendedMemoryGB: Int?
    let estimatedWeightsGB: Int?
    let defaultSafeContext: Int?
    let maxNativeContext: Int?
    let supportsVision: Bool?
    let draftRepo: String?
    let validated: Bool?
    let shortDescription: String?
    let perks: [String]?
    let modelCardURL: String?
    var id: String { alias }

    enum CodingKeys: String, CodingKey {
        case alias, family, format
        case engineId = "engine_id"
        case eligibleOnHost = "eligible_on_host", installed
        case ineligibleReason = "ineligible_reason"
        case minimumMemoryForHostGB = "minimum_memory_for_host_gb"
        case recommendedMemoryGB = "recommended_memory_gb"
        case estimatedWeightsGB = "estimated_weights_gb"
        case defaultSafeContext = "default_safe_context"
        case maxNativeContext = "max_native_context"
        case supportsVision = "supports_vision"
        case draftRepo = "draft_repo"
        case validated
        case shortDescription = "short_description"
        case perks
        case modelCardURL = "model_card_url"
    }
}

struct UsageSummary: Decodable {
    let requests: Int
    let errors: Int
    let promptTokens: Int
    let completionTokens: Int
    let knownUsageRequests: Int
    let averageLatencyMs: Double?
    let averageTtftMs: Double?
    let decodeTokPerSec: Double?

    enum CodingKeys: String, CodingKey {
        case requests, errors
        case promptTokens = "prompt_tokens"
        case completionTokens = "completion_tokens"
        case knownUsageRequests = "known_usage_requests"
        case averageLatencyMs = "average_latency_ms"
        case averageTtftMs = "average_ttft_ms"
        case decodeTokPerSec = "decode_tok_per_sec"
    }
}

struct UsageAggregate: Decodable, Identifiable {
    let key: String
    let requests: Int
    let errors: Int
    let promptTokens: Int
    let completionTokens: Int
    let averageLatencyMs: Double?
    let averageTtftMs: Double?
    let decodeTokPerSec: Double?
    var id: String { key }

    enum CodingKeys: String, CodingKey {
        case key, requests, errors
        case promptTokens = "prompt_tokens"
        case completionTokens = "completion_tokens"
        case averageLatencyMs = "average_latency_ms"
        case averageTtftMs = "average_ttft_ms"
        case decodeTokPerSec = "decode_tok_per_sec"
    }
}

struct UsageAggregateResponse: Decodable {
    let rows: [UsageAggregate]
    let truncated: Bool
}

struct UsageTrace: Decodable, Identifiable {
    let requestId: String
    let startedAt: String
    let client: String?
    let taskId: String?
    let servedNode: String?
    let requestedModel: String?
    let servedModel: String?
    let engineFamily: String?
    let engineVersion: String?
    let protocolName: String
    let statusCode: Int?
    let promptTokens: Int?
    let completionTokens: Int?
    let latencyMs: Int?
    let ttftMs: Int?
    let errorType: String?
    var id: String { requestId }

    enum CodingKeys: String, CodingKey {
        case client, protocolName = "protocol"
        case requestId = "request_id"
        case startedAt = "started_at"
        case taskId = "task_id"
        case servedNode = "served_node"
        case requestedModel = "requested_model"
        case servedModel = "served_model"
        case engineFamily = "engine_family"
        case engineVersion = "engine_version"
        case statusCode = "status_code"
        case promptTokens = "prompt_tokens"
        case completionTokens = "completion_tokens"
        case latencyMs = "latency_ms"
        case ttftMs = "ttft_ms"
        case errorType = "error_type"
    }
}

struct PeerPublicInfo: Decodable, Identifiable, Equatable {
    let name: String
    let url: String
    let enabled: Bool
    let healthy: Bool
    let version: String?
    let model: String?
    let contextLength: Int?
    let slots: Int
    let inFlight: Int
    let lastError: String?
    var id: String { name }

    enum CodingKeys: String, CodingKey {
        case name, url, enabled, healthy, version, model, slots
        case contextLength = "context_length"
        case inFlight = "in_flight"
        case lastError = "last_error"
    }
}

struct PeersStatusResponse: Decodable, Equatable {
    let localNodeName: String
    let routingMode: String
    let peers: [PeerPublicInfo]

    enum CodingKeys: String, CodingKey {
        case peers
        case localNodeName = "local_node_name"
        case routingMode = "routing_mode"
    }
}

struct PeerTestResult: Decodable {
    let healthy: Bool
    let version: String?
    let model: String?
    let contextLength: Int?
    let error: String?

    enum CodingKeys: String, CodingKey {
        case healthy, version, model, error
        case contextLength = "context_length"
    }
}

final class FlashClient {
    let baseURL: URL
    var apiKey: String?
    private let session: URLSession

    init(bindAddress: String, apiKey: String?) {
        self.baseURL = URL(string: "http://\(bindAddress)")!
        self.apiKey = apiKey
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        config.connectionProxyDictionary = [:]
        self.session = URLSession(configuration: config)
    }

    private func makeRequest(path: String, method: String = "GET", body: Data? = nil) -> URLRequest {
        let parts = path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        components.path = baseURL.appendingPathComponent(String(parts[0])).path
        if parts.count == 2 { components.query = String(parts[1]) }
        var req = URLRequest(url: components.url ?? baseURL)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let key = apiKey, !key.isEmpty {
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = body
        return req
    }

    private func data(path: String, method: String = "GET", body: Data? = nil) async throws -> Data {
        let (data, response) = try await session.data(for: makeRequest(path: path, method: method, body: body))
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw NSError(domain: "AetherFlash", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: errorMessage(data, status: http.statusCode, fallback: "Flash request failed")])
        }
        return data
    }

    private func errorMessage(_ payload: Data, status: Int, fallback: String) -> String {
        if let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
           let message = object["error"] as? String, !message.isEmpty {
            return message
        }
        return "\(fallback) (HTTP \(status))"
    }

    func health() async throws -> FlashHealth {
        let (data, _) = try await session.data(for: makeRequest(path: "health"))
        return try JSONDecoder().decode(FlashHealth.self, from: data)
    }

    func hardware() async throws -> HostHardware {
        try JSONDecoder().decode(HostHardware.self, from: await data(path: "api/system/hardware"))
    }

    func engineStatus() async throws -> EngineStatus {
        let (data, _) = try await session.data(for: makeRequest(path: "api/engine/status"))
        return try JSONDecoder().decode(EngineStatus.self, from: data)
    }

    func enginePackages() async throws -> EnginePackageInventory {
        let (data, _) = try await session.data(for: makeRequest(path: "api/engine/packages"))
        return try JSONDecoder().decode(EnginePackageInventory.self, from: data)
    }

    func catalog() async throws -> CatalogResponse {
        let (data, _) = try await session.data(for: makeRequest(path: "api/catalog"))
        return try JSONDecoder().decode(CatalogResponse.self, from: data)
    }

    func catalogRecommendation() async throws -> CatalogRecommendation {
        try JSONDecoder().decode(CatalogRecommendation.self, from: await data(path: "api/catalog/recommend"))
    }

    func usageSummary(range: String) async throws -> UsageSummary {
        try JSONDecoder().decode(UsageSummary.self, from: await data(path: "api/usage/summary?range=\(range)"))
    }

    func usageByModel(range: String) async throws -> UsageAggregateResponse {
        try JSONDecoder().decode(UsageAggregateResponse.self, from: await data(path: "api/usage/by-model?range=\(range)"))
    }

    func usageByClient(range: String) async throws -> UsageAggregateResponse {
        try JSONDecoder().decode(UsageAggregateResponse.self, from: await data(path: "api/usage/by-client?range=\(range)"))
    }

    func usageSeries(range: String) async throws -> UsageAggregateResponse {
        try JSONDecoder().decode(UsageAggregateResponse.self, from: await data(path: "api/usage/series?range=\(range)&bucket=hour"))
    }

    func traces(range: String, query: String = "", status: String = "", offset: Int = 0) async throws -> [UsageTrace] {
        var components = URLComponents(url: baseURL.appendingPathComponent("api/usage/traces"), resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "range", value: range), URLQueryItem(name: "limit", value: "10"),
            URLQueryItem(name: "offset", value: String(offset)), URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "status", value: status)
        ]
        let request = URLRequest(url: components.url!)
        var authorized = request
        if let key = apiKey { authorized.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        let (payload, response) = try await session.data(for: authorized)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw NSError(domain: "AetherFlash", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "Usage request failed (HTTP \(http.statusCode))"])
        }
        return try JSONDecoder().decode([UsageTrace].self, from: payload)
    }

    func exportTraces(range: String) async throws -> Data {
        try await data(path: "api/usage/export?range=\(range)")
    }

    func deleteTraces(includeRollups: Bool) async throws {
        let path = "api/usage/traces?include_rollups=\(includeRollups)"
        _ = try await data(path: path, method: "DELETE")
    }

    func modelDownloads() async throws -> [ModelDownload] {
        try JSONDecoder().decode([ModelDownload].self, from: await data(path: "api/models/downloads"))
    }

    func downloadModel(_ alias: String) async throws -> ModelDownload {
        let body = try JSONEncoder().encode(["model": alias])
        return try JSONDecoder().decode(ModelDownload.self, from: await data(path: "api/models/download", method: "POST", body: body))
    }

    func cancelModelDownload(_ alias: String) async throws {
        _ = try await data(path: "api/models/downloads/\(alias)/cancel", method: "POST")
    }

    func deleteModel(_ alias: String) async throws {
        _ = try await data(path: "api/models/\(alias)", method: "DELETE")
    }

    func settings() async throws -> FlashSettings {
        try JSONDecoder().decode(FlashSettings.self, from: await data(path: "api/settings"))
    }

    func updateSettings(_ values: FlashSettingsUpdate) async throws {
        let payload = try JSONEncoder().encode(values)
        _ = try await data(path: "api/settings", method: "PUT", body: payload)
    }

    func networkStatus() async throws -> NetworkStatus {
        try JSONDecoder().decode(NetworkStatus.self, from: await data(path: "api/network"))
    }

    func setLanEnabled(_ enabled: Bool) async throws -> NetworkStatus {
        let payload = try JSONEncoder().encode(["enabled": enabled])
        return try JSONDecoder().decode(NetworkStatus.self, from: await data(path: "api/network/lan", method: "PUT", body: payload))
    }

    func startModel(_ engineId: String, allowUnvalidatedCandidate: Bool = false) async throws {
        var body: [String: Any] = ["model": engineId]
        if allowUnvalidatedCandidate {
            body["allow_unvalidated_candidate"] = true
        }
        let payload = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: makeRequest(path: "api/engine/start", method: "POST", body: payload))
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw NSError(domain: "AetherFlash", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: errorMessage(data, status: http.statusCode, fallback: "Engine start rejected")])
        }
    }

    func stopModel() async throws {
        let payload = Data("{}".utf8)
        let (data, response) = try await session.data(for: makeRequest(path: "api/engine/stop", method: "POST", body: payload))
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw NSError(domain: "AetherFlash", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: errorMessage(data, status: http.statusCode, fallback: "Engine stop failed")])
        }
    }

    /// Check whether a Flash key is currently accepted by the running router.
    func validateKey(_ candidateKey: String) async throws -> Bool {
        var req = URLRequest(url: baseURL.appendingPathComponent("v1/models"))
        req.httpMethod = "GET"
        req.setValue("Bearer \(candidateKey)", forHTTPHeaderField: "Authorization")
        let (_, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw NSError(domain: "AetherFlash", code: -1, userInfo: [NSLocalizedDescriptionKey: "Unexpected response while checking the agent key."])
        }
        if http.statusCode == 200 { return true }
        if http.statusCode == 401 { return false }
        throw NSError(domain: "AetherFlash", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "Could not check the agent key (HTTP \(http.statusCode)). Try again when the router is ready."])
    }

    /// Create a scoped key through the running router so it enters the in-memory
    /// auth cache immediately without requiring a router restart.
    func createKey(name: String, scope: String) async throws -> String {
        let payload = try JSONSerialization.data(withJSONObject: ["name": name, "scope": scope])
        let (data, response) = try await session.data(for: makeRequest(path: "api/keys", method: "POST", body: payload))
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw NSError(domain: "AetherFlash", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "Key creation failed (HTTP \(http.statusCode))"])
        }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let key = obj["key"] as? String else {
            throw NSError(domain: "AetherFlash", code: -1, userInfo: [NSLocalizedDescriptionKey: "Malformed key creation response"])
        }
        return key
    }

    func peers() async throws -> PeersStatusResponse {
        try JSONDecoder().decode(PeersStatusResponse.self, from: await data(path: "api/peers"))
    }

    func updatePeers(
        localNodeName: String? = nil,
        routingMode: String? = nil,
        upsertPeer: (name: String, url: String, apiKey: String?, enabled: Bool, slots: Int)? = nil
    ) async throws -> PeersStatusResponse {
        var payload: [String: Any] = [:]
        if let localNodeName { payload["local_node_name"] = localNodeName }
        if let routingMode { payload["routing_mode"] = routingMode }
        if let p = upsertPeer {
            var peerObj: [String: Any] = [
                "name": p.name,
                "url": p.url,
                "enabled": p.enabled,
                "slots": p.slots,
            ]
            if let k = p.apiKey { peerObj["api_key"] = k }
            payload["upsert_peer"] = peerObj
        }
        let body = try JSONSerialization.data(withJSONObject: payload)
        return try JSONDecoder().decode(
            PeersStatusResponse.self,
            from: await data(path: "api/peers", method: "PUT", body: body)
        )
    }

    func deletePeer(name: String) async throws -> PeersStatusResponse {
        let encoded = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
        return try JSONDecoder().decode(
            PeersStatusResponse.self,
            from: await data(path: "api/peers/\(encoded)", method: "DELETE")
        )
    }

    func testPeer(url: String, apiKey: String) async throws -> PeerTestResult {
        let body = try JSONSerialization.data(withJSONObject: ["url": url, "api_key": apiKey])
        return try JSONDecoder().decode(
            PeerTestResult.self,
            from: await data(path: "api/peers/test", method: "POST", body: body)
        )
    }
}
